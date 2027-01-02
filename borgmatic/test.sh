#!/usr/bin/env bash
# End-to-end tests of the borgmatic image: borgmatic/test.sh <image-ref>
# Every case runs, even after a failure; the script exits non-zero when any case failed. Everything the script makes
# (containers, network, temp folders) is named borgmatic-test-* and removed on exit.
# shellcheck disable=SC2317 # the case functions run through check(), which shellcheck cannot follow
set -euo pipefail

image=${1:?usage: borgmatic/test.sh <image-ref>}
fail=0
tmp=$(mktemp -d /tmp/borgmatic-test-XXXXXX)
net=borgmatic-test-net
helper_image=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

cleanup() {
	local ids
	ids=$(docker ps -aq --filter "name=^borgmatic-test-")
	if [ -n "${ids}" ]; then
		# shellcheck disable=SC2086 # one id per word
		docker rm -f ${ids} >/dev/null
	fi
	docker network rm "${net}" >/dev/null 2>&1 || true
	# Files the containers wrote belong to the test uid: remove them from a container running as root.
	docker run --rm -v "${tmp}:/t" "${helper_image}" sh -c 'rm -rf /t/* /t/.[!.]*' >/dev/null 2>&1 || true
	rm -rf "${tmp}" 2>/dev/null || true
}
trap cleanup EXIT

# check <case-name> <command...>: run the command, record ✅ or ❌ with the last lines of its output.
check() {
	local name=$1 out code
	shift
	# set -e does not apply inside a command run as the condition of an if or ||: run it as a plain statement, in a
	# subshell of its own with -e on, so the first failing command fails the case.
	set +e
	out=$(
		set -e
		"$@" 2>&1
	)
	code=$?
	set -e
	if [ "${code}" = 0 ]; then
		echo "✅ ${name}"
	else
		echo "❌ ${name}: $(tail -n 3 <<<"${out}" | tr '\n' ' ')"
		fail=1
	fi
}

# wait_for <seconds> <command...>: retry the command every half second until it succeeds or the time is up.
wait_for() {
	local deadline=$((SECONDS + $1))
	shift
	until "$@" >/dev/null 2>&1; do
		[ "${SECONDS}" -lt "${deadline}" ] || return 1
		sleep 0.5
	done
}

# The pod's setup, with docker: a uid with no entry in /etc/passwd, no capabilities, a read-only root, /tmp (HOME and
# the runtime folder) and /state (borg's base folder) writable.
uid=10001
hardening=(--user "${uid}:${uid}" --read-only --cap-drop ALL --security-opt no-new-privileges
	--tmpfs /tmp:mode=1777 --tmpfs /state:mode=1777)

# bm <docker run options...> -- <borgmatic arguments...>: borgmatic, as the pod runs it, on the test network.
bm() {
	local opts=()
	while [ "$1" != -- ]; do
		opts+=("$1")
		shift
	done
	shift
	docker run --rm --network "${net}" "${hardening[@]}" -e BORG_PASS=test-passphrase "${opts[@]}" "${image}" "$@"
}

# new_dir <name>: an empty folder of the test uid, as the helper mounts the repository folder.
new_dir() {
	mkdir -p "${tmp}/$1"
	docker run --rm -v "${tmp}/$1:/d" "${helper_image}" chown "${uid}:${uid}" /d
}

docker network create "${net}" >/dev/null
mkdir -p "${tmp}/cfg" "${tmp}/data"
echo "important file" >"${tmp}/data/file.txt"

#==========================================================================================
#  Structure: the versions and the tools
#==========================================================================================
versions() {
	local v
	v=$(docker run --rm "${image}" --version)
	[[ "${v}" == 2.1.* ]] || { echo "borgmatic ${v}"; return 1; }
	v=$(docker run --rm --entrypoint borg "${image}" --version)
	[[ "${v}" == "borg 1.4."* ]] || { echo "${v}"; return 1; }
	v=$(docker run --rm --entrypoint pg_dump "${image}" --version)
	[[ "${v}" == *" 18."* ]] || { echo "${v}"; return 1; }
}

has_tools() {
	docker run --rm --entrypoint sh "${image}" -c '
		for t in borgmatic borg mariadb-dump mariadb pg_dump pg_restore psql ssh sqlite3; do
			command -v "$t" >/dev/null || { echo "missing $t"; exit 1; }
		done'
}

