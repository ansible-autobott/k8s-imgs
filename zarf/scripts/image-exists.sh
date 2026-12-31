#!/usr/bin/env bash
# Ask the ghcr registry API whether <REGISTRY>/<NAME>:<VERSION> exists.
# Exit 0: it exists. Exit 1: it does not. Exit 2: the registry gave an answer we do not understand.
#
# ghcr answers "denied" to a token request for a package that does not exist yet, the same answer as for a missing
# permission. Both count as "does not exist": the release job then builds and pushes, and the push fails loudly if the
# permission is really missing. Set GITHUB_TOKEN (and GITHUB_ACTOR) to read private packages.
set -euo pipefail

name=${1:?usage: image-exists.sh NAME VERSION}
version=${2:?usage: image-exists.sh NAME VERSION}
registry=${REGISTRY:?REGISTRY is not set, e.g. ghcr.io/ansible-autobott}

host=${registry%%/*}
repo="${registry#*/}/${name}"

auth=()
if [ -n "${GITHUB_TOKEN:-}" ]; then
	auth=(-u "${GITHUB_ACTOR:-token}:${GITHUB_TOKEN}")
fi

token_json=$(curl -sS "${auth[@]}" "https://${host}/token?scope=repository:${repo}:pull")
token=$(jq -r '.token // empty' <<<"${token_json}")
if [ -z "${token}" ]; then
	if jq -e '.errors[]? | select(.code == "DENIED")' <<<"${token_json}" >/dev/null; then
		exit 1
	fi
	echo "unexpected token answer for ${repo}: ${token_json}" >&2
	exit 2
fi

code=$(curl -sS -o /dev/null -w '%{http_code}' -I \
	-H "Authorization: Bearer ${token}" \
	-H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" \
	"https://${host}/v2/${repo}/manifests/${version}")

case "${code}" in
200) exit 0 ;;
404 | 403 | 401) exit 1 ;;
*)
	echo "unexpected HTTP ${code} for ${repo}:${version}" >&2
	exit 2
	;;
esac
