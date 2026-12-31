#!/usr/bin/env bash
# Build one image from the folder <NAME>/ and tag it <REGISTRY>/<NAME>:<VERSION>.
#   load: build for one platform into the local docker (make build, the PR check): the local platform, or
#         LOAD_PLATFORM (e.g. linux/arm64, which needs QEMU on an amd64 host)
#   push: build for every platform in PLATFORMS and push to the registry (the release job only)
set -euo pipefail

name=${1:?usage: build.sh NAME load|push}
mode=${2:?usage: build.sh NAME load|push}
registry=${REGISTRY:?REGISTRY is not set, e.g. ghcr.io/ansible-autobott}
platforms=${PLATFORMS:-linux/amd64,linux/arm64}
source_url=${SOURCE_URL:-https://github.com/ansible-autobott/k8s-imgs}

dir="${name}"
version=$(tr -d '[:space:]' <"${dir}/VERSION")
image="${registry}/${name}:${version}"

# The source label links the ghcr package to this repository, so it inherits the repository's access settings.
args=(
	--label "org.opencontainers.image.source=${source_url}"
	--label "org.opencontainers.image.title=${name}"
	--label "org.opencontainers.image.version=${version}"
	--label "org.opencontainers.image.revision=$(git rev-parse HEAD)"
	--label "org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	--tag "${image}"
)

case "${mode}" in
load)
	if [ -n "${LOAD_PLATFORM:-}" ]; then
		args+=(--platform "${LOAD_PLATFORM}")
	fi
	docker buildx build "${args[@]}" --load "${dir}"
	;;
push) docker buildx build "${args[@]}" --platform "${platforms}" --push "${dir}" ;;
*)
	echo "unknown mode \"${mode}\": use load or push"
	exit 1
	;;
esac

echo "built ${image} (${mode})"
