/*
 * agent-launcher <socket-path> <private-key-path>
 *
 * The entrypoint of the agent container: starts ssh-agent in the foreground on <socket-path>, loads the private host
 * key with ssh-add, then stays with the agent until it exits. The image has no shell, so this replaces the two lines
 * of shell it would otherwise take.
 *
 *  - a stale socket left by a killed agent (the socket folder outlives the container) is removed first: ssh-agent
 *    refuses to bind an existing path;
 *  - when the key cannot be loaded, the agent is stopped and the launcher exits 1: never an agent without its key;
 *  - SIGTERM and SIGINT go to the agent; a stop asked for this way exits 0.
 *
 * Exit status: 0 on a requested stop, 1 on a start-up failure, 2 on wrong arguments, else the agent's own.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define SSH_AGENT "/usr/bin/ssh-agent"
#define SSH_ADD "/usr/bin/ssh-add"
#define SOCKET_WAIT_MS 5000
#define POLL_MS 50

static volatile sig_atomic_t stop_requested = 0;
static volatile pid_t agent_pid = 0;

static void on_stop(int sig)
{
	stop_requested = 1;
	if (agent_pid > 0)
		kill(agent_pid, sig);
}

static void sleep_ms(long ms)
{
	struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
	while (nanosleep(&ts, &ts) == -1 && errno == EINTR)
		;
}

/* spawn runs argv[0] with envp in a child and returns its pid, or -1. */
static pid_t spawn(char *const argv[], char *const envp[])
{
	pid_t pid = fork();
	if (pid == 0) {
		execve(argv[0], argv, envp);
		fprintf(stderr, "agent-launcher: exec %s: %s\n", argv[0], strerror(errno));
		_exit(127);
	}
	if (pid < 0)
		fprintf(stderr, "agent-launcher: fork: %s\n", strerror(errno));
	return pid;
}

/* wait_child waits for pid, reaping any other child on the way (PID 1 inherits orphans). Returns the raw status. */
static int wait_child(pid_t pid)
{
	int status;
	pid_t got;
	for (;;) {
		got = waitpid(-1, &status, 0);
		if (got == pid)
			return status;
		if (got == -1 && errno != EINTR)
			return -1;
	}
}

static int exit_code(int status)
{
	if (status == -1)
		return 1;
	if (WIFEXITED(status))
		return WEXITSTATUS(status);
	if (WIFSIGNALED(status))
		return 128 + WTERMSIG(status);
	return 1;
}

static int stop_agent(void)
{
	kill(agent_pid, SIGTERM);
	wait_child(agent_pid);
	return 1;
}

/* remove_stale_socket removes a socket left at path; any other kind of file there is an error. */
static int remove_stale_socket(const char *path)
{
	struct stat st;
	if (lstat(path, &st) == -1)
		return errno == ENOENT ? 0 : -1;
	if (!S_ISSOCK(st.st_mode)) {
		fprintf(stderr, "agent-launcher: %s exists and is not a socket\n", path);
		return -1;
	}
	if (unlink(path) == -1) {
		fprintf(stderr, "agent-launcher: remove stale socket %s: %s\n", path, strerror(errno));
		return -1;
	}
	return 0;
}

/* wait_for_socket waits until the agent created its socket, or returns -1 on timeout or when the agent died. */
static int wait_for_socket(const char *path)
{
	struct stat st;
	int waited, status;
	for (waited = 0; waited < SOCKET_WAIT_MS; waited += POLL_MS) {
		if (stat(path, &st) == 0 && S_ISSOCK(st.st_mode))
			return 0;
		if (waitpid(agent_pid, &status, WNOHANG) == agent_pid) {
			agent_pid = 0;
			fprintf(stderr, "agent-launcher: ssh-agent exited before creating %s\n", path);
			return -1;
		}
		sleep_ms(POLL_MS);
	}
	fprintf(stderr, "agent-launcher: no socket at %s after %d ms\n", path, SOCKET_WAIT_MS);
	return -1;
}

int main(int argc, char *argv[])
{
	struct sigaction sa;
	char auth_sock[4096];
	pid_t add_pid;
	int status;

	if (argc != 3) {
		fprintf(stderr, "usage: agent-launcher <socket-path> <private-key-path>\n");
		return 2;
	}
	const char *socket_path = argv[1];
	const char *key_path = argv[2];

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_stop;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	if (remove_stale_socket(socket_path) == -1)
		return 1;

	char *agent_argv[] = {SSH_AGENT, "-D", "-a", (char *)socket_path, NULL};
	char *no_env[] = {NULL};
	agent_pid = spawn(agent_argv, no_env);
	if (agent_pid < 0)
		return 1;
	if (stop_requested)
		kill(agent_pid, SIGTERM);

	if (wait_for_socket(socket_path) == -1)
		return agent_pid > 0 ? stop_agent() : 1;

	if (snprintf(auth_sock, sizeof(auth_sock), "SSH_AUTH_SOCK=%s", socket_path) >= (int)sizeof(auth_sock)) {
		fprintf(stderr, "agent-launcher: socket path too long\n");
		return stop_agent();
	}
	char *add_argv[] = {SSH_ADD, "-q", (char *)key_path, NULL};
	char *add_env[] = {auth_sock, NULL};
	add_pid = spawn(add_argv, add_env);
	if (add_pid < 0)
		return stop_agent();
	status = wait_child(add_pid);
	if (exit_code(status) != 0) {
		fprintf(stderr, "agent-launcher: ssh-add could not load %s (exit %d)\n", key_path, exit_code(status));
		return stop_agent();
	}

	status = wait_child(agent_pid);
	return stop_requested ? 0 : exit_code(status);
}
