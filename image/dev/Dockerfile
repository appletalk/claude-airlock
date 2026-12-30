# claude-airlock dev base (layer 1) - the base plus a small core of developer tools (git,
# make, an editor and pager, ripgrep, shellcheck, bats), and the OPTIONAL GROUPS the host
# selects (image/dev/groups; see "Optional groups" below): language runtimes (Python, Node.js,
# Go, PowerShell, a C build toolchain), infra clients, the config validators that lint
# infrastructure-as-code offline, PostgreSQL and Python wheel sets.
#
# This is the default image for real work. Toolchains that need to DOWNLOAD a
# per-project dependency graph before they can do anything (Terraform providers,
# Ansible collections beyond ansible.windows and the ansible-collections group's set, tflint
# ruleset plugins) are
# deliberately NOT enabled here:
# see the "config validators" section below for exactly what is and is not in
# scope. Genuinely heavy, specialized stacks (Playwright browsers) still go in
# opt-in images layered on top of THIS one.
# install.sh builds each commit under its own tags and retags only when both builds succeed.
#
# Built FROM the base's `os` stage (everything but Claude Code), with the base's Claude
# Code install copied in as the very last layer. A Claude Code release then rebuilds one
# small layer here instead of every toolchain layer, and the dev image carries exactly
# the binary the base image shipped (and doctor tested), not a second, separate install.
ARG BASE_IMAGE=claude-airlock:base
ARG OS_IMAGE=claude-airlock:os
FROM ${BASE_IMAGE} AS claude

# Envoy, fetched and verified in a throwaway stage so gpg and the key never reach the image
# (only the binary is copied in, in the validators section below). Verified as airlock-envoy's
# install-envoy.sh does it: the release's checksum list must carry a good signature from the
# pinned Envoy maintainers key (envoy-release-key.asc, the same file as airlock-envoy's), and
# the binary must match its line in that list. A re-signed or re-tagged release fails the
# build. Bump: ENVOY_VERSION, and the key only if the maintainers rotate it.
FROM ${OS_IMAGE} AS envoy
USER root
# Built only for the envoy group (see "Optional groups" below); /out always exists, so the
# COPY --from=envoy further down has something to copy either way. The download and its
# checks happen in a scratch directory: /out holds only the verified binary (and .keep),
# since the final stage copies /out whole. (A change of the group selection reruns this
# stage too; it is rare, and the group layers below rerun on it anyway.)
ARG AIRLOCK_GROUPS=""
ARG ENVOY_VERSION=1.40.2
ARG ENVOY_KEY_FPR=0AFCE836BA4D1D35763C8523D8CDC3750181F31F
COPY envoy-release-key.asc /tmp/envoy-release-key.asc
# Downloads retry: a release host that drops a connection mid-transfer (HTTP/2 stream
# cancelled, a reset, a timeout) fails the whole build otherwise. Every curl below runs as
# root and reads /root/.curlrc; --retry-all-errors because a dropped stream is not one of
# the errors curl retries by default. Each download is still checked against its pinned
# hash or signature, so a retry can't let a different file through. Build-time only: the
# file is in a throwaway stage.
RUN printf 'retry = 4\nretry-delay = 5\nretry-all-errors\nretry-max-time = 300\n' > /root/.curlrc
RUN set -eux; \
    mkdir -p /out; touch /out/.keep; \
    case " ${AIRLOCK_GROUPS} " in *" envoy "*) ;; *) exit 0 ;; esac; \
    apt-get update; apt-get install -y --no-install-recommends gnupg; apt-get clean; \
    case "$(dpkg --print-architecture)" in \
      amd64) earch=x86_64 ;; \
      arm64) earch=aarch_64 ;; \
      *) echo "unsupported arch" >&2; exit 1 ;; \
    esac; \
    bin="envoy-${ENVOY_VERSION}-linux-${earch}"; \
    url="https://github.com/envoyproxy/envoy/releases/download/v${ENVOY_VERSION}"; \
    export GNUPGHOME="$(mktemp -d)"; \
    gpg --batch --quiet --import /tmp/envoy-release-key.asc; \
    gpg --batch --with-colons --fingerprint | awk -F: '$1 == "fpr" { print $10; exit }' | grep -qx "$ENVOY_KEY_FPR"; \
    cd "$(mktemp -d)"; \
    curl -fsSL -o checksums.txt.asc "$url/checksums.txt.asc"; \
    curl -fsSL -o "$bin" "$url/$bin"; \
    gpg --batch --status-fd 1 --verify checksums.txt.asc 2>/dev/null > status; \
    awk -v f="$ENVOY_KEY_FPR" '$2 == "VALIDSIG" && $NF == f { ok = 1 } \
      $2 ~ /^(REVKEYSIG|EXPKEYSIG|EXPSIG|BADSIG|ERRSIG|ERROR|FAILURE|NODATA)$/ { bad = 1 } \
      END { exit !(ok && !bad) }' status; \
    gpg --batch --quiet --decrypt checksums.txt.asc 2>/dev/null > list; \
    awk -v f="$bin" '{ n = $2; sub(/.*\//, "", n) } n == f && !done { print $1 "  " f; done = 1 }' list > sum; \
    test -s sum; \
    sha256sum -c sum; \
    install -m 0555 "$bin" /out/envoy; \
    /out/envoy --version | grep -F "/${ENVOY_VERSION}/"

FROM ${OS_IMAGE}

USER root
ENV DEBIAN_FRONTEND=noninteractive

# Downloads retry: a release host that drops a connection mid-transfer (HTTP/2 stream
# cancelled, a reset, a timeout) fails the whole build otherwise. Every curl below runs as
# root and reads /root/.curlrc; --retry-all-errors because a dropped stream is not one of
# the errors curl retries by default. Each download is still checked against its pinned
# hash or signature, so a retry can't let a different file through. Build-time only: the
# file is removed at the end of the stage.
RUN printf 'retry = 4\nretry-delay = 5\nretry-all-errors\nretry-max-time = 300\n' > /root/.curlrc

