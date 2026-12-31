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
	docker run --rm -v "${tmp}:/t" "${helper_image:-alpine}" sh -c 'rm -rf /t/* /t/.[!.]*' >/dev/null 2>&1 || true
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

binaries="usr/sbin/sshd usr/libexec/sshd-session usr/libexec/sshd-auth usr/bin/ssh-agent usr/bin/ssh-add usr/bin/agent-launcher"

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

#==========================================================================================
#  Agent: the launcher starts ssh-agent and loads the host key
#==========================================================================================
# The pod's setup, with docker: one uid for every container (the tenant's), no capabilities, read-only root, the
# socket folder a 0777 folder (an emptyDir), the key a root-owned 0444 read-only file (a Secret's subPath mount).
uid=10001
helper_image=alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

hardening=(--user "${uid}:${uid}" --read-only --cap-drop ALL --security-opt no-new-privileges)
socket=/run/agent/agent.sock

# as_root <command...>: run a command in a root container with the temp folder at /t, to make root-owned files.
as_root() {
	docker run --rm -v "${tmp}:/t" "${helper_image}" "$@"
}

mkdir -p "${tmp}/keys" "${tmp}/run" "${tmp}/run-bad"
chmod 0777 "${tmp}/run" "${tmp}/run-bad"
mkdir -p "${tmp}/etc"
ssh-keygen -q -t ed25519 -N '' -C sftp-test-host -f "${tmp}/keys/host"
: >"${tmp}/keys/empty"
# The tenant's login, as the role writes it: ssh-agent and sshd both need the uid in passwd.
printf 'root:x:0:0:root:/root:/sbin/nologin\nalice:x:%s:%s:alice:/data:/sbin/nologin\n' "${uid}" "${uid}" >"${tmp}/etc/passwd"
printf 'root:x:0:\nalice:x:%s:\n' "${uid}" >"${tmp}/etc/group"
as_root sh -c 'chown 0:0 /t/keys/* /t/etc/* && chmod 0444 /t/keys/* /t/etc/*'

# start_agent <name> <socket-folder> <key-file>: run the agent container detached.
start_agent() {
	docker run -d --name "$1" "${hardening[@]}" \
		-v "${tmp}/etc/passwd:/etc/passwd:ro" -v "${tmp}/etc/group:/etc/group:ro" \
		-v "$2:/run/agent" \
		-v "$3:/etc/ssh/hostkeys/ssh_host_ed25519_key:ro" \
		--entrypoint /usr/bin/agent-launcher "${image}" "${socket}" /etc/ssh/hostkeys/ssh_host_ed25519_key >/dev/null
}

# agent_keys <socket-folder> [uid]: list the agent's keys, as a client of the same image would.
agent_keys() {
	local user=${2:-${uid}}
	docker run --rm --user "${user}:${user}" --read-only --cap-drop ALL --security-opt no-new-privileges \
		-v "$1:/run/agent" -e SSH_AUTH_SOCK="${socket}" --entrypoint /usr/bin/ssh-add "${image}" -L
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

# serves_host_key <socket-folder>: the agent lists exactly the host key.
serves_host_key() {
	local listed expected
	wait_for 10 agent_keys "$1" || { echo "the agent did not answer"; return 1; }
	listed=$(agent_keys "$1" | cut -d' ' -f1,2)
	expected=$(cut -d' ' -f1,2 "${tmp}/keys/host.pub")
	[ "${listed}" = "${expected}" ] || { echo "listed: ${listed}"; return 1; }
}

agent_serves_key() {
	start_agent sftp-test-agent "${tmp}/run" "${tmp}/keys/host"
	serves_host_key "${tmp}/run"
}

stale_socket() {
	# A kill, not a stop: ssh-agent removes its socket when it is stopped, a crash or an OOM kill leaves it behind.
	docker kill sftp-test-agent >/dev/null
	[ -S "${tmp}/run/agent.sock" ] || { echo "no stale socket left to test with"; return 1; }
	docker start sftp-test-agent >/dev/null
	serves_host_key "${tmp}/run"
}

bad_agent_stopped() {
	[ "$(docker inspect -f '{{.State.Running}}' sftp-test-agent-bad)" = false ]
}

bad_key_fails() {
	local code
	start_agent sftp-test-agent-bad "${tmp}/run-bad" "${tmp}/keys/empty"
	wait_for 10 bad_agent_stopped ||
		{ echo "still running after 10 s"; return 1; }
	code=$(docker inspect -f '{{.State.ExitCode}}' sftp-test-agent-bad)
	# 1 is the launcher's own failure; 127 would mean it never ran
	[ "${code}" -eq 1 ] || { echo "exit ${code}, want 1"; return 1; }
	! agent_keys "${tmp}/run-bad" >/dev/null 2>&1 || { echo "an agent still serves"; return 1; }
}

other_uid_refused() {
	agent_keys "${tmp}/run" >/dev/null || { echo "the agent does not answer its own uid"; return 1; }
	! agent_keys "${tmp}/run" 10002
}

usage() {
	local code=0
	docker run --rm "${hardening[@]}" --entrypoint /usr/bin/agent-launcher "${image}" >/dev/null 2>&1 || code=$?
	[ "${code}" -eq 2 ] || { echo "exit ${code}, want 2"; return 1; }
}

sigterm() {
	local start code
	start=${SECONDS}
	docker stop -t 5 sftp-test-agent >/dev/null
	code=$(docker inspect -f '{{.State.ExitCode}}' sftp-test-agent)
	[ $((SECONDS - start)) -lt 5 ] || { echo "took $((SECONDS - start)) s: SIGTERM not handled"; return 1; }
	[ "${code}" -eq 0 ] || [ "${code}" -eq 143 ] || { echo "exit ${code}"; return 1; }
}

check "agent serves key" agent_serves_key
check "stale socket" stale_socket
check "bad key fails" bad_key_fails
check "other uid refused" other_uid_refused
check "usage" usage
check "sigterm" sigterm

exit "${fail}"
