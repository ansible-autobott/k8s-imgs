# sftp

A non-root OpenSSH SFTP server on `distroless/static`, for the SFTP upload of the `vhosts` role in `autobott-k8s`:
one pod per tenant, the tenant locked into their folder, the private host key out of their reach.

- OpenSSH portable **10.7p2**, compiled statically against musl, **without OpenSSL** and **without PAM**.
- **ed25519 keys only**, for users and the host. RSA and ECDSA keys are refused.
- Passwords are checked against `/etc/shadow` (SHA-512 crypt, `$6$`).
- No shell, no package manager, and no config: the deployment mounts every file the server reads.
- About 7 MB on disk, about 3 MB compressed, for `linux/amd64` and `linux/arm64`.

Contents beyond the distroless base: `/usr/sbin/sshd`, `/usr/libexec/sshd-session`, `/usr/libexec/sshd-auth`,
`/usr/bin/ssh-agent`, `/usr/bin/ssh-add`, `/usr/bin/agent-launcher` (ours: starts the agent and loads the host key)
and `/sbin/nologin` (ours: the accounts' login shell, which sshd requires to exist; it only refuses).

## The pod: two containers of this image

Both containers run as **the tenant's uid**, with no capabilities, a read-only root filesystem, and no privilege
escalation. They must stay **separate containers without a shared process namespace** (`shareProcessNamespace`
off): that boundary keeps the private host key from the tenant. Every file below is mounted read-only, root-owned,
mode 0444 (a Secret's `subPath` mount), unless stated otherwise.

**`sshd`** (the image's default entrypoint: `/usr/sbin/sshd -D -e -f /etc/ssh/sshd_config`):

| Mount | What |
|---|---|
| `/data` | the tenant's folder, read-write, owned by the tenant's uid |
| `/etc/ssh/sshd_config` | the config, see below |
| `/etc/passwd`, `/etc/group`, `/etc/shadow` | the tenant's login; shell `/sbin/nologin`, home `/data` |
| `/etc/ssh/authorized_keys/<tenant>` | the tenant's ed25519 public keys |
| `/etc/ssh/hostkeys/ssh_host_ed25519_key.pub` | the **public** host key only |
| `/run/agent` | the shared socket folder (an `emptyDir`), **read-only** here |
| `/dev/shm`, `/dev/mqueue` | an empty `emptyDir`, **read-only**: the container runtime mounts both writable even with a read-only root filesystem, which would give the tenant a place to write outside `/data` |

**`agent`** (command: `/usr/bin/agent-launcher /run/agent/agent.sock /etc/ssh/hostkeys/ssh_host_ed25519_key`):

| Mount | What |
|---|---|
| `/etc/passwd`, `/etc/group` | the same as sshd's: `ssh-agent` exits without a passwd entry for its uid |
| `/etc/ssh/hostkeys/ssh_host_ed25519_key` | the **private** host key, mounted only here |
| `/run/agent` | the shared socket folder, read-write |

The launcher removes a stale socket left by a killed agent, starts `ssh-agent`, and loads the key. If the key cannot
be loaded, it stops the agent and exits 1, so the container restarts. `ssh-agent` serves only clients of its own
uid, which is why both containers run as the tenant's uid.

## sshd_config

The role's current config, with the host key coming from the agent:

    HostKey /etc/ssh/hostkeys/ssh_host_ed25519_key.pub
    HostKeyAgent /run/agent/agent.sock

`UsePAM no` makes sshd log `Unsupported option UsePAM` (the build has no PAM); the line can stay or go.

## What the tenant can see

Over SFTP the tenant sees the container's few read-only files: the binaries above, the config, `passwd`, `group`,
their own `shadow` line, their authorized keys, and the public host key. The private host key and the agent are in
the other container. `/proc` and everything in it answer "Permission denied" to an SFTP session.

## Test

    make test image=sftp

`test.sh` builds nothing itself. It runs both containers with docker exactly as above, plus an SFTP client, and
checks: the image contents; the agent (key served, stale socket, bad key, other uid, stop); password and ed25519
login, RSA refused, a key-only tenant; nothing private visible; the socket and everything outside `/data` read-only;
uploads owned by the tenant; and no login while the agent is down.
