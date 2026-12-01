# claude-airlock base image (layer 0)
#
# Debian trixie-slim (current Debian stable) is the minimal base. Ubuntu / Arch
# variants are a FROM + package-list swap away — the firewall, entrypoint, and
# launcher are all OS-agnostic, so they carry over unchanged.
#
# Two stages. `os` is everything except Claude Code; the final stage adds Claude Code on
# top. The dev image builds FROM `os` and copies this stage's Claude Code install in as
# its LAST layer, so a Claude Code release (near daily) rebuilds one small layer of the
# dev image instead of every toolchain layer above the base.
FROM debian:trixie-slim AS os

ARG TZ=UTC
ENV TZ="$TZ"
ENV DEBIAN_FRONTEND=noninteractive

# Package-refresh key. This layer has no other changing input, so without it a rebuild
# reuses the cached apt layer forever: the Debian packages in the box stayed at whatever
# stable-security shipped on the day of the FIRST build (measured: an apt layer from July
# in an image "built" in September, 17 security updates behind). bin/install.sh passes
# the current ISO week, so `make install-airlock` refreshes the base at most once a week and is a
# cache hit otherwise; `make refresh` appends a timestamp to force it now. The
# `apt-get upgrade` is what makes the refresh mean something: `update` alone only affects
# the packages installed below, not the ones the debian:trixie-slim tag already carries.
# Every layer above this one rebuilds when it changes (that is the point, and also why it
# is weekly rather than daily). Recorded as a label so `airlock doctor` can show it. The
# default marks a build that bypassed bin/install.sh (CI, a bare `podman build image/`):
# its packages are current as of that build, it just has no refresh schedule.
ARG APT_REFRESH=unkeyed
LABEL org.claude-airlock.apt-refresh="$APT_REFRESH"
# Only what running Claude Code and the airlock machinery needs: the firewall
# (iptables, ipset, iproute2, dnsutils, aggregate, curl, jq), the privilege drop (gosu),
# the box's init (dumb-init) and the proxy bridge (socat). Developer tools (git, gh, make, less, vim, neovim, zsh, ripgrep)
# live in the dev image; Claude Code ships its own ripgrep. python3 (the bare
# interpreter, no pip or venv) is here so helper scripts can run in a base-only box;
# they run it isolated (`python3 -I`).
#
# socat bridges a loopback port to a host proxy's Unix socket: Claude Code's HTTPS_PROXY
# must be an http:// URL, so a box with no network reaches the proxy through it. It is a
# general relay, but curl and bash already give a box as much.
#
# dumb-init is PID 1 once the entrypoint has dropped to the agent user (see entrypoint.sh):
# it reaps orphaned processes, which otherwise stay zombies until the box ends and count
# against its pid limit, and it passes signals on to the command.
RUN echo "apt refresh key: ${APT_REFRESH}" \
    && apt-get update && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      jq \
      python3 \
      iptables \
      ipset \
      iproute2 \
      dnsutils \
      aggregate \
      gosu \
      dumb-init \
      socat \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Optional internal/corporate CA chain. The install fills certs/ with the CA certs it
# checked (from the host's /etc/claude-airlock/ca/, see docs/images.md) and they are
# trusted by external tooling in the box (curl, git, the Python HTTP stack), so it can
# reach internal HTTPS services whose leaf certs chain to a private PKI. The directory
# is empty by default and the build is a no-op without it.
#
# update-ca-certificates folds them into the system store, which curl/git and
# Python's ssl module use by default; REQUESTS_CA_BUNDLE/SSL_CERT_FILE extend that
# to requests/httpx (which otherwise use their own certifi bundle). Deliberately
# NOT added to Node's trust: Claude Code talks to api.anthropic.com over Node TLS,
# and we keep that on its vetted built-in Mozilla roots rather than widening it with
# a private PKI it doesn't need.
#
# COPY of the directory (not a *.crt glob) so an empty certs/ still builds;
# update-ca-certificates ignores the non-.crt placeholder.
COPY certs/ /usr/local/share/ca-certificates/
RUN update-ca-certificates
ENV REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

