# sftp: a non-root OpenSSH SFTP server on distroless. OpenSSH portable is compiled from source as static musl binaries,
# without OpenSSL (built-in crypto: ed25519, chacha20-poly1305, AES-CTR) and without PAM (passwords from /etc/shadow).
# The image ships no config: the deployment mounts sshd_config, the users and the keys. See README.md.

#==========================================================================================
#  Build: static OpenSSH on Alpine (nothing of this stage ships)
#==========================================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS build

# A failing command in a pipe fails the step (the checksum and static checks pipe).
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# The release tarball and its sha256 (www.openssh.com/txt/release-<version>, base64 there, hex here).
ARG OPENSSH_VERSION=10.7p2
ARG OPENSSH_SHA256=16f91007ae0b9730bafaa2d5f2ecf085e03e815d2c4283c325b4bfbb20d12460

# Build tools of the build stage only: unpinned, since nothing of them ships in the image.
# hadolint ignore=DL3018
RUN apk add --no-cache build-base linux-headers curl file

WORKDIR /src
RUN curl -fsSL -o openssh.tar.gz \
        "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-${OPENSSH_VERSION}.tar.gz" \
    && echo "${OPENSSH_SHA256}  openssh.tar.gz" | sha256sum -c - \
    && tar -xzf openssh.tar.gz --strip-components=1 \
    && rm openssh.tar.gz

RUN ./configure \
        --prefix=/usr \
        --sysconfdir=/etc/ssh \
        --libexecdir=/usr/libexec \
        --without-openssl \
        --without-pam \
        --without-zlib \
        --with-ldflags=-static \
    && make -j"$(nproc)" sshd sshd-session sshd-auth ssh-agent ssh-add \
    && strip sshd sshd-session sshd-auth ssh-agent ssh-add

# Our two helpers: the agent container's entrypoint (no shell in the image to start the agent and load the key), and
# the accounts' login shell, which sshd requires to exist and which only refuses.
COPY agent-launcher.c nologin.c /src/extra/
RUN gcc -static -Os -Wall -Wextra -Werror -o agent-launcher extra/agent-launcher.c \
    && gcc -static -Os -Wall -Wextra -Werror -o nologin extra/nologin.c \
    && strip agent-launcher nologin

# Fail the build when a binary is not static: distroless/static has no libc to load.
RUN for b in sshd sshd-session sshd-auth ssh-agent ssh-add agent-launcher nologin; do \
        file "$b" | grep -Eq 'statically linked|static-pie linked' || { file "$b"; exit 1; }; \
    done

#==========================================================================================
#  Final: the binaries on distroless/static, nothing else
#==========================================================================================
FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

COPY --from=build /src/sshd /usr/sbin/sshd
COPY --from=build /src/sshd-session /src/sshd-auth /usr/libexec/
COPY --from=build /src/ssh-agent /src/ssh-add /src/agent-launcher /usr/bin/
COPY --from=build /src/nologin /sbin/nologin

USER 65532:65532
EXPOSE 2222
ENTRYPOINT ["/usr/sbin/sshd", "-D", "-e", "-f", "/etc/ssh/sshd_config"]
