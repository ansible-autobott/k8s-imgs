# borgmatic

borgmatic, BorgBackup and the database clients in one image that runs as **any uid on a read-only root filesystem**,
for the backup CronJobs of `autobott-k8s`. The official borgmatic image needs root (its `/etc` and `/usr` are mode 0744
and its init system starts as root), so it cannot run in a namespace with the `restricted` Pod Security level.

- Alpine 3.25 with its own packages: borgmatic **2.1**, borg **1.4**, `mariadb-dump` and `mariadb`, PostgreSQL **18**
  (`pg_dump`, `pg_restore`, `psql`), the `ssh` client, `sqlite3`, and the time zones (`TZ`).
- `ENTRYPOINT ["borgmatic"]`, no `USER` (the pod sets it), no init system.
- For `linux/amd64` and `linux/arm64`.

## The pod

| Mount | What |
|---|---|
| `/tmp` | an `emptyDir`: `HOME` (`/tmp/home`) and borgmatic's runtime folder (`XDG_RUNTIME_DIR=/tmp/run`, where it puts the database dumps it streams to borg) |
| `/state` | an `emptyDir` or a volume: borg's cache, config and security files (`BORG_BASE_DIR=/state/borg`) and borgmatic's state (`XDG_STATE_HOME=/state`) |
| the repository | for a local repository, a folder owned by the container's uid, mounted where the configuration's `repositories` says. `borg` initializes the repository in the empty folder itself |
| the borgmatic configuration | a ConfigMap or Secret, read with `-c <file>` |
| the sources | whatever the configuration backs up, mounted read-only |

`borgmatic repo-create --encryption repokey` is safe to repeat: it exits 0 when the repository exists.

The environment sets `HOME`, `XDG_RUNTIME_DIR`, `BORG_BASE_DIR`, `XDG_STATE_HOME` and `BORG_USERNAME=backup` (borg stores
a user name in every archive and fails without one, and the uid has no passwd entry).

Secrets reach the configuration through borgmatic's `${VAR}` interpolation, from the pod's environment: the repository
passphrase (`encryption_passphrase: ${BORG_PASS}`) and the database passwords.

### The archive name

borgmatic's default archive name starts with the container's hostname, and it only lists, restores and prunes the
archives of the current hostname. A pod's hostname changes on every run, so set a fixed `archive_name_format` in the
configuration (`backup-{now:%Y-%m-%dT%H:%M:%S.%f}`): borgmatic then matches on that.

## Databases

- **MariaDB**: `mariadb_databases` with `options: --ssl --skip-ssl-verify-server-cert` (the shared server requires TLS
  and has its own certificate).
- **PostgreSQL**: `postgresql_databases` with `ssl_mode: require` and `format: custom`. The client is PostgreSQL 18:
  the server must be 18 or older.

## A repository over SSH

ssh needs two things of the pod that a non-root uid does not have:

1. **A passwd entry for the uid.** Without one, ssh exits with `No user exists for uid 10001`. Mount a one-line file
   on `/etc/passwd` (a ConfigMap with `subPath`), e.g. `backup:x:10001:10001::/tmp/home:/sbin/nologin`.
2. **The private key, readable by the uid.** Mount it from a Secret with mode `0444`, owned by root: ssh only refuses a
   key that others can read when the key belongs to the running user. Set `ssh_command` so that the host key is
   checked and nothing prompts:

       ssh_command: ssh -i /keys/client -o UserKnownHostsFile=/keys/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes

   The server restricts the key in its `authorized_keys`: `command="borg serve --restrict-to-path /repos",restrict <key>`.

## Test

    make test image=borgmatic

`test.sh` runs the image with docker as the pod runs it (uid 10001 with no passwd entry, no capabilities, read-only
root, `/tmp` and `/state` as writable tmpfs) and checks: the versions and the tools on `PATH`; `repo-create` on an
empty folder owned by the uid, and a second `repo-create`; a backup of files; a backup, a table drop and a restore of
MariaDB 11.8 (TLS required) and of PostgreSQL 18 (TLS on); a backup to a repository over SSH with a root-owned 0444
key, a passwd mount and a checked host key; and that the same backup without the passwd mount fails.