# Every Debian package of the CORE dev image, in ONE layer (one index fetch, one snapshot of
# the archive). Packages that belong to an optional group come in with the groups' apt
# layer below ("Optional groups").
#
# Developer tools: git, make, less, vim, neovim, zsh, ripgrep. The base keeps only what runs
# Claude Code and the airlock machinery, so these come in here. git must stay in this
# layer: the bats install below clones with it. Small helpers beside them: xxd, file, tree,
# sqlite3, moreutils (sponge, ts), zstd, shfmt. None is setuid: each runs with the user's
# own rights. neovim embeds its own Lua (luajit is the envoy group's).
#
# The base image's bare python3 (no pip, no venv) is what airlock's own helper scripts run
# (`python3 -I`); everything a Python project needs on top of it is the python group.
#
# unzip: terraform, tflint, alloy and the PSScriptAnalyzer .nupkg ship as zips. xz-utils:
# the shellcheck and Node tarballs are .tar.xz (it used to arrive with build-essential).
# drill (ldnsutils) sits beside dnsutils' dig for hosts whose tooling standardizes on ldns.
# acl (setfacl, getfacl): tools that render or check socket ACLs (airlock-envoy's parser suite)
# need it on PATH. It grants nothing chmod can't: only a file's owner may change its ACL.
# rsync: deploy scripts and their tests copy trees with it (local copies only: a box
# reaches no remote rsync or ssh host at minimal egress).
RUN apt-get update && apt-get install -y --no-install-recommends \
      git \
      make \
      less \
      vim \
      neovim \
      zsh \
      ripgrep \
      xxd \
      file \
      tree \
      sqlite3 \
      moreutils \
      zstd \
      xz-utils \
      shfmt \
      unzip \
      ldnsutils \
      acl \
      rsync \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
# Core, so it can say plainly when the postgres group is not in this image.
COPY airlock-pg-start /usr/local/bin/airlock-pg-start
RUN chmod 0555 /usr/local/bin/airlock-pg-start

# Shell lint + test: shellcheck and bats are what this repo's OWN gates run (`make lint`,
# `make test`, hooks/pre-commit). Without them in the image, developing claude-airlock
# from inside a box means the pre-commit hook takes its lenient "tool not found —
# skipping" branch and exits 0 having checked NOTHING.
#
# Pinned, NOT apt: lint findings depend on the shellcheck version (0.11 added checks
# 0.10 does not have), and Debian's, Ubuntu's and Arch's packages all differ, so an apt
# install let the box, CI and a host disagree about whether the tree is clean. The same
# versions are pinned in scripts/bootstrap-tools.sh, which is what CI and `make
# bootstrap` use; test/install.bats fails if the two drift. shellcheck is a release
# tarball checked by sha256; bats is a git checkout of the release tag verified against
# its commit id (bats publishes no release artifact, and GitHub's generated tag archives
# are not guaranteed byte-stable).
ARG SHELLCHECK_VERSION=0.12.0
ARG BATS_VERSION=1.14.0
ARG BATS_COMMIT=eb7f42f8d608ac693d7a4b67474f6714ea68cfc5
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) scarch=x86_64;  sha=28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754 ;; \
      arm64) scarch=aarch64; sha=ce1d8583a588c1065afc6808ee2d80746d463228323281e625300b3c5df35491 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.${scarch}.tar.xz" -o /tmp/sc.txz; \
    echo "${sha}  /tmp/sc.txz" | sha256sum -c -; \
    tar -xJf /tmp/sc.txz -C /tmp --no-same-owner "shellcheck-v${SHELLCHECK_VERSION}/shellcheck"; \
    install -m 0555 "/tmp/shellcheck-v${SHELLCHECK_VERSION}/shellcheck" /usr/local/bin/shellcheck; \
    rm -rf /tmp/sc.txz "/tmp/shellcheck-v${SHELLCHECK_VERSION}"; \
    git -c advice.detachedHead=false clone -q --depth 1 --branch "v${BATS_VERSION}" \
      https://github.com/bats-core/bats-core.git /tmp/bats; \
    test "$(git -C /tmp/bats rev-parse HEAD)" = "$BATS_COMMIT"; \
    /tmp/bats/install.sh /usr/local >/dev/null; \
    rm -rf /tmp/bats; \
    shellcheck --version; bats --version

# ============================================================================
# Optional groups
# ============================================================================
# Everything below belongs to an optional group. image/dev/groups lists them (name, probe,
# needs, contents), and only the names there can be selected: nothing else can be added to
# the image without a change to this repo. The host picks a set in its root-owned groups
# file (/etc/claude-airlock/groups, docs/configuration.md); bin/install.sh checks it against
# the catalog and passes it here as AIRLOCK_GROUPS. Nothing is on by default: a host
# without the file builds the core image above.
#
# Each block is gated by `airlock-group <name>` (a no-op layer when the group is off).
# Pins, checks and the setuid strip at the end apply exactly as before, whichever groups
# are built. Changing the selection rebuilds from here on, never the core above.
#
# The build checks the selection itself too (CI and hand builds do not go through
# install.sh): an unknown name, or a group without one it needs, fails here. The selected
# set is written to /etc/airlock/groups (one name per line, catalog order) and to the image
# label org.claude-airlock.groups; scripts/validator-checks.sh, the box CLAUDE.md and a
# person read those to learn what this image carries.
ARG AIRLOCK_GROUPS=""
LABEL org.claude-airlock.groups="${AIRLOCK_GROUPS}"
COPY groups /usr/share/claude-airlock/groups
RUN set -eu; \
    case "$AIRLOCK_GROUPS" in *[!a-z0-9\ -]*) echo "AIRLOCK_GROUPS: only lowercase names separated by spaces" >&2; exit 1 ;; esac; \
    cat=/usr/share/claude-airlock/groups; \
    names="$(awk '!/^#/ && NF { print $1 }' "$cat")"; \
    for g in $AIRLOCK_GROUPS; do \
      printf '%s\n' "$names" | grep -qxF -- "$g" || { echo "unknown group: $g (image/dev/groups lists them)" >&2; exit 1; }; \
      for n in $(awk -v g="$g" '!/^#/ && $1 == g { print $3 }' "$cat" | tr ',' ' '); do \
        [ "$n" = - ] && continue; \
        case " $AIRLOCK_GROUPS " in *" $n "*) ;; *) echo "group $g needs group $n" >&2; exit 1 ;; esac; \
      done; \
    done; \
    mkdir -p /etc/airlock; \
    for g in $names; do case " $AIRLOCK_GROUPS " in *" $g "*) echo "$g" ;; esac; done > /etc/airlock/groups; \
    chmod 0444 /etc/airlock/groups "$cat"; \
    printf '%s\n' '#!/bin/sh' 'case " $AIRLOCK_GROUPS " in *" $1 "*) exit 0 ;; esac' 'exit 1' \
      > /usr/local/sbin/airlock-group; \
    chmod 0555 /usr/local/sbin/airlock-group; \
    echo "groups:"; sed 's/^/  /' /etc/airlock/groups

