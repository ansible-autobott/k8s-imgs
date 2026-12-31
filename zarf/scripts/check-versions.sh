#!/usr/bin/env bash
# The PR gate for image versions. Every image folder (see list-images.sh) must have a Dockerfile and a valid VERSION.
# Every image that changed between BASE and HEAD must bump its VERSION to one that was never released. Without this
# gate, a change
# without a bump would merge, and the release job would find the old tag in the registry and skip it silently.
#
# "Released" is read from the git tags <name>/v<version> that the release job creates, not from the registry: the
# registry answers "denied" for a package that does not exist yet, the same answer as for a missing permission.
# The tags must be fetched (CI: fetch-depth 0).
set -euo pipefail

base=${1:?usage: check-versions.sh BASE}
here=$(dirname "$0")
fail=0

# Assignments, not "for x in $(...)": a failure of the helper must stop the gate, never pass it with an empty list.
images=$("${here}/list-images.sh")
changed=$("${here}/changed-images.sh" "${base}")

for name in ${images}; do
	dir="${name}/"
	if ! [[ "${name}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
		echo "❌ ${name}: the folder name must be lowercase letters, digits and dashes (it is the image name)"
		fail=1
	fi
	if [ ! -f "${dir}Dockerfile" ]; then
		echo "❌ ${name}: no Dockerfile"
		fail=1
	fi
	if [ ! -f "${dir}VERSION" ]; then
		echo "❌ ${name}: no VERSION file"
		fail=1
		continue
	fi
	version=$(tr -d '[:space:]' <"${dir}VERSION")
	if ! [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
		echo "❌ ${name}: VERSION \"${version}\" must look like 1.2.3 (no leading v)"
		fail=1
	fi
done

for name in ${changed}; do
	dir="${name}"
	[ -f "${dir}/VERSION" ] || continue
	version=$(tr -d '[:space:]' <"${dir}/VERSION")
	if git diff --quiet "${base}...HEAD" -- "${dir}/VERSION"; then
		echo "❌ ${name}: the image changed, but its VERSION (${version}) did not: bump it"
		fail=1
	elif git rev-parse -q --verify "refs/tags/${name}/v${version}" >/dev/null; then
		echo "❌ ${name}: version ${version} is already released (tag ${name}/v${version}): pick a new one"
		fail=1
	else
		echo "✅ ${name}: ${version} will be released on merge"
	fi
done

exit "${fail}"
