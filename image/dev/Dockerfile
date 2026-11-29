# claude-airlock dev base (layer 1) - the base plus the developer tools (git, gh, make,
# an editor and pager, ripgrep), the language runtimes most projects need to actually run
# (Python, Node.js, Go, PowerShell, a C build toolchain), and the config validators that lint
# infrastructure-as-code offline.
#
# This is the default image for real work. Toolchains that need to DOWNLOAD a
# per-project dependency graph before they can do anything (Terraform providers,
# Ansible collections other than ansible.windows, tflint ruleset plugins) are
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
ARG ENVOY_VERSION=1.40.2
ARG ENVOY_KEY_FPR=0AFCE836BA4D1D35763C8523D8CDC3750181F31F
COPY envoy-release-key.asc /tmp/envoy-release-key.asc
RUN set -eux; \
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
    mkdir /out; cd /out; \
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

# Every Debian package the dev image adds, in ONE layer (one index fetch, one snapshot of
# the archive). What each group is for:
#
# Developer tools: git, gh, make, less, vim, neovim, zsh, ripgrep. The base keeps only what runs
# Claude Code and the airlock machinery, so these come in here. git must stay in this
# layer: the bats install below clones with it. Small helpers beside them: xxd, file, tree,
# sqlite3, moreutils (sponge, ts), zstd, shfmt. None is setuid: each runs with the user's
# own rights. Lua is luajit's (below); neovim embeds its own.
#
# Python + a C/C++ build toolchain (many pip packages compile native extensions).
# python3-yaml + yamllint are the DISTRO packages (not pip), so they need no PyPI
# egress and match the system python — they cover the near-universal "parse/lint
# YAML" need (pre-commit hooks, config/registry scripts) that would otherwise force
# a project to open PyPI just to `import yaml`. cryptography, requests, openpyxl and
# jinja2 are here for the same reason: ad-hoc scripts reach for them constantly, and a box
# with minimal egress cannot pip install them (an ad-hoc venv sees them with
# `python3 -m venv --system-site-packages`). pytest (python3-pytest) is the distro's
# too, so a project's test suite runs at minimal egress when it needs nothing beyond
# these; so are the type checker mypy (trixie's 1.15, the compiled build) and Hypothesis
# (python3-hypothesis, property-based tests under pytest). A project that pins a newer
# mypy keeps it in its own venv. This is for ubiquitous system-level tooling only;
# project-specific deps still go in the project's own venv (which, being isolated, won't see these unless
# it needs `airlock egress pypi`).
#
# ImageMagick and Pillow back `airlock paste`: WSLg offers BMP, the Claude API takes
# PNG/JPEG/GIF/WebP, so without a converter a paste on that platform fails. They also
# let an agent generate image fixtures and VERIFY what it produced (real format, real
# dimensions) rather than trusting a file it just wrote.
#
# PostgreSQL (server + client) for projects with DB-backed tests. Present but NOT
# running — it costs only disk until a project starts it on demand with
# `airlock-pg-start` (localhost:5432). Postgres is the only DB in the stack, so it
# lives in the dev base rather than a separate opt-in image.
#
# unzip: terraform, tflint, alloy and the PSScriptAnalyzer .nupkg ship as zips.
# drill (ldnsutils) sits beside dnsutils' dig for hosts whose tooling standardizes on ldns.
# luajit runs Lua written for Envoy's Lua filter (LuaJIT, Lua 5.1) outside Envoy: unit tests.
# acl (setfacl, getfacl): tools that render or check socket ACLs (airlock-envoy's parser suite)
# need it on PATH. It grants nothing chmod can't: only a file's owner may change its ACL.
# rsync: deploy scripts and their tests copy trees with it (local copies only: a box
# reaches no remote rsync or ssh host at minimal egress).
RUN apt-get update && apt-get install -y --no-install-recommends \
      git \
      gh \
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
      shfmt \
      python3 \
      python3-pip \
      python3-venv \
      python3-dev \
      python-is-python3 \
      python3-yaml \
      yamllint \
      python3-cryptography \
      python3-requests \
      python3-openpyxl \
      python3-jinja2 \
      python3-pytest \
      mypy \
      python3-hypothesis \
      build-essential \
      pkg-config \
      imagemagick \
      python3-pil \
      postgresql \
      postgresql-client \
      unzip \
      ldnsutils \
      luajit \
      acl \
      rsync \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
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
ARG SHELLCHECK_VERSION=0.11.0
ARG BATS_VERSION=1.14.0
ARG BATS_COMMIT=eb7f42f8d608ac693d7a4b67474f6714ea68cfc5
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) scarch=x86_64;  sha=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 ;; \
      arm64) scarch=aarch64; sha=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588 ;; \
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

