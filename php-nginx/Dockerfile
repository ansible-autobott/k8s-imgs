# php-nginx: nginx and PHP-FPM 8.4 in one non-root container, for the sites of the vhosts role in autobott-k8s. Alpine's
# own packages, a small launcher of ours as PID 1 in place of an init system, and a config that runs on a read-only
# root filesystem with /tmp and /run writable. See README.md.

#==========================================================================================
#  Build: the launcher (nothing else of this stage ships)
#==========================================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS build

# Build tools of the build stage only: unpinned, since nothing of them ships in the image.
# hadolint ignore=DL3018
RUN apk add --no-cache build-base

WORKDIR /src
COPY launcher.c /src/
RUN gcc -static -Os -Wall -Wextra -Werror -o launcher launcher.c && strip launcher

#==========================================================================================
#  Final: Alpine with PHP 8.4 and nginx
#==========================================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# A failing command in a pipe fails the step.
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# The packages of Alpine 3.25 at build time: PHP 8.4 and the extensions WordPress, Joomla, Nextcloud-like apps and
# Laravel ask for, nginx, and the time zones (TZ). Unpinned: a published version is never rebuilt, and test.sh checks
# the PHP version and every extension.
# hadolint ignore=DL3018
RUN apk add --no-cache \
        nginx \
        tzdata \
        php84 \
        php84-fpm \
        php84-bcmath \
        php84-ctype \
        php84-curl \
        php84-dom \
        php84-exif \
        php84-fileinfo \
        php84-gd \
        php84-iconv \
        php84-intl \
        php84-mbstring \
        php84-mysqli \
        php84-opcache \
        php84-openssl \
        php84-pdo \
        php84-pdo_mysql \
        php84-pdo_pgsql \
        php84-pdo_sqlite \
        php84-pgsql \
        php84-phar \
        php84-session \
        php84-simplexml \
        php84-sodium \
        php84-tokenizer \
        php84-xml \
        php84-xmlreader \
        php84-xmlwriter \
        php84-zip \
    # php for the command line (WP-CLI, composer)
    && ln -s /usr/bin/php84 /usr/bin/php \
    # Only our config: no Alpine pool, no Alpine server block
    && rm -rf /etc/php84/php-fpm.d /etc/nginx/http.d \
    # nginx's built-in temp paths are /var/lib/nginx/tmp/*: they go to /tmp/nginx (the launcher creates it), since the
    # root filesystem is read-only. Any uid may enter /var/lib/nginx, the container's uid is the tenant's.
    && rm -rf /var/lib/nginx/tmp \
    && ln -s /tmp/nginx /var/lib/nginx/tmp \
    && chmod 0755 /var/lib/nginx \
    && mkdir -p /etc/nginx/conf.d /var/www/html

COPY php-fpm.conf /etc/php84/php-fpm.conf
COPY php.ini /etc/php84/conf.d/99-image.ini
COPY nginx.conf /etc/nginx/nginx.conf
COPY default.conf /etc/nginx/conf.d/default.conf
COPY --from=build /src/launcher /usr/bin/launcher

# The settings of php.ini and php-fpm.conf: a deployment overrides any of them with its own environment.
ENV PHP_MEMORY_LIMIT=256M \
    PHP_UPLOAD_MAX_FILE_SIZE=64M \
    PHP_POST_MAX_SIZE=64M \
    PHP_DATE_TIMEZONE=UTC \
    PHP_OPCACHE_ENABLE=1 \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=1 \
    PHP_OPCACHE_REVALIDATE_FREQ=2 \
    PHP_FPM_PM_CONTROL=ondemand \
    PHP_FPM_PM_MAX_CHILDREN=5 \
    PHP_FPM_PM_START_SERVERS=2 \
    PHP_FPM_PM_MIN_SPARE_SERVERS=1 \
    PHP_FPM_PM_MAX_SPARE_SERVERS=3

WORKDIR /var/www/html
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/bin/launcher"]