check "versions" versions
check "tools on PATH" has_tools

#==========================================================================================
#  A local repository, as the helper uses it
#==========================================================================================
cat >"${tmp}/cfg/files.yaml" <<'EOF'
source_directories:
  - /data
repositories:
  - path: /repo
    label: local
encryption_passphrase: ${BORG_PASS}
archive_name_format: 'backup-{now:%Y-%m-%dT%H:%M:%S.%f}'
EOF

repo_on_empty_dir() {
	new_dir repo-files
	bm -v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-files:/repo" -- -c /cfg/files.yaml repo-create --encryption repokey
}

repo_create_twice() {
	bm -v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-files:/repo" -- -c /cfg/files.yaml repo-create --encryption repokey
}

backup_files() {
	bm -v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-files:/repo" -v "${tmp}/data:/data:ro" -- -c /cfg/files.yaml create
	bm -v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-files:/repo" -- -c /cfg/files.yaml list | grep . >/dev/null
}

check "repo on an existing empty directory" repo_on_empty_dir
check "repo-create twice" repo_create_twice
check "backup of files" backup_files

#==========================================================================================
#  The databases: TLS required, a dump, a drop, a restore
#==========================================================================================
cat >"${tmp}/cfg/mariadb.yaml" <<'EOF'
source_directories:
  - /data
repositories:
  - path: /repo
    label: local
encryption_passphrase: ${BORG_PASS}
archive_name_format: 'backup-{now:%Y-%m-%dT%H:%M:%S.%f}'
mariadb_databases:
  - name: app
    hostname: borgmatic-test-mariadb
    username: app
    password: ${DB_PASS}
    options: --ssl --skip-ssl-verify-server-cert
EOF

cat >"${tmp}/cfg/postgres.yaml" <<'EOF'
source_directories:
  - /data
repositories:
  - path: /repo
    label: local
encryption_passphrase: ${BORG_PASS}
archive_name_format: 'backup-{now:%Y-%m-%dT%H:%M:%S.%f}'
postgresql_databases:
  - name: app
    hostname: borgmatic-test-postgres
    username: app
    password: ${DB_PASS}
    ssl_mode: require
    format: custom
EOF