# Node.js 24 from the official multi-distro binary tarball (nodejs.org), NOT apt
# or NodeSource. This keeps the layer distro-agnostic: the exact same step ports
# to Ubuntu / Arch base variants unchanged. Pinned by version + sha256 per arch like
# every other upstream binary below (the checksums are nodejs.org's SHASUMS256.txt for
# the release); it used to float to "newest v24.x at build time" on TLS alone, the one
# download in the image a re-tag or a bad mirror could change silently. Bump with the
# other pins.
ARG NODE_VERSION=24.22.3
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) narch=x64;   sha=4f2b175a6d53a5c617a80dba2676238a0688cef28c6da4eba35c7d844e66fcfb ;; \
      arm64) narch=arm64; sha=6e51a2ada00f0011cc266f65d98922b403d7ad88f809ca2aa615a5fe1ce6e86c ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${narch}.tar.xz" -o /tmp/node.tar.xz; \
    echo "${sha}  /tmp/node.tar.xz" | sha256sum -c -; \
    tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --no-same-owner; \
    rm /tmp/node.tar.xz; \
    node --version; npm --version

# Go from the official go.dev release tarball, pinned by version + sha256 per arch (the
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
ARG GO_VERSION=1.27.4
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840 ;; \
      arm64) sha=3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92 ;; \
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

# uv (and uvx) from the upstream release tarball, pinned by version + sha256 per arch (the
# checksums are the release's own per-artifact .sha256 files; Debian trixie has no uv
# package). Python projects that use uv (`uv run`, `uv sync`, `uv venv`) work as
# they do on a host: a project whose only needs are the distro packages above runs at
# minimal egress, one with dependencies opens PyPI with `egress =` like pip would.
#
# UV_PYTHON_DOWNLOADS=never: uv uses the image's Python and never downloads its own
# interpreter builds (from GitHub, which a box doesn't reach). A project pinned to
# another Python version fails with uv's "no interpreter found" message instead of a
# network error.
ARG UV_VERSION=0.13.10
RUN set -eux; \
    case "$(dpkg --print-architecture)" in \
      amd64) uarch=x86_64; sha=bf65ac1a0af10f92c522d91ac096c7c0a39657647b155577e7836c2cbbb4526c ;; \
      arm64) uarch=aarch64; sha=14590f644805a6234ffe071154340669e38137f38e60aa9629690119704107d2 ;; \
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
# or collection set (ansible.windows, below, is the one exception).
#
# Downloads are pinned by version AND sha256 (per arch). Unlike the Node layer
# above, which trusts TLS alone, these pins also detect an upstream re-tag: a
# rebuild either produces the same validator or fails.

# promtool from the Prometheus release tarball. Only the promtool binary is
# extracted; the prometheus server itself is ~half the tarball and we never run it.
ARG PROMETHEUS_VERSION=3.16.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) parch=amd64; sha=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 ;; \
      arm64) parch=arm64; sha=fd8571b8162f4020232d886f17340bcf92e1722985ae3b4c1d096157826c0fbe ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    d="prometheus-${PROMETHEUS_VERSION}.linux-${parch}"; \
    curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/${d}.tar.gz" -o /tmp/prom.tgz; \
    echo "${sha}  /tmp/prom.tgz" | sha256sum -c -; \
    tar -xzf /tmp/prom.tgz -C /usr/local/bin --strip-components=1 --no-same-owner "${d}/promtool"; \
    rm /tmp/prom.tgz; \
    chmod 0555 /usr/local/bin/promtool; \
    promtool --version

# terraform: `fmt` only (see scope note above). tflint carries its terraform
# ruleset inside the binary, so it lints with no plugin download.
ARG TERRAFORM_VERSION=1.17.2
ARG TFLINT_VERSION=0.66.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) tfsha=e6f16b2f0b137ee5729caa8c4e79a3bae4ee261acd198a1fcfa8584a6296605b; \
             tlsha=22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e ;; \
      arm64) tfsha=858e08c181a76b6b223e8c767a8e983922eebe2d062db949a2de66ce040c368c; \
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

