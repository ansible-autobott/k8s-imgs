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

binaries="usr/sbin/sshd usr/libexec/sshd-session usr/libexec/sshd-auth usr/bin/ssh-agent usr/bin/ssh-add usr/bin/agent-launcher sbin/nologin"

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

# sshd refuses a user whose login shell does not exist: the image ships a nologin, which only refuses.
nologin_refuses() {
	local out code=0
	out=$(docker run --rm --entrypoint /sbin/nologin "${image}" 2>&1) || code=$?
	[ "${code}" -eq 1 ] || { echo "exit ${code}, want 1"; return 1; }
	grep -q 'not available' <<<"${out}" || { echo "output: ${out}"; return 1; }
}

default_user_is_nonroot() {
	[ "$(docker image inspect --format '{{.Config.User}}' "${image}")" = "65532:65532" ]
}

check "binaries present" has_binaries
check "no shell" has_no_shell
check "no openssl" has_no_openssl
check "nologin refuses" nologin_refuses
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

#==========================================================================================
#  SFTP end to end: the sshd and agent containers as the vhosts role will run them
#==========================================================================================
# The tenant alice (uid 10001) with a password and an ed25519 key; an RSA key that must be refused. The client is an
# Alpine container with openssh-client and sshpass on the same docker network.
password='correct horse battery staple'
# empty: mounted read-only over /dev/shm and /dev/mqueue, which the runtime would otherwise give the tenant writable.
mkdir -p "${tmp}/client" "${tmp}/data" "${tmp}/etc-keyonly" "${tmp}/empty"
ssh-keygen -q -t ed25519 -N '' -C alice -f "${tmp}/client/id_ed25519"
ssh-keygen -q -t rsa -b 3072 -N '' -C alice-rsa -f "${tmp}/client/id_rsa"
cat "${tmp}/client/id_ed25519.pub" "${tmp}/client/id_rsa.pub" >"${tmp}/etc/authorized_keys"
cp "${tmp}/keys/host.pub" "${tmp}/etc/host.pub"
echo "upload me" >"${tmp}/client/upload.txt"

# SHA-512 crypt with 656000 rounds, as the role writes it (perl's crypt is the host libc's).
hash=$(perl -e 'print crypt($ARGV[0], q{$6$rounds=656000$sftptestsalt0000$})' "${password}")

# sshd_config: the role's (vhosts templates/secret.yaml.j2), with the host key from the agent. PerSourcePenalties is
# off in the test only: every client comes from the same address, and the failed logins the test makes on purpose
# would otherwise lock the next cases out.
write_sshd_config() { # write_sshd_config <file> <PasswordAuthentication yes|no>
	cat >"$1" <<EOF
Port 2222
HostKey /etc/ssh/hostkeys/ssh_host_ed25519_key.pub
HostKeyAgent /run/agent/agent.sock
PidFile none
UsePAM no
PermitRootLogin no
AllowUsers alice
PubkeyAuthentication yes
AuthorizedKeysFile /etc/ssh/authorized_keys/%u
PasswordAuthentication $2
PermitEmptyPasswords no
KbdInteractiveAuthentication no
StrictModes yes
Subsystem sftp internal-sftp
ForceCommand internal-sftp -d /data
DisableForwarding yes
PermitTTY no
PermitTunnel no
PermitUserRC no
PermitUserEnvironment no
LogLevel VERBOSE
PerSourcePenalties no
EOF
}
write_sshd_config "${tmp}/etc/sshd_config" yes
printf 'root:!::0:::::\nalice:%s::0:::::\n' "${hash}" >"${tmp}/etc/shadow"
write_sshd_config "${tmp}/etc-keyonly/sshd_config" no
printf 'root:!::0:::::\nalice:*::0:::::\n' >"${tmp}/etc-keyonly/shadow"
as_root sh -c "chown 0:0 /t/etc/* /t/etc-keyonly/* && chmod 0444 /t/etc/* /t/etc-keyonly/* \
	&& chown ${uid}:${uid} /t/data && chmod 0750 /t/data"

