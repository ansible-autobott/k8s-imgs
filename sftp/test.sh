#!/usr/bin/env bash
# End-to-end tests of the sftp image: sftp/test.sh <image-ref>
# Every case runs, even after a failure; the script exits non-zero when any case failed. Everything the script makes
# (containers, networks, temp folders) is named sftp-test-* and removed on exit.
# shellcheck disable=SC2317 # the case functions run through check(), which shellcheck cannot follow
set -euo pipefail

image=${1:?usage: sftp/test.sh <image-ref>}
fail=0
tmp=$(mktemp -d /tmp/sftp-test-XXXXXX)

cleanup() {
	local ids
	ids=$(docker ps -aq --filter "name=^sftp-test-")
	if [ -n "${ids}" ]; then
		# shellcheck disable=SC2086 # one id per word
		docker rm -f ${ids} >/dev/null
	fi
	docker network rm sftp-test-net >/dev/null 2>&1 || true
	# Files the containers wrote belong to the test uids: remove them from a container running as root.
	docker run --rm -v "${tmp}:/t" --entrypoint /bin/rm "${client_image:-alpine}" -rf /t/. >/dev/null 2>&1 || true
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

#==========================================================================================
#  Structure: the binaries, and nothing else that would give a tenant a tool
#==========================================================================================
docker create --name sftp-test-export "${image}" >/dev/null
docker export sftp-test-export | tar -t >"${tmp}/files.txt"
docker rm sftp-test-export >/dev/null

binaries="usr/sbin/sshd usr/libexec/sshd-session usr/libexec/sshd-auth usr/bin/ssh-agent usr/bin/ssh-add"

has_binaries() {
	local missing=0 f
	for f in ${binaries}; do
		grep -qxF "${f}" "${tmp}/files.txt" || { echo "missing ${f}"; missing=1; }
	done
	docker run --rm --entrypoint /usr/sbin/sshd "${image}" -V 2>&1 | grep -q '^OpenSSH_10\.7p2' ||
		{ echo "sshd -V is not OpenSSH_10.7p2"; missing=1; }
	return "${missing}"
}

has_no_shell() {
	local found=0 f
	for f in bin/sh bin/busybox bin/bash usr/bin/sh sbin/apk usr/bin/apt usr/bin/dpkg; do
		grep -qxF "${f}" "${tmp}/files.txt" && { echo "found ${f}"; found=1; }
	done
	return "${found}"
}

has_no_openssl() {
	local version
	version=$(docker run --rm --entrypoint /usr/sbin/sshd "${image}" -V 2>&1) || true
	grep -q '^OpenSSH_' <<<"${version}" || { echo "sshd -V did not run: ${version}"; return 1; }
	# A build without OpenSSL says so in its version line: "OpenSSH_10.7p2, without OpenSSL".
	grep -q ', without OpenSSL' <<<"${version}" || { echo "built with OpenSSL: ${version}"; return 1; }
}

default_user_is_nonroot() {
	[ "$(docker image inspect --format '{{.Config.User}}' "${image}")" = "65532:65532" ]
}

check "binaries present" has_binaries
check "no shell" has_no_shell
check "no openssl" has_no_openssl
check "nonroot default user" default_user_is_nonroot

exit "${fail}"