# Unprivileged user the agent runs as. UID 1000 matches a typical host user, so
# bind-mounted files line up without chown gymnastics.
ARG USERNAME=dev
RUN groupadd -g 1000 ${USERNAME} \
    && useradd -m -u 1000 -g ${USERNAME} -s /bin/bash ${USERNAME} \
    && mkdir -p /home/${USERNAME}/.claude /workspace \
    && chown -R ${USERNAME}:${USERNAME} /home/${USERNAME} /workspace

# Egress policy + init script: root-owned, NOT writable by the agent.
RUN mkdir -p /etc/airlock
COPY firewall.conf /etc/airlock/firewall.conf
COPY init-firewall.sh /usr/local/bin/init-firewall.sh
COPY entrypoint.sh /usr/local/bin/airlock-entrypoint
# The auditor agent's only command (docs/agents.md, Audit): any box has it, only the auditor's
# managed settings allow it.
COPY audit-query /usr/local/bin/audit-query
# This entrypoint can run a box with no network through a host proxy socket (`airlock
# egress proxy`); the launcher refuses that posture on images without this label.
LABEL org.claude-airlock.egress-proxy="1"
# This entrypoint runs the command under its own init (dumb-init, as the agent user); the
# launcher then passes no engine --init. An image without the label gets the engine's init
# for an exec'd command, as before.
LABEL org.claude-airlock.init="dumb-init"
# Claude Code's managed (policy) settings: telemetry, error reporting, the auto-updater and
# claude.ai connectors off. Policy settings are applied after user, project and local
# settings, so no settings file the box can write (its ~/.claude, or the workspace's
# .claude/) can turn these back on. Root-owned and read-only, like the egress policy.
COPY managed-settings.json /etc/claude-code/managed-settings.json
RUN chmod 0444 /etc/airlock/firewall.conf /etc/claude-code/managed-settings.json \
    && chmod 0555 /usr/local/bin/init-firewall.sh /usr/local/bin/airlock-entrypoint /usr/local/bin/audit-query

# No setuid or setgid file in the box. None is needed at runtime: the entrypoint drops to dev with
# gosu (not setuid), and su, mount, passwd and the rest only matter to a box that could gain
# privileges, which no_new_privs already stops. Without the bit each one is an ordinary program
# run as dev. The packages behind them are Debian's required base (util-linux is Essential), so
# they stay installed and lose only the bit. Each image does this after its last package
# install, so none can bring a bit back unnoticed; the image smoke test checks the running box.
RUN find / -xdev -type f -perm /6000 -exec chmod ug-s {} + \
    && ! find / -xdev -type f -perm /6000 | grep .

# On PATH before the installer runs (it warns when its target dir is not), and inherited
# by the dev image, which copies the install into the same place.
ENV PATH="/home/${USERNAME}/.local/bin:${PATH}"

# Container starts as root so the entrypoint can raise the firewall, then drops
# to the agent user and exec's Claude under dumb-init.
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/airlock-entrypoint"]
CMD ["claude"]

FROM os

# Install Claude Code as the agent user (native, self-contained installer).
#
# CLAUDE_CODE_VERSION is both the installer target and this layer's ONLY cache
# key. Without it the layer's inputs never change, so every rebuild reuses the
# cached install and the box keeps shipping whatever Claude Code was current the
# first time the image was built. bin/install.sh resolves the concrete current
# version and passes it in, so the layer is reused only while that exact version
# is still current and rebuilds the moment upstream moves.
#
# The literal default ("latest", the channel the upstream installer picks when
# given no target) is for a bare `docker build image/`: right version on a cold
# build, but cacheable - go through bin/install.sh to guarantee freshness.
#
# The installer is VENDORED (image/claude-install.sh), not piped from claude.ai at build
# time. It already verifies the binary it downloads against the sha256 in the release
# manifest, so the binary was never the unverified part - the script was. Running the
# copy in the repo makes the build deterministic and turns an upstream change into a diff
# you review when you choose to take it: `make claude-installer-diff` shows it. Upstream
# sha256 of the vendored copy: 3a68d3406cf674e17bed1733a4dcf37805e2e47d87417700007d7e1aa766a944
ARG USERNAME=dev
ARG CLAUDE_CODE_VERSION=latest
COPY --chown=${USERNAME}:${USERNAME} claude-install.sh /tmp/claude-install.sh
USER ${USERNAME}
RUN bash /tmp/claude-install.sh "${CLAUDE_CODE_VERSION}" \
    && rm -f /tmp/claude-install.sh \
    && claude --version
USER root