# vector: the musl static build, so the binary carries its own libc and stays
# decoupled from the Debian base.
ARG VECTOR_VERSION=0.62.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) varch=x86_64;  sha=41fd728f007bbac1f5d12e9fcea569879d1fb8819f3b55f62c54173b3bc0a6f9 ;; \
      arm64) varch=aarch64; sha=88e7ad408362b8be4b38883422cedebe11cb3de92589320cfd5aeee6d8f381b9 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/vectordotdev/vector/releases/download/v${VECTOR_VERSION}/vector-${VECTOR_VERSION}-${varch}-unknown-linux-musl.tar.gz" -o /tmp/vector.tgz; \
    echo "${sha}  /tmp/vector.tgz" | sha256sum -c -; \
    mkdir -p /tmp/vector-x; \
    tar -xzf /tmp/vector.tgz -C /tmp/vector-x --no-same-owner; \
    install -m 0555 "$(find /tmp/vector-x -type f -name vector -perm -u+x | head -1)" /usr/local/bin/vector; \
    rm -rf /tmp/vector.tgz /tmp/vector-x; \
    vector --version

# Grafana Alloy: `fmt` and `validate` only. Both are pure config-graph work -- they
# parse the river/Alloy syntax, resolve component references and check every
# argument against the component's schema without starting a single component, so
# they complete at minimal egress. `alloy run` is the out-of-scope half: it opens
# the UI port, starts the components, and reports usage to Grafana.
#
# Note the size: this is a ~450MB binary (every component plus the embedded UI are
# linked in, and Go binaries don't strip usefully). It is the single largest tool
# in the image -- roughly promtool + terraform + vector combined.
ARG ALLOY_VERSION=1.22.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=62d177feb18c9b6ffd636c8273aa82a6afc75a507d096ff951749df23c3176f9 ;; \
      arm64) sha=cc2c4d7bc25d3ef7df8c95395759879ba4eb0d016db068c07dcb7aa88f436ad3 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/grafana/alloy/releases/download/v${ALLOY_VERSION}/alloy-linux-${arch}.zip" -o /tmp/alloy.zip; \
    echo "${sha}  /tmp/alloy.zip" | sha256sum -c -; \
    unzip -q -o /tmp/alloy.zip -d /tmp "alloy-linux-${arch}"; \
    install -m 0555 "/tmp/alloy-linux-${arch}" /usr/local/bin/alloy; \
    rm -f /tmp/alloy.zip "/tmp/alloy-linux-${arch}"; \
    alloy --version

# OpenTelemetry Collector, contrib distribution: `validate` only. It loads the config
# (file:, env: and yaml: sources), runs every component's own Validate() and builds the
# pipeline graph without calling Start, so no port is bound and no exporter connects;
# it completes at minimal egress. Running the collector, or a config from a remote
# provider (http:, s3:), is the out-of-scope half. A CGO-free Go build (no libc
# dependency); like Alloy a large binary, since every contrib component is linked in.
# Upstream publishes one .sha256 per artifact (no combined checksums file).
ARG OTELCOL_CONTRIB_VERSION=0.165.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha=bd6e73d94bf3359ad6fac25529a8ee308adb9b0b8a0e8af034ed3891fbe5aa33 ;; \
      arm64) sha=376420729c862230807bc89811d07d10031eaeca3f6481fe371a2bdcefd2c8fa ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_CONTRIB_VERSION}/otelcol-contrib_${OTELCOL_CONTRIB_VERSION}_linux_${arch}.tar.gz" -o /tmp/otelcol.tgz; \
    echo "${sha}  /tmp/otelcol.tgz" | sha256sum -c -; \
    mkdir -p /tmp/otelcol-x; \
    tar -xzf /tmp/otelcol.tgz -C /tmp/otelcol-x --no-same-owner; \
    install -m 0555 "$(find /tmp/otelcol-x -type f -name otelcol-contrib -perm -u+x | head -1)" /usr/local/bin/otelcol-contrib; \
    rm -rf /tmp/otelcol.tgz /tmp/otelcol-x; \
    otelcol-contrib --version

# Envoy: `envoy --mode validate -c <config>` checks a config (schema, references, filters)
# without opening a listener or an upstream connection. The binary also runs a whole proxy
# in a box, against local upstreams only (minimal egress), to test a config end to end; give
# it --disable-hot-restart (no shared memory segment) and a writable --base-id-path if any.
# Fetched and verified in the envoy stage at the top of this file.
COPY --from=envoy /out/envoy /usr/local/bin/envoy
RUN envoy --version

