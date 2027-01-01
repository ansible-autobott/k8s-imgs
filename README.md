# k8s-imgs

Container images used in autobott k8s, published to `ghcr.io/ansible-autobott/<name>`.

## How it works

- Every image has its own folder at the repository root: `<name>/` holds the `Dockerfile`, a `VERSION` file
  (`1.2.3`, no leading `v`), and whatever files the image copies in. The folder name is the image name. Any top-level
  folder with a `Dockerfile` or a `VERSION` is an image; `zarf/` holds the build and release scripts.
- An image may have a `test.sh`: it gets the reference of the local build as its only argument and exits non-zero
  when a case fails. `make test image=<name>` and the PR check build the image and run it.
- `main` only accepts merged PRs. The PR check (`ci.yml`) lints, builds every changed image, and fails when an image
  changed but its `VERSION` did not, or when the new `VERSION` was already released.
- Every merge to `main` runs the release job (`release.yml`). For every image, it checks whether
  `ghcr.io/ansible-autobott/<name>:<VERSION>` exists. If not, it builds it for `linux/amd64` and `linux/arm64`, pushes
  it, and creates the git tag `<name>/v<VERSION>`. Images that exist are skipped, so a re-run only does what is
  missing.

A published version is never rebuilt. To ship any change, including a new base image, bump `VERSION`.

## Add or change an image

1. Create or edit `<name>/`.
2. Set or bump `<name>/VERSION`.
3. Run `make verify` and `make build image=<name>`.
4. Open a PR. After it merges, the release job publishes the image.

Run `make help` for every target.

## Repository setup (once)

1. Protect `main`: require a pull request, require the checks `ci / verify`, `ci / images (linux/amd64)` and
   `ci / images (linux/arm64)`, and block direct pushes.

Package visibility needs no setup: every image carries the label `org.opencontainers.image.source` with this
repository's URL, so its ghcr package is linked to the repository and takes over the repository's visibility on the
first push. This repository is public, so every image is public, and the cluster needs no image pull secret.
