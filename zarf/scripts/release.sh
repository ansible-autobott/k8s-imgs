#!/usr/bin/env bash
# The release job: make the registry match the repository. For every image folder, read its VERSION. If that tag is
# not in the registry, build it for every platform and push it. Then make sure the git tag <name>/v<version> points at
# a commit, so the PR check knows the version is taken. Images that already exist are skipped, so a re-run after a
# failure only does what is missing. One failed image does not stop the others; the job fails at the end.
#
# CI only: it needs REGISTRY, GITHUB_TOKEN (packages: write, contents: write), GITHUB_REPOSITORY and a docker login.
set -euo pipefail

: "${REGISTRY:?REGISTRY is not set}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
export GH_TOKEN=${GH_TOKEN:-${GITHUB_TOKEN:?GITHUB_TOKEN is not set}}

sha=$(git rev-parse HEAD)
here=$(dirname "$0")
fail=0

ensure_git_tag() {
	local tag=$1
	if gh api "repos/${GITHUB_REPOSITORY}/git/ref/tags/${tag}" >/dev/null 2>&1; then
		return 0
	fi
	# A lightweight tag through the API: no git identity and no persisted checkout credentials needed.
	gh api "repos/${GITHUB_REPOSITORY}/git/refs" -f "ref=refs/tags/${tag}" -f "sha=${sha}" >/dev/null
	echo "   tagged ${tag} at ${sha}"
}

# An assignment, not "for x in $(...)": a failure of the helper must fail the job, not release nothing.
images=$("${here}/list-images.sh")

for name in ${images}; do
	version=$(tr -d '[:space:]' <"${name}/VERSION")
	tag="${name}/v${version}"

	set +e
	"${here}/image-exists.sh" "${name}" "${version}"
	exists=$?
	set -e

	case "${exists}" in
	0)
		echo "⏭  ${REGISTRY}/${name}:${version} exists, skipping"
		ensure_git_tag "${tag}" || fail=1
		;;
	1)
		echo "🔨 ${REGISTRY}/${name}:${version} is missing, building"
		if "${here}/build.sh" "${name}" push; then
			ensure_git_tag "${tag}" || fail=1
		else
			echo "❌ ${name}: build or push failed"
			fail=1
		fi
		;;
	*)
		echo "❌ ${name}: could not check the registry"
		fail=1
		;;
	esac
done

exit "${fail}"
