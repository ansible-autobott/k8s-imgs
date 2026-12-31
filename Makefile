#==========================================================================================
#  k8s-imgs: one folder per image at the repository root, <name>/ (Dockerfile + VERSION)
#==========================================================================================
# Releases run in CI only: every merge to main runs .github/workflows/release.yml, which builds and pushes every
# image whose VERSION is not in the registry yet. See README.md.
REGISTRY ?= ghcr.io/ansible-autobott
export REGISTRY

#==========================================================================================
#  Tool versions: the linters run from these pinned container images, so only docker is needed locally
#==========================================================================================
HADOLINT_IMAGE := hadolint/hadolint:v2.12.0
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.10.0

default: help

#==========================================================================================
##@ Images
#==========================================================================================
.PHONY: list build build-all

list: ## list every image with its VERSION
	@for name in $$(zarf/scripts/list-images.sh); do printf '%-30s %s\n' "$$name" "$$(cat $$name/VERSION)"; done

build: ## build one image for the local platform into the local docker (image=<name>)
	@[ "$(image)" ] || ( echo ">> image is not set, usage: make build image=hello-world"; exit 1 )
	@zarf/scripts/list-images.sh | grep -qxF "$(image)" || ( echo ">> $(image) is not an image folder"; exit 1 )
	@zarf/scripts/build.sh "$(image)" load

build-all: ## build every image for the local platform into the local docker
	@images=$$(zarf/scripts/list-images.sh) && for name in $$images; do zarf/scripts/build.sh "$$name" load || exit 1; done

#==========================================================================================
##@ Checks
#==========================================================================================
# The branch a PR merges into; check-versions compares HEAD against it.
BASE ?= origin/main

.PHONY: lint check-versions verify test test-all

lint: ## lint every Dockerfile with hadolint and every script (zarf/scripts, <image>/test.sh) with shellcheck
	@for f in $$(zarf/scripts/list-images.sh | sed "s|$$|/Dockerfile|"); do echo "hadolint $$f"; docker run --rm -i $(HADOLINT_IMAGE) < "$$f" || exit 1; done
	@docker run --rm -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) zarf/scripts/*.sh $$(ls */test.sh 2>/dev/null)

# An image may have a test.sh, run with the image reference of the local build: it exits non-zero when a case fails.
test: build ## build one image, then run its test.sh, if it has one (image=<name>)
	@zarf/scripts/test.sh "$(image)"

test-all: ## build and test every image
	@images=$$(zarf/scripts/list-images.sh) && for name in $$images; do zarf/scripts/build.sh "$$name" load && zarf/scripts/test.sh "$$name" || exit 1; done

check-versions: ## check every changed image bumped its VERSION to an unreleased one (BASE=origin/main)
	@git fetch --quiet --tags origin 2>/dev/null || echo ">> could not fetch tags, checking against local tags"
	@zarf/scripts/check-versions.sh "$(BASE)"

verify: lint check-versions ## run every check the PR runs, except the image builds

#==========================================================================================
#  Release
#==========================================================================================
# No release target: a merge to main runs .github/workflows/release.yml (zarf/scripts/release.sh), which pushes every
# image whose VERSION is missing from the registry and tags <name>/v<VERSION> in git.

#==========================================================================================
#  Help
#==========================================================================================
.PHONY: help
help: # Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)
