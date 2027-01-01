#!/usr/bin/env bash
# End-to-end tests of the php-nginx image: php-nginx/test.sh <image-ref>
# Every case runs, even after a failure; the script exits non-zero when any case failed. Everything the script makes
# (containers, temp folders) is named php-nginx-test-* and removed on exit.
# shellcheck disable=SC2317 # the case functions run through check(), which shellcheck cannot follow
set -euo pipefail

image=${1:?usage: php-nginx/test.sh <image-ref>}
fail=0
tmp=$(mktemp -d /tmp/php-nginx-test-XXXXXX)
helper_image=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

cleanup() {
	local ids
	ids=$(docker ps -aq --filter "name=^php-nginx-test-")
	if [ -n "${ids}" ]; then
		# shellcheck disable=SC2086 # one id per word
		docker rm -f ${ids} >/dev/null
	fi
	# Files the containers wrote belong to the test uid: remove them from a container running as root.
	docker run --rm -v "${tmp}:/t" "${helper_image}" sh -c 'rm -rf /t/* /t/.[!.]*' >/dev/null 2>&1 || true
	rm -rf "${tmp}" 2>/dev/null || true
}
trap cleanup EXIT

# check <case-name> <command...>: run the command, record ✅ or ❌ with the last lines of its output.
check() {
	local name=$1 out
	shift
	if out=$("$@" 2>&1); then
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

#==========================================================================================
#  Structure: PHP 8.4 with the extensions the sites need, nginx, the launcher
#==========================================================================================
extensions="bcmath ctype curl dom exif fileinfo gd iconv intl mbstring mysqli openssl pdo_mysql pdo_pgsql pdo_sqlite
pgsql Phar session SimpleXML sodium tokenizer xml xmlreader xmlwriter zip"

php_is_84() {
	local version
	version=$(docker run --rm --entrypoint /usr/bin/php "${image}" -r 'echo PHP_VERSION;')
	[[ "${version}" == 8.4.* ]] || { echo "PHP ${version}"; return 1; }
}

has_extensions() {
	local modules missing=0 ext
	modules=$(docker run --rm --entrypoint /usr/bin/php "${image}" -m)
	for ext in ${extensions}; do
		grep -qxF "${ext}" <<<"${modules}" || { echo "missing ${ext}"; missing=1; }
	done
	grep -qxF "Zend OPcache" <<<"${modules}" || { echo "missing Zend OPcache"; missing=1; }
	return "${missing}"
}

has_nginx() {
	docker run --rm --entrypoint /usr/sbin/nginx "${image}" -v 2>&1 | grep -q '^nginx version: nginx/'
}

default_user_is_nonroot() {
	[ "$(docker image inspect --format '{{.Config.User}}' "${image}")" = "65532:65532" ]
}

check "php 8.4" php_is_84
check "php extensions" has_extensions
check "nginx present" has_nginx
check "nonroot default user" default_user_is_nonroot

#==========================================================================================
#  Serving: as a tenant's pod runs it
#==========================================================================================
# The role's setup, with docker: the tenant's uid, no capabilities, read-only root, /tmp and /run world-writable (an
# emptyDir), the site's folder owned by the tenant.
uid=10001
hardening=(--user "${uid}:${uid}" --read-only --cap-drop ALL --security-opt no-new-privileges
	--tmpfs /tmp:mode=1777 --tmpfs /run:mode=1777)

mkdir -p "${tmp}/www"
cat >"${tmp}/www/index.php" <<'EOF'
<?php
header('Content-Type: text/plain');
switch ($_GET['case'] ?? '') {
case 'ini':
    echo ini_get('memory_limit'), ' ', ini_get('opcache.enable'), ' ', date_default_timezone_get();
    break;
case 'env':
    echo getenv('MARIADB_HOST');
    break;
case 'https':
    echo $_SERVER['HTTPS'] ?? 'off';
    break;
case 'post':
    echo strlen($_POST['blob'] ?? '');
    break;
case 'write':
    file_put_contents(__DIR__ . '/written.txt', 'x');
    echo 'written';
    break;
case 'mysqli':
    echo defined('MYSQLI_CLIENT_SSL') ? 'yes' : 'no';
    break;
default:
    echo 'index ', $_SERVER['REQUEST_URI'];
}
EOF
echo 'static file' >"${tmp}/www/page.txt"
echo 'SECRET=1' >"${tmp}/www/.env"
echo 'dump' >"${tmp}/www/backup.sql"
docker run --rm -v "${tmp}:/t" "${helper_image}" sh -c "chown -R ${uid}:${uid} /t/www && chmod -R u+rwX,go-rwx /t/www"

docker run -d --name php-nginx-test-web "${hardening[@]}" \
	-e MARIADB_HOST=db.example -e PHP_MEMORY_LIMIT=128M -e PHP_DATE_TIMEZONE=Europe/Zurich \
	-v "${tmp}/www:/var/www/html" "${image}" >/dev/null

# get <path> [wget options...]: the body of a page of the running site.
get() {
	local path=$1
	shift
	docker exec php-nginx-test-web wget -qO- "$@" "http://127.0.0.1:8080${path}"
}

# status <path>: the HTTP status of a page of the running site.
status() {
	docker exec php-nginx-test-web wget -S -O /dev/null "http://127.0.0.1:8080$1" 2>&1 |
		grep -oE 'HTTP/1\.[01] [0-9]{3}' | head -n 1 | cut -d' ' -f2
}

# body_is <expected> <path> [wget options...]
body_is() {
	local want=$1 got
	shift
	got=$(get "$@") || { echo "request failed"; return 1; }
	[ "${got}" = "${want}" ] || { echo "got \"${got}\", want \"${want}\""; return 1; }
}

# status_is <expected> <path>
status_is() {
	local got
	got=$(status "$2")
	[ "${got}" = "$1" ] || { echo "status ${got}, want $1"; return 1; }
}

starts() {
	wait_for 15 get /healthcheck || { docker logs php-nginx-test-web 2>&1 | tail -n 5; return 1; }
	body_is OK /healthcheck
}

large_post() {
	# 2 MB: past nginx's in-memory buffer, so the body goes through nginx's temp folder on /tmp
	docker exec php-nginx-test-web sh -c \
		'head -c 1500000 /dev/zero | base64 -w0 | sed "s/^/blob=/" >/tmp/post.txt && wc -c </tmp/post.txt' >/dev/null
	body_is 2000000 '/?case=post' --post-file=/tmp/post.txt
}

written_by_tenant() {
	body_is written '/?case=write' || return 1
	local owner
	owner=$(docker exec php-nginx-test-web stat -c '%u:%g' /var/www/html/written.txt)
	[ "${owner}" = "${uid}:${uid}" ] || { echo "owner ${owner}"; return 1; }
}

tz_works() {
	local zone
	zone=$(docker exec -e TZ=Europe/Zurich php-nginx-test-web date +%Z)
	[[ "${zone}" == CE*T ]] || { echo "date says ${zone}"; return 1; }
}

check "starts read-only as the tenant" starts
check "php page" body_is "index /" /
check "unknown path goes to index.php" body_is "index /some/page" /some/page
check "env reaches php" body_is db.example '/?case=env'
check "php settings from env" body_is "128M 1 Europe/Zurich" '/?case=ini'
check "https from X-Forwarded-Proto" body_is on '/?case=https' --header 'X-Forwarded-Proto: https'
check "mysqli for wordpress" body_is yes '/?case=mysqli'
check "static file" body_is "static file" /page.txt
check "dotfile refused" status_is 403 /.env
check "dump refused" status_is 403 /backup.sql
check "large post" large_post
check "files owned by the tenant" written_by_tenant
check "time zones" tz_works

#==========================================================================================
#  Lifecycle: stop, and either process dying
#==========================================================================================
stops_cleanly() {
	local start code
	start=${SECONDS}
	docker stop -t 10 php-nginx-test-web >/dev/null
	code=$(docker inspect -f '{{.State.ExitCode}}' php-nginx-test-web)
	[ "${code}" = 0 ] || { echo "exit ${code}"; return 1; }
	[ $((SECONDS - start)) -lt 5 ] || { echo "took $((SECONDS - start)) s"; return 1; }
}

# dies_with <process>: killing the process stops the container with a non-zero exit.
dies_with() {
	local name=php-nginx-test-kill code
	docker rm -f "${name}" >/dev/null 2>&1 || true
	docker run -d --name "${name}" "${hardening[@]}" "${image}" >/dev/null
	wait_for 15 docker exec "${name}" wget -qO- http://127.0.0.1:8080/healthcheck || { echo "did not start"; return 1; }
	docker exec "${name}" pkill -KILL -o "$1"
	wait_for 10 sh -c "[ \"\$(docker inspect -f '{{.State.Running}}' ${name})\" = false ]" ||
		{ echo "still running"; return 1; }
	code=$(docker inspect -f '{{.State.ExitCode}}' "${name}")
	[ "${code}" != 0 ] || { echo "exit 0"; return 1; }
	docker logs "${name}" 2>&1 | grep -q "launcher: .* exited" || { echo "no launcher message"; return 1; }
}

starts_without_tmp_fails() {
	local code=0
	docker run --rm --user "${uid}:${uid}" --read-only --tmpfs /run:mode=1777 "${image}" >/dev/null 2>&1 || code=$?
	[ "${code}" = 1 ] || { echo "exit ${code}, want 1"; return 1; }
}

check "stops cleanly" stops_cleanly
check "exits when php-fpm dies" dies_with php-fpm
check "exits when nginx dies" dies_with nginx
check "no writable /tmp fails at start" starts_without_tmp_fails

exit "${fail}"