docker network create sftp-test-net >/dev/null
docker build -q -t sftp-test-client:local - >/dev/null <<EOF
FROM ${helper_image}
RUN apk add --no-cache openssh-client-default sshpass
EOF

# start_sshd <config-folder>: the sshd container, with the config, shadow of <config-folder> and the rest of etc/.
start_sshd() {
	docker rm -f sftp-test-sshd >/dev/null 2>&1 || true
	docker run -d --name sftp-test-sshd --network sftp-test-net "${hardening[@]}" \
		-v "${tmp}/data:/data" \
		-v "$1/sshd_config:/etc/ssh/sshd_config:ro" \
		-v "$1/shadow:/etc/shadow:ro" \
		-v "${tmp}/etc/passwd:/etc/passwd:ro" \
		-v "${tmp}/etc/group:/etc/group:ro" \
		-v "${tmp}/etc/authorized_keys:/etc/ssh/authorized_keys/alice:ro" \
		-v "${tmp}/etc/host.pub:/etc/ssh/hostkeys/ssh_host_ed25519_key.pub:ro" \
		-v "${tmp}/run:/run/agent:ro" \
		-v "${tmp}/empty:/dev/shm:ro" \
		-v "${tmp}/empty:/dev/mqueue:ro" \
		"${image}" >/dev/null
	wait_for 10 sftp_key "pwd"
}

# sftp_password <password> <batch>, sftp_key <batch> [key]: one SFTP session with the batch commands on stdin. A
# failing command fails the session (sftp -b). The client keeps known_hosts in its folder across sessions. sftp -b
# turns BatchMode on, which disables password prompts: the earlier -o BatchMode=no wins (ssh keeps the first value).
sftp_password() {
	docker run --rm -i --network sftp-test-net -v "${tmp}/client:/c" -e SSHPASS="$1" sftp-test-client:local \
		sshpass -e sftp -o BatchMode=no -b - -P 2222 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/c/known_hosts \
		-o PreferredAuthentications=password -o PubkeyAuthentication=no -o ConnectTimeout=5 \
		alice@sftp-test-sshd <<<"$2"
}
sftp_key() {
	docker run --rm -i --network sftp-test-net -v "${tmp}/client:/c" sftp-test-client:local \
		sftp -b - -P 2222 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/c/known_hosts \
		-o PreferredAuthentications=publickey -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
		-i "/c/${2:-id_ed25519}" alice@sftp-test-sshd <<<"$1"
}

password_login() {
	sftp_password "${password}" "pwd" >/dev/null || { echo "the right password failed"; return 1; }
	! sftp_password "not the password" "pwd" >/dev/null 2>&1 || { echo "a wrong password logged in"; return 1; }
}

ed25519_key_login() {
	sftp_key "pwd" >/dev/null
}

rsa_key_refused() {
	sftp_key "pwd" >/dev/null || { echo "the ed25519 key fails too"; return 1; }
	! sftp_key "pwd" id_rsa >/dev/null 2>&1
}

host_key_matches() {
	local stored expected
	stored=$(awk '{print $2, $3}' "${tmp}/client/known_hosts" | sort -u)
	expected=$(cut -d' ' -f1,2 "${tmp}/keys/host.pub")
	[ "${stored}" = "${expected}" ] || { echo "known_hosts: ${stored}"; return 1; }
}

no_private_key_visible() {
	local listing
	listing=$(sftp_key "ls -1 /etc/ssh/hostkeys") || return 1
	grep -q 'ssh_host_ed25519_key.pub' <<<"${listing}" || { echo "no public key listed: ${listing}"; return 1; }
	! grep -qE 'ssh_host_ed25519_key$' <<<"${listing}" || { echo "private key listed"; return 1; }
	! sftp_key "get /etc/ssh/hostkeys/ssh_host_ed25519_key /tmp/k" >/dev/null 2>&1 || { echo "got the key"; return 1; }
}

