#!/usr/bin/env bash
# Run the test.sh of one image against its local build <REGISTRY>/<NAME>:<VERSION> (build it first: build.sh NAME load).
# An image without a test.sh passes.
set -euo pipefail

name=${1:?usage: test.sh NAME}
registry=${REGISTRY:?REGISTRY is not set, e.g. ghcr.io/ansible-autobott}

if [ ! -f "${name}/test.sh" ]; then
	echo "no test.sh for ${name}, skipping"
	exit 0
fi

version=$(tr -d '[:space:]' <"${name}/VERSION")
"${name}/test.sh" "${registry}/${name}:${version}"