# PowerShell from the upstream tarball (Microsoft publishes no trixie apt repo,
# and the tarball keeps this layer distro-agnostic like the Node one above).
# PSScriptAnalyzer is installed from its PSGallery .nupkg (a zip) into the
# AllUsers module path: the box's $HOME is a fresh mount every session, so a
# CurrentUser install would vanish. Baking it here is also what makes the linter
# work with zero egress.
ARG POWERSHELL_VERSION=7.6.10
ARG PSSCRIPTANALYZER_VERSION=1.25.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) parch=x64;   sha=e261cabc91c78a9afe8d1e5f24731ab0d38204735ab2ec94b0af55102652e10d ;; \
      arm64) parch=arm64; sha=439432cdecf4418413b9a8f547e3ab4d9b40e8e4258913ec3d15fc92c67a9235 ;; \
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
    chmod -R a+rX /usr/local/share/powershell
# pwsh phones home on startup (update check) and ships usage telemetry. In a box
# those domains are blocked, so leaving them on buys a DNS/connect stall on every
# single invocation and nothing else.
ENV POWERSHELL_TELEMETRY_OPTOUT=1 \
    POWERSHELL_UPDATECHECK=Off \
    DOTNET_CLI_TELEMETRY_OPTOUT=1

# ansible-lint in its own venv: trixie's system python is externally-managed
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
    python3 -m venv /opt/ansible; \
    /opt/ansible/bin/pip install --no-cache-dir --require-hashes -r /tmp/ansible-requirements.txt; \
    rm -f /tmp/ansible-requirements.txt; \
    for b in ansible ansible-playbook ansible-galaxy ansible-doc; do \
      ln -s "/opt/ansible/bin/$b" "/usr/local/bin/$b"; \
    done; \
    printf '%s\n' '#!/bin/sh' 'PATH="/opt/ansible/bin:$PATH" exec /opt/ansible/bin/ansible-lint "$@"' \
      > /usr/local/bin/ansible-lint; \
    chmod 0555 /usr/local/bin/ansible-lint; \
    ansible-lint --version

# ansible.windows: the one collection baked in (the scope note above keeps every other
# collection per project). Ansible ships no Windows modules in ansible-core, so without it
# `--syntax-check` rejects every win_* task and ansible-lint quietly skips them; with it a
# box can check Windows playbooks' module names offline. Only the collection: pywinrm and
# Kerberos are for connecting to a Windows host, which a box has no path to. No collection
# dependencies. Pinned like the downloads below: version + sha256 of Galaxy's tarball.
# Bump: pick a release at least 7 days old, take the sha256 from Galaxy's v3 API, and
# check it against `curl -fsSL <download_url> | sha256sum`.
ARG ANSIBLE_WINDOWS_VERSION=3.9.2
ARG ANSIBLE_WINDOWS_SHA256=d1452eb1fa6b55ec75a81be32daa08e9ab0d5086dc3ad5ec8687e3a80b366422
RUN set -eux; \
    export ANSIBLE_HOME=/tmp/ansible-home; \
    t="/tmp/ansible-windows-${ANSIBLE_WINDOWS_VERSION}.tar.gz"; \
    curl -fsSL "https://galaxy.ansible.com/api/v3/plugin/ansible/content/published/collections/artifacts/ansible-windows-${ANSIBLE_WINDOWS_VERSION}.tar.gz" -o "$t"; \
    echo "${ANSIBLE_WINDOWS_SHA256}  $t" | sha256sum -c -; \
    ansible-galaxy collection install --no-deps --offline -p /usr/share/ansible/collections "$t"; \
    chmod -R a+rX /usr/share/ansible; \
    ansible-galaxy collection list ansible.windows -p /usr/share/ansible/collections \
      | awk -v v="$ANSIBLE_WINDOWS_VERSION" '$1 == "ansible.windows" && $2 == v {ok=1} END {exit !ok}'; \
    rm -rf "$t" "$ANSIBLE_HOME"

