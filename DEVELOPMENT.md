# Developing k8s-imgs

## Overview

Every image has its own folder at the repository root. The folder name is the image name. `<name>/` holds the
`Dockerfile`, a `VERSION` file (`1.2.3`, no leading `v`), the files the image copies in, and optionally a `test.sh`.
Any top-level folder with a `Dockerfile` or a `VERSION` is an image. `zarf/scripts/` holds the build, test and release
scripts, and `.github/workflows/` runs them in CI.

## Prerequisites

- Docker with `buildx`. The linters (hadolint, shellcheck) run from pinned container images, so you do not install
  them.
- `make`, `bash` and `git`.

## Common tasks

```sh
make help                     # list every target
make list                     # every image with its VERSION
make build image=<name>       # build one image for the local platform into the local docker
make test image=<name>        # build one image, then run its test.sh
make test-all                 # build and test every image
make lint                     # hadolint on every Dockerfile, shellcheck on every script
make check-versions           # every changed image bumped its VERSION to an unreleased one
make verify                   # the full check the PR runs, except the image builds
```

Run `make verify` and `make test image=<name>` before you open a PR.

## Tests

An image may have a `test.sh`. It gets the reference of the local build as its only argument, runs the image with
docker, and exits non-zero when a case fails. `make test image=<name>` and the PR check run it.

## Add or change an image

1. Create or edit `<name>/`.
2. Set or bump `<name>/VERSION`.
3. Run `make verify` and `make test image=<name>`.
4. Open a PR. After it merges, the release job publishes the image.

## Release

- `main` only accepts merged PRs. The PR check (`.github/workflows/ci.yml`) lints, and builds and tests every changed
  image on native `linux/amd64` and `linux/arm64` runners. It fails when an image changed but its `VERSION` did not,
  or when the new `VERSION` was already released.
- Every merge to `main` runs the release job (`.github/workflows/release.yml`). For every image, it checks whether
  `ghcr.io/ansible-autobott/<name>:<VERSION>` exists. If not, it builds the image for both platforms, pushes it, and
  creates the git tag `<name>/v<VERSION>`. It skips images that exist, so a re-run only does what is missing.

The job never rebuilds a published version. To ship any change, including a new base image, bump `VERSION`.

## Repository setup (once)

1. Protect `main`: require a pull request, require the checks `ci / verify`, `ci / images (linux/amd64)` and
   `ci / images (linux/arm64)`, and block direct pushes.

Package visibility needs no setup. Every image carries the label `org.opencontainers.image.source` with this
repository's URL. That label links its ghcr package to the repository, so the package takes the repository's
visibility on the first push. This repository is public, so every image is public.