no_agent_process_visible() {
	local pids batch pid
	sftp_key "pwd" >/dev/null || { echo "no login at all"; return 1; }
	# Observed with OpenSSH 10.7p2 under docker: the session gets "Permission denied" for /proc and everything in
	# it. That passes. If /proc ever becomes readable, no cmdline in it may name ssh-agent.
	pids=$(sftp_key "ls -1 /proc" 2>/dev/null | grep -oE '(^|/)[0-9]+$' | tr -d /) || pids=$(seq 1 64)
	batch=""
	for pid in ${pids}; do
		batch+="-get /proc/${pid}/cmdline /c/cmdline-${pid}"$'\n'
	done
	sftp_key "${batch}" >/dev/null 2>&1 || true
	! cat "${tmp}"/client/cmdline-* 2>/dev/null | tr '\0' ' ' | grep -q ssh-agent || { echo "ssh-agent visible"; return 1; }
}

socket_protected() {
	! sftp_key "rm /run/agent/agent.sock" >/dev/null 2>&1 || { echo "removed the socket"; return 1; }
	! sftp_key "put /c/upload.txt /run/agent/x" >/dev/null 2>&1 || { echo "wrote into the socket folder"; return 1; }
	sftp_key "pwd" >/dev/null || { echo "no login after the attempts"; return 1; }
}

writes_outside_data() {
	local dir
	sftp_key "pwd" >/dev/null || { echo "no login at all"; return 1; }
	# /dev/shm and /dev/mqueue: the container runtime mounts both writable, even with a read-only root filesystem.
	for dir in /tmp /etc / /dev/shm /dev/mqueue; do
		! sftp_key "put /c/upload.txt ${dir}/upload.txt" >/dev/null 2>&1 || { echo "wrote into ${dir}"; return 1; }
	done
}

upload_owner() {
	sftp_key "put /c/upload.txt /data/upload.txt" >/dev/null || return 1
	local owner
	# the tenant's folder is 0750: only root (or the tenant) can look inside
	owner=$(as_root stat -c %u /t/data/upload.txt)
	[ "${owner}" = "${uid}" ] || { echo "owner ${owner}"; return 1; }
}

starts_in_data() {
	sftp_key "pwd" | grep -q 'Remote working directory: /data$'
}

agent_down() {
	docker stop -t 5 sftp-test-agent >/dev/null
	! sftp_key "pwd" >/dev/null 2>&1 || { echo "logged in without the agent"; return 1; }
	docker start sftp-test-agent >/dev/null
	wait_for 10 sftp_key "pwd" || { echo "no login after the agent came back"; return 1; }
}

key_only_tenant() {
	start_sshd "${tmp}/etc-keyonly" || { echo "sshd did not start"; return 1; }
	! sftp_password "${password}" "pwd" >/dev/null 2>&1 || { echo "the password logged in"; return 1; }
	! sftp_password "*" "pwd" >/dev/null 2>&1 || { echo "the password * logged in"; return 1; }
	sftp_key "pwd" >/dev/null || { echo "the key failed"; return 1; }
}

# The sigterm case stopped the agent: start it again, then sshd.
docker start sftp-test-agent >/dev/null
wait_for 10 agent_keys "${tmp}/run"
if start_sshd "${tmp}/etc"; then
	echo "sshd started"
else
	echo "❌ sshd did not start: $(docker logs sftp-test-sshd 2>&1 | tail -n 5 | tr '\n' ' ')"
	fail=1
fi

check "password login" password_login
check "ed25519 key login" ed25519_key_login
check "rsa key refused" rsa_key_refused
check "host key matches" host_key_matches
check "no private key visible" no_private_key_visible
check "no agent process visible" no_agent_process_visible
check "socket protected" socket_protected
check "writes outside data" writes_outside_data
check "upload owner" upload_owner
check "starts in data" starts_in_data
check "agent down" agent_down
check "key-only tenant" key_only_tenant

exit "${fail}"