backup_restore_mariadb() {
	docker run -d --name borgmatic-test-mariadb --network "${net}" \
		-e MARIADB_ROOT_PASSWORD=root -e MARIADB_DATABASE=app -e MARIADB_USER=app -e MARIADB_PASSWORD=dbpass \
		mariadb:11.8 --require-secure-transport=ON >/dev/null
	local sql=(docker exec borgmatic-test-mariadb mariadb -uapp -pdbpass app)
	wait_for 90 "${sql[@]}" -e 'select 1' || { echo "mariadb did not start"; return 1; }
	"${sql[@]}" -e "create table t (v text); insert into t values ('kept');"
	new_dir repo-mariadb
	local run=(-v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-mariadb:/repo" -v "${tmp}/data:/data:ro" -e DB_PASS=dbpass)
	bm "${run[@]}" -- -c /cfg/mariadb.yaml repo-create --encryption repokey
	bm "${run[@]}" -- -c /cfg/mariadb.yaml create
	"${sql[@]}" -e 'drop table t;'
	bm "${run[@]}" -- -c /cfg/mariadb.yaml restore --archive latest
	[ "$("${sql[@]}" -N -e 'select v from t')" = kept ] || { echo "row not restored"; return 1; }
}

backup_restore_postgres() {
	docker run -d --name borgmatic-test-postgres --network "${net}" \
		-e POSTGRES_USER=app -e POSTGRES_PASSWORD=dbpass -e POSTGRES_DB=app \
		postgres:18 -c ssl=on -c ssl_cert_file=/etc/ssl/certs/ssl-cert-snakeoil.pem \
		-c ssl_key_file=/etc/ssl/private/ssl-cert-snakeoil.key >/dev/null
	local sql=(docker exec borgmatic-test-postgres psql -U app -d app -v ON_ERROR_STOP=1)
	wait_for 90 docker exec borgmatic-test-postgres pg_isready -h 127.0.0.1 -U app || { echo "postgres did not start"; return 1; }
	"${sql[@]}" -c "create table t (v text); insert into t values ('kept');"
	new_dir repo-postgres
	local run=(-v "${tmp}/cfg:/cfg:ro" -v "${tmp}/repo-postgres:/repo" -v "${tmp}/data:/data:ro" -e DB_PASS=dbpass)
	bm "${run[@]}" -- -c /cfg/postgres.yaml repo-create --encryption repokey
	bm "${run[@]}" -- -c /cfg/postgres.yaml create
	"${sql[@]}" -c 'drop table t;'
	bm "${run[@]}" -- -c /cfg/postgres.yaml restore --archive latest
	[ "$("${sql[@]}" -At -c 'select v from t')" = kept ] || { echo "row not restored"; return 1; }
}

check "backup and restore mariadb" backup_restore_mariadb
check "backup and restore postgres" backup_restore_postgres

#==========================================================================================
#  A repository over SSH: a key mounted root-owned, a passwd entry, a checked host key
#==========================================================================================
mkdir -p "${tmp}/keys"
docker run --rm -v "${tmp}/keys:/k" "${helper_image}" sh -c '
	apk add --no-cache openssh-keygen >/dev/null &&
	ssh-keygen -q -t ed25519 -N "" -f /k/host &&
	ssh-keygen -q -t ed25519 -N "" -f /k/client &&
	chmod 0444 /k/client /k/host.pub /k/client.pub && chown 0:0 /k/*' >/dev/null
echo "borgmatic-test-sshd $(cut -d' ' -f1,2 "${tmp}/keys/host.pub")" >"${tmp}/keys/known_hosts"
echo "backup:x:${uid}:${uid}::/tmp/home:/sbin/nologin" >"${tmp}/passwd"
cat >"${tmp}/cfg/ssh.yaml" <<'EOF'
source_directories:
  - /data
repositories:
  - path: ssh://borg@borgmatic-test-sshd/repos/r1
    label: remote
encryption_passphrase: ${BORG_PASS}
archive_name_format: 'backup-{now:%Y-%m-%dT%H:%M:%S.%f}'
ssh_command: ssh -i /keys/client -o UserKnownHostsFile=/keys/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes
EOF

start_sshd() {
	docker run -d --name borgmatic-test-sshd --network "${net}" -v "${tmp}/keys:/keys:ro" "${helper_image}" sh -c '
		apk add --no-cache openssh-server borgbackup >/dev/null &&
		adduser -D -s /bin/sh borg && echo "borg:$(head -c 24 /dev/urandom | base64)" | chpasswd &&
		mkdir -p /repos /home/borg/.ssh && chown borg /repos &&
		echo "command=\"borg serve --restrict-to-path /repos\",restrict $(cat /keys/client.pub)" \
			>/home/borg/.ssh/authorized_keys &&
		chown -R borg /home/borg/.ssh && chmod 0700 /home/borg/.ssh && chmod 0600 /home/borg/.ssh/authorized_keys &&
		cp /keys/host /tmp/host && chmod 0600 /tmp/host &&
		exec /usr/sbin/sshd -D -e -h /tmp/host' >/dev/null
	wait_for 60 docker exec borgmatic-test-sshd sh -c 'nc -z 127.0.0.1 22'
}

ssh_run=(-v "${tmp}/cfg:/cfg:ro" -v "${tmp}/keys:/keys:ro" -v "${tmp}/data:/data:ro")

ssh_repository() {
	start_sshd || { echo "sshd did not start"; docker logs borgmatic-test-sshd 2>&1 | tail -n 5; return 1; }
	local run=("${ssh_run[@]}" -v "${tmp}/passwd:/etc/passwd:ro")
	bm "${run[@]}" -- -c /cfg/ssh.yaml repo-create --encryption repokey
	bm "${run[@]}" -- -c /cfg/ssh.yaml create
	bm "${run[@]}" -- -c /cfg/ssh.yaml list | grep . >/dev/null
}

no_passwd_entry() {
	local out code=0
	out=$(bm "${ssh_run[@]}" -- -c /cfg/ssh.yaml create 2>&1) || code=$?
	[ "${code}" != 0 ] || { echo "backup succeeded without a passwd entry"; return 1; }
	grep -q "No user exists for uid ${uid}" <<<"${out}" || { echo "unexpected failure: ${out}"; return 1; }
}

check "ssh repository" ssh_repository
check "no passwd entry" no_passwd_entry

exit "${fail}"