# ============================================================================
# Infra clients - kubectl, helm, sops, gt, fj, drill.
# ============================================================================
# Unlike the validators above these are clients: they are only useful against an
# endpoint the project grants via `egress =` (an apiserver `IPv4:port`, a Forgejo
# host), and they ship with NO credentials. A kubeconfig, token or age key is a
# host-side grant, never baked in. The offline halves still work at minimal egress:
# `helm lint|template` on a local chart, `kubectl kustomize`, `sops filestatus`.
# Pinned by version + sha256 per arch, same as the validators. drill comes from the apt
# layer at the top.
ARG KUBECTL_VERSION=1.37.2
ARG HELM_VERSION=4.3.2
ARG SOPS_VERSION=3.13.3
# gt (Gitea CLI, gitea.com/gitea/cli): the release binary from dl.gitea.com. The pins come from
# the release's checksums.txt (GPG-signed upstream; that key is not verified here).
ARG GT_VERSION=2.0.0
# fj (forgejo-cli, codeberg.org/forgejo-contrib/forgejo-cli): Forgejo's own CLI, here for its
# --help (the box's Forgejo client is gt; fj gets no login). Upstream publishes no checksums, so
# these pins are the release tarballs' sha256 as first downloaded. Dynamically linked against
# glibc and OpenSSL 3 (both in the base); the version run below fails the build without them.
ARG FJ_VERSION=0.7.0
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) kcsha=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4; \
             hmsha=d1c0278d46beab79582d7e50f5b3dc206944ba8e577cde618513fd07daa53983; \
             spsha=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b; \
             gtsha=228cc69be2089a4bba06762b262fd61fdc6ce95d92e01e2bce1c29465bbb498e; \
             fjarch=x86_64; fjsha=6803c12eed17bfadb40ba95da2a6ab58f9b4a7dc10eabfe3512fce7e2fe6216f ;; \
      arm64) kcsha=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509; \
             hmsha=df31cb61680ef728f82c770e5280dd565617bee6b039d37e85c677288be4bbb0; \
             spsha=53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77; \
             gtsha=40267c0d907501843a9fefc1a79ff589716d3ea65f8e92e1821be1d579808282; \
             fjarch=aarch64; fjsha=198987908e194704b4a350119596547bc95cd9b6518024d6d02c26f061cfce83 ;; \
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
    curl -fsSL "https://dl.gitea.com/gitea-cli/${GT_VERSION}/gitea-cli-${GT_VERSION}-linux-${arch}" -o /tmp/gt; \
    echo "${gtsha}  /tmp/gt" | sha256sum -c -; \
    install -m 0555 /tmp/gt /usr/local/bin/gt; \
    curl -fsSL "https://codeberg.org/forgejo-contrib/forgejo-cli/releases/download/v${FJ_VERSION}/forgejo-cli-${fjarch}-linux.tar.gz" -o /tmp/fj.tgz; \
    echo "${fjsha}  /tmp/fj.tgz" | sha256sum -c -; \
    tar -xzf /tmp/fj.tgz -C /usr/local/bin --no-same-owner fj; \
    chmod 0555 /usr/local/bin/fj; \
    rm -f /tmp/kubectl /tmp/helm.tgz /tmp/sops /tmp/gt /tmp/fj.tgz; \
    kubectl version --client; helm version --short; sops --version --disable-version-check; gt --version; fj version; drill -v
# sops checks GitHub for a newer release; blocked in a box, that is a stall per call.
ENV SOPS_DISABLE_VERSION_CHECK=1
# gt checks for a new release the same way.
ENV GITEA_CLI_NO_UPDATE_NOTIFIER=1

# No setuid or setgid file in the box. None is needed at runtime: the entrypoint drops to dev with
# gosu (not setuid), and su, mount, passwd and the rest only matter to a box that could gain
# privileges, which no_new_privs already stops. Without the bit each one is an ordinary program
# run as dev. The packages behind them are Debian's required base (util-linux is Essential), so
# they stay installed and lose only the bit. Each image does this after its last package
# install, so none can bring a bit back unnoticed; the image smoke test checks the running box.
RUN find / -xdev -type f -perm /6000 -exec chmod ug-s {} + \
    && ! find / -xdev -type f -perm /6000 | grep .

# Claude Code LAST: copied from the base image built alongside this one (see the top of
# this file). Only ~/.local: the rest of the base's $HOME is installer residue that the
# launcher's mounts (~/.claude, ~/.claude.json) cover at runtime anyway.
COPY --from=claude --chown=dev:dev /home/dev/.local /home/dev/.local
RUN gosu dev claude --version


# ENTRYPOINT / CMD / USER(root) / WORKDIR / PATH are all inherited from the base's `os`
# stage: the entrypoint still raises the firewall as root, then drops to the dev user.
