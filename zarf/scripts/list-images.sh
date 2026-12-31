#!/usr/bin/env bash
# Print the name of every image, one per line. An image is a top-level folder of the repository that holds a
# Dockerfile or a VERSION file; the folder name is the image name. Hidden folders and zarf/ are never images.
# Run from the repository root.
set -euo pipefail

for dir in */; do
	name=${dir%/}
	[ "${name}" = "zarf" ] && continue
	if [ -f "${name}/Dockerfile" ] || [ -f "${name}/VERSION" ]; then
		echo "${name}"
	fi
done
