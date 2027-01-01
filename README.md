# k8s-imgs

Container images for the services that [autobott](https://github.com/ansible-autobott) deploys on Kubernetes. Every
image runs as non-root on a read-only root filesystem, for `linux/amd64` and `linux/arm64`.

## Images

- [`sftp`](sftp/README.md): an OpenSSH SFTP server that locks each tenant into their own folder. Static and
  distroless, about 3 MB compressed.
- [`php-nginx`](php-nginx/README.md): nginx and PHP-FPM 8.4 in one container, for PHP sites such as WordPress.
- [`hello-world`](hello-world/README.md): prints one line, to test the build and release pipeline.

Each image's README explains how to run it in a pod: the mounts, the settings, and what its tests check.

## Quick start

Images are published to `ghcr.io/ansible-autobott/<name>:<version>`. The version of each image is in its `VERSION`
file, and every release has the git tag `<name>/v<version>`.

```sh
docker run --rm ghcr.io/ansible-autobott/hello-world:0.1.0
```

The packages are public, so a cluster pulls them without an image pull secret.

## Development

See [DEVELOPMENT.md](DEVELOPMENT.md).
