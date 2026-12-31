#!/usr/bin/env bash
# Print the name of every image whose folder changed between BASE and HEAD, one per line.
# A folder that HEAD deleted is left out: there is nothing left to check or build.
set -euo pipefail

base=${1:?usage: changed-images.sh BASE}
here=$(dirname "$0")

# Each command substitution is its own assignment, so set -e stops the script when it fails; inside a for list or
# behind "|| true" a failure would pass silently and report no changed image.
files=$(git diff --name-only "${base}...HEAD")
changed=$(sed -n 's|^\([^/]*\)/.*|\1|p' <<<"${files}" | sort -u)
images=$("${here}/list-images.sh")

for name in ${images}; do
	if grep -qxF "${name}" <<<"${changed}"; then
		echo "${name}"
	fi
done