# The groups' Debian packages, in one layer.
#
# python: pip, venv and the headers, plus the DISTRO modules ad-hoc scripts reach for
# constantly: python3-yaml + yamllint, cryptography, requests, openpyxl, jinja2. They need
# no PyPI egress and match the system python; an ad-hoc venv sees them with `python3 -m
# venv --system-site-packages`. pytest (python3-pytest) is the distro's too, so a project's
# test suite runs at minimal egress when it needs nothing beyond these; so are the type
# checker mypy (trixie's 1.15, the compiled build) and Hypothesis (python3-hypothesis,
# property-based tests under pytest). A project that pins a newer mypy keeps it in its own
# venv. Project-specific deps go in the project's own venv (from a wheel group below, or
# with `airlock egress pypi`).
# build-tools: a C/C++ toolchain (native extensions, cgo, node-gyp).
# images: ImageMagick and Pillow let an agent generate image fixtures and VERIFY what it
# produced (real format, real dimensions) rather than trusting a file it just wrote.
# librsvg2-bin adds rsvg-convert, a real SVG renderer (SVG -> PNG), so an agent can look
# at a diagram it drew. ImageMagick's security policy is left as Debian ships it.
# (`airlock paste` converts on the host, not in the box.)
# github: gh. postgres: PostgreSQL server + client for DB-backed tests, present but NOT
# running: it costs only disk until a project starts it with `airlock-pg-start`
# (localhost:5432). envoy: luajit runs Lua written for Envoy's Lua filter (LuaJIT, Lua 5.1)
# outside Envoy, for unit tests.
# powershell: libicu76, which the PowerShell tarball needs at startup (.NET globalization)
# and which used to arrive only with postgresql. The Debian name carries ICU's version, so a
# Debian major bump renames it.
# ssh: openssh-client for ssh-keygen (test keys, `-Y verify` of signed commits, offline) and
# `ssh -G` (config checks). The box holds no key and no agent socket, and the firewall or
# the proxy still decides what it can reach; ssh-keysign's setuid bit goes with the strip
# at the end like any other.
RUN set -eux; \
    pk=""; \
    if airlock-group python; then pk="$pk python3-pip python3-venv python3-dev python-is-python3 python3-yaml yamllint python3-cryptography python3-requests python3-openpyxl python3-jinja2 python3-pytest mypy python3-hypothesis"; fi; \
    if airlock-group build-tools; then pk="$pk build-essential pkg-config"; fi; \
    if airlock-group images; then pk="$pk imagemagick python3-pil librsvg2-bin"; fi; \
    if airlock-group github; then pk="$pk gh"; fi; \
    if airlock-group postgres; then pk="$pk postgresql postgresql-client"; fi; \
    if airlock-group envoy; then pk="$pk luajit"; fi; \
    if airlock-group ssh; then pk="$pk openssh-client"; fi; \
    if airlock-group powershell; then pk="$pk libicu76"; fi; \
    [ -n "$pk" ] || exit 0; \
    apt-get update; \
    apt-get install -y --no-install-recommends $pk; \
    apt-get clean; rm -rf /var/lib/apt/lists/*

# python group: uv (and uvx) from the upstream release tarball, pinned by version + sha256 per arch (the
# checksums are the release's own per-artifact .sha256 files; Debian trixie has no uv
# package). Python projects that use uv (`uv run`, `uv sync`, `uv venv`) work as
# they do on a host: a project whose only needs are the distro packages above runs at
# minimal egress, one with dependencies installs from a wheel group or opens
# PyPI with `egress =` like pip would.
#
# UV_PYTHON_DOWNLOADS=never: uv uses the image's Python and never downloads its own
# interpreter builds (from GitHub, which a box doesn't reach). A project pinned to
# another Python version fails with uv's "no interpreter found" message instead of a
# network error.
ARG UV_VERSION=0.14.0
RUN set -eux; \
    if ! airlock-group python; then exit 0; fi; \
    case "$(dpkg --print-architecture)" in \
      amd64) uarch=x86_64; sha=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9 ;; \
      arm64) uarch=aarch64; sha=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef ;; \
      *) echo "unsupported arch" >&2; exit 1 ;; \
    esac; \
    d="uv-${uarch}-unknown-linux-gnu"; \
    curl -fsSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${d}.tar.gz" -o /tmp/uv.tgz; \
    echo "${sha}  /tmp/uv.tgz" | sha256sum -c -; \
    mkdir -p /tmp/uv-x; \
    tar -xzf /tmp/uv.tgz -C /tmp/uv-x --no-same-owner; \
    install -m 0555 "/tmp/uv-x/${d}/uv" "/tmp/uv-x/${d}/uvx" /usr/local/bin/; \
    rm -rf /tmp/uv.tgz /tmp/uv-x; \
    test "$(uv --version | cut -d' ' -f2)" = "${UV_VERSION}"
ENV UV_PYTHON_DOWNLOADS=never

# node group: Node.js 24 from the official multi-distro binary tarball (nodejs.org), NOT apt
# or NodeSource. This keeps the layer distro-agnostic: the exact same step ports
# to Ubuntu / Arch base variants unchanged. Pinned by version + sha256 per arch like
# every other upstream binary below (the checksums are nodejs.org's SHASUMS256.txt for
# the release); it used to float to "newest v24.x at build time" on TLS alone, the one
# download in the image a re-tag or a bad mirror could change silently. Bump with the
# other pins.
ARG NODE_VERSION=24.24.0
RUN set -eux; \
    if ! airlock-group node; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) narch=x64;   sha=e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17 ;; \
      arm64) narch=arm64; sha=1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${narch}.tar.xz" -o /tmp/node.tar.xz; \
    echo "${sha}  /tmp/node.tar.xz" | sha256sum -c -; \
    tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --no-same-owner; \
    rm /tmp/node.tar.xz; \
    node --version; npm --version

# go group: Go from the official go.dev release tarball, pinned by version + sha256 per arch (the
# checksums are go.dev's own, from https://go.dev/dl/?mode=json&include=all). Enough to
# test, vet and fuzz a Go project in a box: a stdlib-only module works at minimal egress;
# one with dependencies opens proxy.golang.org and sum.golang.org with `egress =`, or
# vendors them. The whole tree stays under /usr/local/go (go finds its GOROOT through
# the symlink); only go and gofmt are put on PATH.
#
# GOTOOLCHAIN=local: never download a different toolchain because a go.mod asks for a
# newer one. That would fetch and run an unpinned toolchain, and in a box it would stall
# against the firewall anyway. A go.mod newer than this pin fails loudly; bump the pin.
# GOFLAGS=-modcacherw: the module cache (under $HOME/go) is writable, so `rm -rf` works.
ARG GO_VERSION=1.27.5
RUN set -eux; \
    if ! airlock-group go; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91 ;; \
      arm64) sha=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" -o /tmp/go.tgz; \
    echo "${sha}  /tmp/go.tgz" | sha256sum -c -; \
    tar -xzf /tmp/go.tgz -C /usr/local --no-same-owner; \
    rm /tmp/go.tgz; \
    ln -s /usr/local/go/bin/go /usr/local/bin/go; \
    ln -s /usr/local/go/bin/gofmt /usr/local/bin/gofmt; \
    GOTOOLCHAIN=local go version | grep -qF "go${GO_VERSION} linux/${arch}"
ENV GOTOOLCHAIN=local \
    GOFLAGS=-modcacherw

# ============================================================================
# Config validators - SYNTAX AND LINT ONLY, and offline by construction.
# ============================================================================
# Every tool below runs to completion with the firewall at its default minimal
# egress. That is the whole design rule: a validator that needs the network is a
# validator that silently degrades to a no-op inside a box, and a no-op that
# reports success is worse than an absent tool.
#
# IN SCOPE (verified by scripts/image-smoke.sh, which runs each of these against
# a known-bad fixture at minimal egress and fails if the tool passes it):
#   promtool check config|rules      Prometheus config + alerting/recording rules
#   promtool test rules              rule unit tests
#   terraform fmt -check             HCL syntax + formatting (exit 3 = drift, 2 = syntax error)
#   tflint                           the terraform ruleset bundled INSIDE the binary
#   ansible-lint                     playbook/role lint, offline (see ANSIBLE_LINT_NODEPS)
#   ansible-playbook --syntax-check  with ansible.windows: win_* module names (not arguments)
#   vector validate --no-environment config parse + topology, no component/health checks
#   alloy fmt -t / alloy validate    Alloy syntax + component/argument schema check
#   otelcol-contrib validate         Collector config load, component Validate(), pipeline graph; never Start
#   Invoke-ScriptAnalyzer            PowerShell script lint
#
# OUT OF SCOPE - these need the network and are expected to FAIL LOUDLY in a box:
#   terraform init / validate        pulls providers from registry.terraform.io
#   tflint --init                    pulls external rulesets (aws, azurerm, ...) from GitHub
#   ansible-galaxy collection install pulls from galaxy.ansible.com
#   vector validate (no flag)        opens sinks and runs health checks
#   alloy run                        starts the components and reports usage upstream
#   otelcol-contrib (no subcommand)  starts receivers/exporters; remote config providers (http:, s3:) too
# A project that needs those opens a narrow `egress =` in .airlock/config for a
# one-time fetch and caches the result via `artifact_dirs` (e.g. `.terraform`),
# which persists across sessions. It is not this image's job to guess a provider
# or collection set (the ansible group's ansible.windows and the ansible-collections group's
# set, below, are the exceptions).
#
# Downloads are pinned by version AND sha256 (per arch; Ansible collections by git commit): a rebuild either produces the same
# validator or fails. Each validator belongs to a group (image/dev/groups).

# observability group: promtool from the Prometheus release tarball. Only the promtool binary is
# extracted; the prometheus server itself is ~half the tarball and we never run it.
ARG PROMETHEUS_VERSION=3.17.0
RUN set -eux; \
    if ! airlock-group observability; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) parch=amd64; sha=9a73a05033c76ccec9dba2285eabdd897d347186908fa79417356f915fdb9427 ;; \
      arm64) parch=arm64; sha=149efa3659ecb9b656f49ed1c3f6527e5d069730a0f7f54e072afa8f2377ae04 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    d="prometheus-${PROMETHEUS_VERSION}.linux-${parch}"; \
    curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/${d}.tar.gz" -o /tmp/prom.tgz; \
    echo "${sha}  /tmp/prom.tgz" | sha256sum -c -; \
    tar -xzf /tmp/prom.tgz -C /usr/local/bin --strip-components=1 --no-same-owner "${d}/promtool"; \
    rm /tmp/prom.tgz; \
    chmod 0555 /usr/local/bin/promtool; \
    promtool --version

# terraform group: `fmt` only (see scope note above). tflint carries its terraform
# ruleset inside the binary, so it lints with no plugin download.
ARG TERRAFORM_VERSION=1.17.3
ARG TFLINT_VERSION=0.66.0
RUN set -eux; \
    if ! airlock-group terraform; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) tfsha=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510; \
             tlsha=22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e ;; \
      arm64) tfsha=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db; \
             tlsha=1105a0a5ddee7cdac7957a3475571a946b839192ea1bc0c722c6c4686001067e ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${arch}.zip" -o /tmp/tf.zip; \
    echo "${tfsha}  /tmp/tf.zip" | sha256sum -c -; \
    unzip -q /tmp/tf.zip -d /usr/local/bin terraform; \
    curl -fsSL "https://github.com/terraform-linters/tflint/releases/download/v${TFLINT_VERSION}/tflint_linux_${arch}.zip" -o /tmp/tflint.zip; \
    echo "${tlsha}  /tmp/tflint.zip" | sha256sum -c -; \
    unzip -q /tmp/tflint.zip -d /usr/local/bin tflint; \
    rm /tmp/tf.zip /tmp/tflint.zip; \
    chmod 0555 /usr/local/bin/terraform /usr/local/bin/tflint; \
    terraform version; tflint --version
# Terraform phones home for version checks on some commands; CHECKPOINT_DISABLE
# turns that off so `fmt` never waits on a blocked domain.
ENV CHECKPOINT_DISABLE=1

# observability group: vector, the musl static build, so the binary carries its own libc and stays
# decoupled from the Debian base.
ARG VECTOR_VERSION=0.64.0
RUN set -eux; \
    if ! airlock-group observability; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) varch=x86_64;  sha=1f686cb0a3765cf1603e6520805b8101760307a21d0fe5acc503777e8fda57a3 ;; \
      arm64) varch=aarch64; sha=3be6f8185d735d74013403620b11c8abc1af2fa7c7ebf0da4081dc2438922982 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/vectordotdev/vector/releases/download/v${VECTOR_VERSION}/vector-${VECTOR_VERSION}-${varch}-unknown-linux-musl.tar.gz" -o /tmp/vector.tgz; \
    echo "${sha}  /tmp/vector.tgz" | sha256sum -c -; \
    mkdir -p /tmp/vector-x; \
    tar -xzf /tmp/vector.tgz -C /tmp/vector-x --no-same-owner; \
    install -m 0555 "$(find /tmp/vector-x -type f -name vector -perm -u+x | head -1)" /usr/local/bin/vector; \
    rm -rf /tmp/vector.tgz /tmp/vector-x; \
    vector --version

# observability group: vmalert (`-dryRun -rule=...`: MetricsQL rules, which promtool cannot
# parse), vmalert-tool (`unittest`: rule unit tests, like promtool test rules) and amtool
# (`check-config`: Alertmanager configs). Pinned to the versions this stack is usually
# validated against. vmutils: the tarball and each extracted binary against the release's
# per-platform _checksums.txt; Alertmanager: the tarball against the release's
# sha256sums.txt (upstream hashes no binary inside it).
ARG VM_VERSION=1.158.0
ARG ALERTMANAGER_VERSION=0.35.1
RUN set -eux; \
    if ! airlock-group observability; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) vmsha=1da7a2f0011b1ef80dce5b5fd58e5b1d9f864088802785ba63b7d92f950b5334; \
             vasha=a24b9ba3a27d2db3f7f97613addfc10f95ae726d520e25e55e76490494032255; \
             vtsha=41186f679888e6d30f2353640694c0deeef420d41fd937874add0955d9b92fd9; \
             amsha=626bb9ae4486e14044705a6d6a0394f2ad8e3bf40df918f18f15b3d3775aa069 ;; \
      arm64) vmsha=f7f397cc13a1e7da64acf979ee78efd446d87ecc9a3988451317c3481c590b72; \
             vasha=021a36c1b9b7812bb64297f1dbefc74b3ab502de0f495a46bfe4d2795b6344e1; \
             vtsha=76ecb95c3e269234d4aa85b6eb762b899d91bbbb0ec1bc9c67d3ab9fa6f0a5cc; \
             amsha=780c75de6941bcb31f2663679d190c9b62a714f5de5fb1e449213b4240e1279c ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/v${VM_VERSION}/vmutils-linux-${arch}-v${VM_VERSION}.tar.gz" -o /tmp/vmutils.tgz; \
    echo "${vmsha}  /tmp/vmutils.tgz" | sha256sum -c -; \
    mkdir -p /tmp/vm-x; \
    tar -xzf /tmp/vmutils.tgz -C /tmp/vm-x --no-same-owner vmalert-prod vmalert-tool-prod; \
    echo "${vasha}  /tmp/vm-x/vmalert-prod" | sha256sum -c -; \
    echo "${vtsha}  /tmp/vm-x/vmalert-tool-prod" | sha256sum -c -; \
    install -m 0555 /tmp/vm-x/vmalert-prod /usr/local/bin/vmalert; \
    install -m 0555 /tmp/vm-x/vmalert-tool-prod /usr/local/bin/vmalert-tool; \
    d="alertmanager-${ALERTMANAGER_VERSION}.linux-${arch}"; \
    curl -fsSL "https://github.com/prometheus/alertmanager/releases/download/v${ALERTMANAGER_VERSION}/${d}.tar.gz" -o /tmp/am.tgz; \
    echo "${amsha}  /tmp/am.tgz" | sha256sum -c -; \
    tar -xzf /tmp/am.tgz -C /usr/local/bin --strip-components=1 --no-same-owner "${d}/amtool"; \
    chmod 0555 /usr/local/bin/amtool; \
    rm -rf /tmp/vmutils.tgz /tmp/vm-x /tmp/am.tgz; \
    vmalert -version; test -x /usr/local/bin/vmalert-tool; amtool --version

# alloy group: Grafana Alloy, `fmt` and `validate` only. Both are pure config-graph work -- they
# parse the river/Alloy syntax, resolve component references and check every
# argument against the component's schema without starting a single component, so
# they complete at minimal egress. `alloy run` is the out-of-scope half: it opens
# the UI port, starts the components, and reports usage to Grafana.
#
# Note the size: this is a ~450MB binary (every component plus the embedded UI are
# linked in, and Go binaries don't strip usefully). It is the single largest tool
# in the image -- roughly promtool + terraform + vector combined.
ARG ALLOY_VERSION=1.23.0
RUN set -eux; \
    if ! airlock-group alloy; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=4f29754be839b01d336fc5cc1432a78f8e8c1dc6b827cc92d9f5adfcea5a7863 ;; \
      arm64) sha=82e611a85d32abc4976975c536e86ed9b0130d37474c760bb403f3122f039aeb ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/grafana/alloy/releases/download/v${ALLOY_VERSION}/alloy-linux-${arch}.zip" -o /tmp/alloy.zip; \
    echo "${sha}  /tmp/alloy.zip" | sha256sum -c -; \
    unzip -q -o /tmp/alloy.zip -d /tmp "alloy-linux-${arch}"; \
    install -m 0555 "/tmp/alloy-linux-${arch}" /usr/local/bin/alloy; \
    rm -f /tmp/alloy.zip "/tmp/alloy-linux-${arch}"; \
    alloy --version

# otelcol group: OpenTelemetry Collector, contrib distribution: `validate` only. It loads the config
# (file:, env: and yaml: sources), runs every component's own Validate() and builds the
# pipeline graph without calling Start, so no port is bound and no exporter connects;
# it completes at minimal egress. Running the collector, or a config from a remote
# provider (http:, s3:), is the out-of-scope half. A CGO-free Go build (no libc
# dependency); like Alloy a large binary, since every contrib component is linked in.
# Upstream publishes one .sha256 per artifact (no combined checksums file).
ARG OTELCOL_CONTRIB_VERSION=0.167.0
RUN set -eux; \
    if ! airlock-group otelcol; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=d18d46290e760f6bdd3bed1a5d867e3431609532f429976d70082f37418872b8 ;; \
      arm64) sha=2d5c09d39b8bfb3d5d86c6d5646388ffbd59c08262129e1efa0e24a969ee14ad ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_CONTRIB_VERSION}/otelcol-contrib_${OTELCOL_CONTRIB_VERSION}_linux_${arch}.tar.gz" -o /tmp/otelcol.tgz; \
    echo "${sha}  /tmp/otelcol.tgz" | sha256sum -c -; \
    mkdir -p /tmp/otelcol-x; \
    tar -xzf /tmp/otelcol.tgz -C /tmp/otelcol-x --no-same-owner; \
    install -m 0555 "$(find /tmp/otelcol-x -type f -name otelcol-contrib -perm -u+x | head -1)" /usr/local/bin/otelcol-contrib; \
    rm -rf /tmp/otelcol.tgz /tmp/otelcol-x; \
    otelcol-contrib --version

# envoy group: `envoy --mode validate -c <config>` checks a config (schema, references, filters)
# without opening a listener or an upstream connection. The binary also runs a whole proxy
# in a box, against local upstreams only (minimal egress), to test a config end to end; give
# it --disable-hot-restart (no shared memory segment) and a writable --base-id-path if any.
# Fetched and verified in the envoy stage at the top of this file.
COPY --from=envoy /out/ /tmp/envoy-out/
RUN set -eux; \
    if airlock-group envoy; then install -m 0555 /tmp/envoy-out/envoy /usr/local/bin/envoy; envoy --version; fi; \
    rm -rf /tmp/envoy-out

# powershell group: PowerShell from the upstream tarball (Microsoft publishes no trixie apt repo,
# and the tarball keeps this layer distro-agnostic like the Node one above).
# PSScriptAnalyzer is installed from its PSGallery .nupkg (a zip) into the
# AllUsers module path: the box's $HOME is a fresh mount every session, so a
# CurrentUser install would vanish. Baking it here is also what makes the linter
# work with zero egress.
ARG POWERSHELL_VERSION=7.7.1
ARG PSSCRIPTANALYZER_VERSION=1.25.0
RUN set -eux; \
    if ! airlock-group powershell; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) parch=x64;   sha=a65a8c81e51dbc4d4f492c737b0a0c635444107748bfb470b04819932dde79eb ;; \
      arm64) parch=arm64; sha=e406d329edfec0a7c14b97acfce69c58365a4c709c8b682f1b4f71c0988d8ea1 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/PowerShell/PowerShell/releases/download/v${POWERSHELL_VERSION}/powershell-${POWERSHELL_VERSION}-linux-${parch}.tar.gz" -o /tmp/pwsh.tgz; \
    echo "${sha}  /tmp/pwsh.tgz" | sha256sum -c -; \
    mkdir -p /opt/microsoft/powershell/7; \
    tar -xzf /tmp/pwsh.tgz -C /opt/microsoft/powershell/7 --no-same-owner; \
    chmod 0555 /opt/microsoft/powershell/7/pwsh; \
    ln -s /opt/microsoft/powershell/7/pwsh /usr/local/bin/pwsh; \
    rm /tmp/pwsh.tgz; \
    mod=/usr/local/share/powershell/Modules/PSScriptAnalyzer; \
    mkdir -p "$mod"; \
    curl -fsSL "https://www.powershellgallery.com/api/v2/package/PSScriptAnalyzer/${PSSCRIPTANALYZER_VERSION}" -o /tmp/pssa.nupkg; \
    echo "14e634c828eb98efb9f40b2918ba90f139ed5eccdf663a2a747736d996995d60  /tmp/pssa.nupkg" | sha256sum -c -; \
    unzip -q /tmp/pssa.nupkg -d "$mod"; \
    rm -rf /tmp/pssa.nupkg "$mod/_rels" "$mod/package" "$mod/[Content_Types].xml"; \
    chmod -R a+rX /usr/local/share/powershell; \
    POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off pwsh -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()'
# pwsh phones home on startup (update check) and ships usage telemetry. In a box
# those domains are blocked, so leaving them on buys a DNS/connect stall on every
# single invocation and nothing else.
ENV POWERSHELL_TELEMETRY_OPTOUT=1 \
    POWERSHELL_UPDATECHECK=Off \
    DOTNET_CLI_TELEMETRY_OPTOUT=1

# ansible group: ansible-lint in its own venv: trixie's system python is externally-managed
# (PEP 668), and the isolation also keeps ansible-core's dependency tree from
# ever colliding with a project's own .venv. Only the entry points are exposed.
#
# ANSIBLE_LINT_NODEPS is the load-bearing line. By default ansible-lint installs
# requirements.yml collections and refreshes its JSON schemas over the network at
# runtime; against a DROP rule those HANG rather than fail. The env var forces
# offline mode (src/ansiblelint/config.py: nodeps -> offline -> no schema refresh),
# which is the difference between a linter and a stall.
#
# Every package in the venv is pinned by version AND sha256 in ansible-requirements.txt
# (pip-compile --generate-hashes from `ansible-lint==<version>`), installed with
# --require-hashes. Pinning only the top package left its ~30 dependencies to resolve
# fresh at every build, so a rebuild could pull a different tree - or a poisoned one -
# without anything in the repo changing. To bump: edit the version in the .in line at
# the top of that file's header, regenerate with pip-compile in a box, review the diff.
#
# Set BEFORE the install so the build-time `ansible-lint --version` runs the way every
# box will: offline, with no PyPI version check.
#
# ansible-lint is exposed through a wrapper rather than a symlink: it expects its own
# venv's bin dir on PATH (to find ansible-playbook and friends) and, when it is not,
# prepends it itself with a "PATH altered ... broken local setup" WARNING on every run.
# The wrapper puts the venv first for that one process only; putting /opt/ansible/bin on
# the box's global PATH would also expose the venv's python, pip and yamllint.
ENV ANSIBLE_LINT_NODEPS=1
COPY ansible-requirements.txt /tmp/ansible-requirements.txt
RUN set -eux; \
    if airlock-group ansible; then \
      python3 -m venv /opt/ansible; \
      /opt/ansible/bin/pip install --no-cache-dir --require-hashes -r /tmp/ansible-requirements.txt; \
      for b in ansible ansible-playbook ansible-galaxy ansible-doc; do \
        ln -s "/opt/ansible/bin/$b" "/usr/local/bin/$b"; \
      done; \
      printf '%s\n' '#!/bin/sh' 'PATH="/opt/ansible/bin:$PATH" exec /opt/ansible/bin/ansible-lint "$@"' \
        > /usr/local/bin/ansible-lint; \
      chmod 0555 /usr/local/bin/ansible-lint; \
      ansible-lint --version; \
    fi; \
    rm -f /tmp/ansible-requirements.txt

# Python wheel groups (python-<set>): libraries a box with no PyPI egress cannot otherwise
# install, kept as WHEELS rather than installed, so a project still builds its own .venv
# the usual way and only the source changes:
#   pip install --no-index --find-links /opt/python-wheels/<set> -r requirements.txt
#   uv pip install --offline --find-links /opt/python-wheels/<set> -r requirements.txt
# Nothing here is on sys.path: the system python and every venv stay as they were, so a
# wheel group cannot shadow a distro module or a project's own pins.
#
# Each set has its own lock, python-wheels/<set>.txt (uv pip compile --generate-hashes from
# <set>.in; the command is in the lock's header), so sets never have to resolve together.
# Every file is pinned by sha256 and downloaded with --require-hashes; --only-binary keeps
# out sdists, which would need build dependencies (unhashed, and not in the wheelhouse) at
# install time. The build then installs each set offline into a throwaway venv and runs pip
# check, so a set that cannot satisfy its own lock fails the build, not a box. Each set's
# lock ships as /opt/python-wheels/<set>/requirements.txt: installing that file gets exactly
# the set the image carries. To bump: edit <set>.in, regenerate with the command in the
# lock's header, run next to a copy of the .in in a box with PyPI egress (a scratch
# directory: groups do not apply to a box in proxy mode), review the diff. Releases at least
# 7 days old, as for the other pins: add `--exclude-newer <date a week back>` to the command
# (uv records it in the header). The first locks (2026-11-29) were made without it; vcf-sdk
# 9.1.2.0 was taken at 4 days old on purpose.
COPY python-wheels/ /tmp/python-wheels/
RUN set -eux; \
    for s in $(awk '!/^#/ && $1 ~ /^python-/ { sub(/^python-/, "", $1); print $1 }' /usr/share/claude-airlock/groups); do \
      if ! airlock-group "python-$s"; then continue; fi; \
      d="/opt/python-wheels/$s"; \
      mkdir -p "$d"; \
      cp "/tmp/python-wheels/$s.txt" "$d/requirements.txt"; \
      python3 -m pip download --no-cache-dir --require-hashes --only-binary=:all: \
        --dest "$d" -r "$d/requirements.txt"; \
      python3 -m venv /tmp/wheelcheck; \
      /tmp/wheelcheck/bin/pip install --no-cache-dir --no-index --require-hashes \
        --find-links "$d" -r "$d/requirements.txt"; \
      /tmp/wheelcheck/bin/pip check; \
      rm -rf /tmp/wheelcheck; \
    done; \
    rm -rf /tmp/python-wheels; \
    if [ -d /opt/python-wheels ]; then chmod -R a+rX,go-w /opt/python-wheels; fi

# ansible group: ansible.windows, the collection the ansible group always carries (the
# ansible-collections group adds its set; the scope note above keeps every other collection
# per project). Ansible ships no Windows modules in ansible-core, so without it
# `--syntax-check` rejects every win_* task and ansible-lint quietly skips them; with it a
# box can check Windows playbooks' module names offline. Only the collection: pywinrm and
# Kerberos are for connecting to a Windows host, which a box has no path to. No collection
# dependencies. Built from the pinned commit of its own repository by install-collection.sh,
# not downloaded from Galaxy: Galaxy lets a published version be replaced, and went offline
# over a security incident in December 2026. Bump as in ansible-collections.txt.
ARG ANSIBLE_WINDOWS_VERSION=3.9.2
ARG ANSIBLE_WINDOWS_COMMIT=cbefbbd7d1f9bf1b244a0c24f29d3d4efc880651
COPY install-collection.sh ansible-collections.txt /tmp/collections/
RUN set -eux; \
    if ! airlock-group ansible; then exit 0; fi; \
    /tmp/collections/install-collection.sh ansible.windows "$ANSIBLE_WINDOWS_VERSION" "$ANSIBLE_WINDOWS_COMMIT" \
      https://github.com/ansible-collections/ansible.windows.git; \
    chmod -R a+rX /usr/share/ansible

# ansible-collections group: the collections in ansible-collections.txt, built the same way
# into the same default path as ansible.windows (see the note there on collections_path).
RUN set -eux; \
    if airlock-group ansible-collections; then \
      grep -vE '^[[:space:]]*(#|$)' /tmp/collections/ansible-collections.txt > /tmp/collections/list; \
      while read -r name version commit repo; do \
        /tmp/collections/install-collection.sh "$name" "$version" "$commit" "$repo"; \
      done < /tmp/collections/list; \
      chmod -R a+rX /usr/share/ansible; \
    fi; \
    rm -rf /tmp/collections

# ============================================================================
# Infra clients - kubectl, helm, sops (kubernetes group); gt, fj (forgejo group).
# ============================================================================
# Unlike the validators above these are clients: they are only useful against an
# endpoint the project grants via `egress =` (an apiserver `IPv4:port`, a Forgejo
# host), and they ship with NO credentials. A kubeconfig, token or age key is a
# host-side grant, never baked in. The offline halves still work at minimal egress:
# `helm lint|template` on a local chart, `kubectl kustomize`, `sops filestatus`.
# Pinned by version + sha256 per arch, same as the validators. drill is core (the apt
# layer at the top).
ARG KUBECTL_VERSION=1.37.4
ARG HELM_VERSION=4.3.3
ARG SOPS_VERSION=3.13.3
RUN set -eux; \
    if ! airlock-group kubernetes; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) kcsha=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8; \
             hmsha=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656; \
             spsha=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b ;; \
      arm64) kcsha=266da77a984d697e61062c7e37ddfee81b95804913ea7e564a9188a04784d871; \
             hmsha=4df87b2eb63600185b960efb3eb16524e4cc50a0165555943639fae4ca462637; \
             spsha=53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${arch}/kubectl" -o /tmp/kubectl; \
    echo "${kcsha}  /tmp/kubectl" | sha256sum -c -; \
    install -m 0555 /tmp/kubectl /usr/local/bin/kubectl; \
    curl -fsSL "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${arch}.tar.gz" -o /tmp/helm.tgz; \
    echo "${hmsha}  /tmp/helm.tgz" | sha256sum -c -; \
    tar -xzf /tmp/helm.tgz -C /usr/local/bin --strip-components=1 --no-same-owner "linux-${arch}/helm"; \
    chmod 0555 /usr/local/bin/helm; \
    curl -fsSL "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.${arch}" -o /tmp/sops; \
    echo "${spsha}  /tmp/sops" | sha256sum -c -; \
    install -m 0555 /tmp/sops /usr/local/bin/sops; \
    rm -f /tmp/kubectl /tmp/helm.tgz /tmp/sops; \
    kubectl version --client; helm version --short; sops --version --disable-version-check
# sops checks GitHub for a newer release; blocked in a box, that is a stall per call.
ENV SOPS_DISABLE_VERSION_CHECK=1

# gt (Gitea CLI, gitea.com/gitea/cli): the release binary from dl.gitea.com. The pins come from
# the release's checksums.txt (GPG-signed upstream; that key is not verified here).
ARG GT_VERSION=2.3.0
# fj (forgejo-cli, codeberg.org/forgejo-contrib/forgejo-cli): Forgejo's own CLI, here for its
# --help (the box's Forgejo client is gt; fj gets no login). Upstream publishes no checksums, so
# these pins are the release tarballs' sha256 as first downloaded. Dynamically linked against
# glibc and OpenSSL 3 (both in the base); the version run below fails the build without them.
# --http1.1 for fj: over HTTP/2 codeberg.org sends the whole file, then resets the stream (curl
# exit 92) on every try, so retries don't help.
ARG FJ_VERSION=0.7.0
RUN set -eux; \
    if ! airlock-group forgejo; then exit 0; fi; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) gtsha=b0d151bd85c26b95b779acc18d898fd62558ddc30dcdc7053222c29a29f9c884; \
             fjarch=x86_64; fjsha=6803c12eed17bfadb40ba95da2a6ab58f9b4a7dc10eabfe3512fce7e2fe6216f ;; \
      arm64) gtsha=10479699e4d7e8401a57d8bb97f79664fef94c26ca97c470af21d3e6643842ff; \
             fjarch=aarch64; fjsha=198987908e194704b4a350119596547bc95cd9b6518024d6d02c26f061cfce83 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://dl.gitea.com/gitea-cli/${GT_VERSION}/gitea-cli-${GT_VERSION}-linux-${arch}" -o /tmp/gt; \
    echo "${gtsha}  /tmp/gt" | sha256sum -c -; \
    install -m 0555 /tmp/gt /usr/local/bin/gt; \
    curl -fsSL --http1.1 "https://codeberg.org/forgejo-contrib/forgejo-cli/releases/download/v${FJ_VERSION}/forgejo-cli-${fjarch}-linux.tar.gz" -o /tmp/fj.tgz; \
    echo "${fjsha}  /tmp/fj.tgz" | sha256sum -c -; \
    tar -xzf /tmp/fj.tgz -C /usr/local/bin --no-same-owner fj; \
    chmod 0555 /usr/local/bin/fj; \
    rm -f /tmp/gt /tmp/fj.tgz; \
    gt --version; fj version
# gt checks for a new release the same way.
ENV GITEA_CLI_NO_UPDATE_NOTIFIER=1

# The build-time gate helper and curl's build-time retry config go; /etc/airlock/groups stays
# as the record.
RUN rm -f /usr/local/sbin/airlock-group /root/.curlrc

# No setuid or setgid file in the box. None is needed at runtime: the entrypoint drops to dev with
# gosu (not setuid), and su, mount, passwd and the rest only matter to a box that could gain
# privileges, which no_new_privs already stops. Without the bit each one is an ordinary program
# run as dev. The packages behind them are Debian's required base (util-linux is Essential), so
# they stay installed and lose only the bit. Each image does this after its last package
# install (here: after every optional group's), so none can bring a bit back unnoticed; the image smoke test checks the running box.
RUN find / -xdev -type f -perm /6000 -exec chmod ug-s {} + \
    && ! find / -xdev -type f -perm /6000 | grep .

# Claude Code LAST: copied from the base image built alongside this one (see the top of
# this file). Only ~/.local: the rest of the base's $HOME is installer residue that the
# launcher's mounts (~/.claude, ~/.claude.json) cover at runtime anyway.
COPY --from=claude --chown=dev:dev /home/dev/.local /home/dev/.local
RUN gosu dev claude --version


# ENTRYPOINT / CMD / USER(root) / WORKDIR / PATH are all inherited from the base's `os`
# stage: the entrypoint still raises the firewall as root, then drops to the dev user.
