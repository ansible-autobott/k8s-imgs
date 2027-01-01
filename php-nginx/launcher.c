/*
 * launcher
 *
 * The image's entrypoint: runs PHP-FPM and nginx side by side in one container and stays with both. The image has
 * no init system, so this takes its place as PID 1.
 *
 *  - creates /tmp/nginx, where nginx keeps its temp files (/var/lib/nginx/tmp links there: the root filesystem is
 *    read-only, /tmp is not);
 *  - starts PHP-FPM, waits until it accepts connections on 127.0.0.1:9000, then starts nginx: once port 8080 answers,
 *    PHP answers too;
 *  - SIGTERM and SIGINT stop both gracefully (SIGQUIT: both finish the requests they serve); a stop asked for this way
 *    exits 0;
 *  - when either exits on its own, the other is stopped and the launcher exits with the status of the first, so the
 *    container restarts rather than run half a site;
 *  - reaps every other child (PID 1 inherits orphans, e.g. of a PHP exec()).
 *
 * The nginx config must say "daemon off;": a daemonizing nginx exits at once, which stops the container.
 *
 * Exit status: 0 on a requested stop, 1 on a start-up failure, else the status of the process that exited first (1
 * when that status was 0: an unasked exit is a failure).
 */
#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define PHP_FPM "/usr/sbin/php-fpm84"
#define PHP_FPM_CONF "/etc/php84/php-fpm.conf"
#define PHP_FPM_PORT 9000
#define NGINX "/usr/sbin/nginx"
#define NGINX_TMP "/tmp/nginx"
#define FPM_WAIT_MS 10000
#define POLL_MS 50

extern char **environ;

static volatile sig_atomic_t stop_requested = 0;
static volatile pid_t fpm_pid = 0;
static volatile pid_t nginx_pid = 0;

static void on_stop(int sig)
{
	(void)sig;
	stop_requested = 1;
	if (fpm_pid > 0)
		kill(fpm_pid, SIGQUIT);
	if (nginx_pid > 0)
		kill(nginx_pid, SIGQUIT);
}

static void sleep_ms(long ms)
{
	struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
	while (nanosleep(&ts, &ts) == -1 && errno == EINTR)
		;
}

/* spawn runs argv[0] with the launcher's environment in a child and returns its pid, or -1. */
static pid_t spawn(char *const argv[])
{
	pid_t pid = fork();
	if (pid == 0) {
		execve(argv[0], argv, environ);
		fprintf(stderr, "launcher: exec %s: %s\n", argv[0], strerror(errno));
		_exit(127);
	}
	if (pid < 0)
		fprintf(stderr, "launcher: fork: %s\n", strerror(errno));
	return pid;
}

static int exit_code(int status)
{
	if (WIFEXITED(status))
		return WEXITSTATUS(status);
	if (WIFSIGNALED(status))
		return 128 + WTERMSIG(status);
	return 1;
}

static const char *name_of(pid_t pid)
{
	return pid == fpm_pid ? "php-fpm" : "nginx";
}

/* fpm_accepts reports whether something accepts TCP connections on 127.0.0.1:PHP_FPM_PORT. */
static int fpm_accepts(void)
{
	struct sockaddr_in addr;
	int fd, ok;

	fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd == -1)
		return 0;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(PHP_FPM_PORT);
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	ok = connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0;
	close(fd);
	return ok;
}

/* wait_for_fpm waits until PHP-FPM accepts connections. Returns 0, or -1 on timeout, on a stop, or when it died. */
static int wait_for_fpm(void)
{
	int waited, status;
	for (waited = 0; waited < FPM_WAIT_MS; waited += POLL_MS) {
		if (stop_requested)
			return -1;
		if (fpm_accepts())
			return 0;
		if (waitpid(fpm_pid, &status, WNOHANG) == fpm_pid) {
			fpm_pid = 0;
			fprintf(stderr, "launcher: php-fpm exited before listening (exit %d)\n", exit_code(status));
			return -1;
		}
		sleep_ms(POLL_MS);
	}
	fprintf(stderr, "launcher: php-fpm not listening on 127.0.0.1:%d after %d ms\n", PHP_FPM_PORT, FPM_WAIT_MS);
	return -1;
}

/* stop_all stops whichever of the two still runs and waits for it. */
static void stop_all(void)
{
	int status;
	pid_t got;

	if (fpm_pid > 0)
		kill(fpm_pid, SIGQUIT);
	if (nginx_pid > 0)
		kill(nginx_pid, SIGQUIT);
	while (fpm_pid > 0 || nginx_pid > 0) {
		got = waitpid(-1, &status, 0);
		if (got == -1 && errno == ECHILD)
			break;
		if (got == fpm_pid)
			fpm_pid = 0;
		else if (got == nginx_pid)
			nginx_pid = 0;
	}
}

int main(void)
{
	struct sigaction sa;
	int status, code;
	pid_t got;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_stop;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	if (mkdir(NGINX_TMP, 0700) == -1 && errno != EEXIST) {
		fprintf(stderr, "launcher: mkdir %s: %s\n", NGINX_TMP, strerror(errno));
		return 1;
	}

	char *fpm_argv[] = {PHP_FPM, "-F", "-y", PHP_FPM_CONF, NULL};
	fpm_pid = spawn(fpm_argv);
	if (fpm_pid < 0)
		return 1;
	if (wait_for_fpm() == -1) {
		stop_all();
		return stop_requested ? 0 : 1;
	}

	char *nginx_argv[] = {NGINX, "-e", "stderr", NULL};
	nginx_pid = spawn(nginx_argv);
	if (nginx_pid < 0) {
		stop_all();
		return 1;
	}
	if (stop_requested)
		kill(nginx_pid, SIGQUIT);

	/* Wait for the first of the two to exit, reaping any other child on the way. */
	for (;;) {
		got = waitpid(-1, &status, 0);
		if (got == -1) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "launcher: waitpid: %s\n", strerror(errno));
			stop_all();
			return 1;
		}
		if (got == fpm_pid || got == nginx_pid)
			break;
	}

	code = exit_code(status);
	if (!stop_requested)
		fprintf(stderr, "launcher: %s exited (exit %d), stopping the other\n", name_of(got), code);
	if (got == fpm_pid)
		fpm_pid = 0;
	else
		nginx_pid = 0;
	stop_all();
	if (stop_requested)
		return 0;
	return code == 0 ? 1 : code;
}
