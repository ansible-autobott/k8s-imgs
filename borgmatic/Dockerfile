# borgmatic: borgmatic, BorgBackup and the database clients in one image that runs as any uid on a read-only root
# filesystem, for the backup CronJobs of autobott-k8s (namespaces under the "restricted" Pod Security level). The
# official borgmatic image needs root; this one is Alpine's own packages and nothing else. See README.md.

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# A failing command in a pipe fails the step.
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# The packages of Alpine 3.25 at build time: borgmatic and borg, the MariaDB and PostgreSQL 18 clients (mariadb-dump,
# pg_dump, pg_restore), the ssh client for remote repositories, sqlite, and the time zones (TZ). Unpinned: a published
# version is never rebuilt, and test.sh checks the versions.
# hadolint ignore=DL3018
RUN apk add --no-cache \
        borgbackup \
        borgmatic \
        mariadb-client \
        postgresql18-client \
        openssh-client-default \
        sqlite \
        tzdata \
        ca-certificates

# Every path borg, borgmatic and ssh write to is in /tmp or /state: the pod mounts a writable volume on each.
# BORG_USERNAME: borg stores the user in every archive and fails without one, and the uid has no passwd entry.
ENV HOME=/tmp/home \
    XDG_RUNTIME_DIR=/tmp/run \
    BORG_BASE_DIR=/state/borg \
    XDG_STATE_HOME=/state \
    BORG_USERNAME=backup

ENTRYPOINT ["borgmatic"]
