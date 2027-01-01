# php-nginx

nginx and PHP-FPM 8.4 in one non-root container, for the sites of the `vhosts` role in `autobott-k8s`. It replaces
`serversideup/php:8.4-fpm-nginx`: the same port, health check, mount paths and `PHP_*` variables, plus the extensions
WordPress needs (`mysqli`, `gd`, `intl`, `exif`), which that image lacks.

- Alpine 3.25 with its own packages: PHP **8.4**, nginx **1.30**, and the time zones (`TZ`).
- No init system: `/usr/bin/launcher` (ours, a small C program) is PID 1. It starts PHP-FPM, waits until PHP-FPM
  listens, then starts nginx. A stop (SIGTERM) stops both gracefully and exits 0. When either dies on its own, the
  launcher stops the other and exits non-zero, so the pod restarts rather than run half a site.
- Runs as any uid (the role uses the tenant's) on a **read-only root filesystem**. Only `/tmp` and `/run` must be
  writable (an `emptyDir` each).
- About 85 MB on disk, for `linux/amd64` and `linux/arm64`.

PHP extensions beyond the core: `bcmath`, `ctype`, `curl`, `dom`, `exif`, `fileinfo`, `gd`, `iconv`, `intl`,
`mbstring`, `mysqli`, `opcache`, `openssl`, `pdo_mysql`, `pdo_pgsql`, `pdo_sqlite`, `pgsql`, `phar`, `session`,
`simplexml`, `sodium`, `tokenizer`, `xml`, `xmlreader`, `xmlwriter`, `zip`. No `imagick` (WordPress falls back to `gd`).

## The pod

| Mount | What |
|---|---|
| `/var/www/html` | the site, owned by the container's uid |
| `/tmp` | an `emptyDir`: PHP's sessions, uploads and temp files, and nginx's temp files (`/tmp/nginx`) |
| `/run` | an `emptyDir`: nginx's pid file |
| `/etc/nginx/nginx.conf`, `/etc/nginx/conf.d/default.conf` | optional: a deployment's own nginx config. `nginx.conf` must keep `daemon off;` |

The image's own config serves PHP from `/var/www/html` on port **8080**: unknown paths go to `/index.php`, dotfiles
(except `/.well-known`) and backups, dumps, logs and config files answer 403, and `X-Forwarded-Proto: https` sets
PHP's `HTTPS=on`. `/healthcheck` is PHP-FPM's ping: it answers `OK` while PHP-FPM serves. PHP-FPM listens on
`127.0.0.1:9000`, reads every variable of the container's environment (`clear_env = no`: the database logins reach
the site), and logs to stderr; nginx logs to stdout and stderr.

## Settings

Environment variables, with their defaults (the names are `serversideup/php`'s):

| Variable | Default | Sets |
|---|---|---|
| `PHP_MEMORY_LIMIT` | `256M` | `memory_limit` |
| `PHP_UPLOAD_MAX_FILE_SIZE` | `64M` | `upload_max_filesize` |
| `PHP_POST_MAX_SIZE` | `64M` | `post_max_size` (nginx's `client_max_body_size` is in its config: 64M in the image's) |
| `PHP_DATE_TIMEZONE` | `UTC` | `date.timezone` (`TZ` sets the time zone of the processes) |
| `PHP_OPCACHE_ENABLE` | `1` | `opcache.enable` |
| `PHP_OPCACHE_VALIDATE_TIMESTAMPS` | `1` | `opcache.validate_timestamps` |
| `PHP_OPCACHE_REVALIDATE_FREQ` | `2` | `opcache.revalidate_freq` (seconds) |
| `PHP_FPM_PM_CONTROL` | `ondemand` | `pm`: `ondemand` (no worker while idle), `dynamic` or `static` |
| `PHP_FPM_PM_MAX_CHILDREN` | `5` | `pm.max_children` |
| `PHP_FPM_PM_START_SERVERS` | `2` | `pm.start_servers` (`dynamic`) |
| `PHP_FPM_PM_MIN_SPARE_SERVERS` | `1` | `pm.min_spare_servers` (`dynamic`) |
| `PHP_FPM_PM_MAX_SPARE_SERVERS` | `3` | `pm.max_spare_servers` (`dynamic`) |

## Moving the vhosts role to this image

Set `k8s_vhosts.image` to `ghcr.io/ansible-autobott/php-nginx:<version>`. Nothing else must change: the role's
ConfigMap `nginx` and its `PHP_*` variables work as they are. The `serversideup` variables (`DISABLE_DEFAULT_CONFIG`,
`S6_*`, `SHOW_WELCOME_MESSAGE`) and the `emptyDir`s on `/var/cache/nginx` and `/var/log/nginx` do nothing here and can
go.

## Test

    make test image=php-nginx

`test.sh` runs the image with docker as the role runs it (uid 10001, no capabilities, read-only root, `/tmp` and
`/run` as world-writable tmpfs) and checks: PHP 8.4 and every extension; the PHP page, the fallback to `index.php`, the
environment and the `PHP_*` settings reaching PHP, `HTTPS` from `X-Forwarded-Proto`, `mysqli`; a static file;
dotfiles and dumps refused; a 2 MB POST through nginx's temp folder; files written with the tenant's uid; time zones;
a clean stop; the container exiting when either PHP-FPM or nginx dies; and a start without a writable `/tmp` failing.
