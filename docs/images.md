# Images

`make install-airlock` builds the images in layers.

| Image | What it is |
| --- | --- |
| `claude-airlock:base` | Debian + Claude Code + the egress firewall and proxy bridge, and little else: curl, jq and a bare `python3` (no pip or venv). No git, gh or editor; those are in `:dev`. |
| `claude-airlock:os` | The base without Claude Code (its `os` build stage). Not a box image: `:dev` builds on it and copies Claude Code from `:base` as its last layer. |
| `claude-airlock:dev` *(default)* | Base + the core developer tools (git, make, less, vim, neovim, zsh, ripgrep, xxd, file, tree, sqlite3, moreutils, zstd, xz-utils, shfmt, unzip, drill, ACL tools, rsync, shellcheck, bats) + the [optional groups](#optional-groups) the host selects: Python, Node, Go, PowerShell, the infra clients, the [offline config validators](#config-validators), PostgreSQL, wheel sets. No credentials baked in. |
| `claude-airlock:playwright` | Dev + headless Chromium + the Playwright MCP. Not built by the install. |

- **Choose an image** with `AIRLOCK_IMAGE` in the host config, or per project with
  `image = claude-airlock:playwright` in `.airlock/config` (it must be a `claude-airlock:*`
  tag).
- **Build `:playwright` on demand:** `docker build -t claude-airlock:playwright
  image/playwright` (with podman, `podman build`).
- **Build `:dev` by hand:** build `:base` and `:os` first, e.g. `podman build --target os
  -t claude-airlock:os image`.
- **PostgreSQL in a box** (the `postgres` group): start it with `airlock-pg-start`
  (`localhost:5432`, ephemeral).
- **What a box carries:** `cat /etc/airlock/groups` in the box, or
  `podman image inspect -f '{{index .Labels "org.claude-airlock.groups"}}' claude-airlock:dev`.

## Optional groups

Most of `:dev` is optional. Groups are listed in `image/dev/groups`, and **the host picks
which ones are built** in a root-owned file, `/etc/claude-airlock/groups`
([configuration.md](configuration.md#optional-image-groups)). Every group is off by default,
so a host without the file builds a core-only image. Only groups in the catalog can be
selected: adding a package to the image means adding a group, or changing one, in this repo,
with its pins and checks.

| Group | Adds | Needs | Size (amd64, about) |
| --- | --- | --- | --- |
| `python` | pip, venv, headers, distro modules (yaml, requests, cryptography, openpyxl, jinja2), yamllint, pytest, mypy, Hypothesis, uv | | not measured |
| `build-tools` | C/C++ toolchain (build-essential, pkg-config) | | not measured |
| `images` | ImageMagick, Pillow, rsvg-convert (librsvg) | | not measured |
| `node` | Node.js 24, npm | | 206 MB |
| `go` | Go toolchain, `GOTOOLCHAIN=local` | | 257 MB |
| `kubernetes` | kubectl, helm, sops | | 238 MB with `forgejo` |
| `github` | gh | | not measured |
| `forgejo` | gt, fj | | (with `kubernetes`) |
| `observability` | promtool, vector, vmalert, vmalert-tool, amtool | | 284 MB + the VictoriaMetrics and Alertmanager tools (not measured) |
| `alloy` | Grafana Alloy | | 606 MB |
| `otelcol` | OpenTelemetry Collector (contrib) | | 410 MB |
| `terraform` | terraform, tflint | | 186 MB |
| `ansible` | ansible-lint venv, `ansible.windows` | `python` | 76 MB |
| `powershell` | PowerShell 7, PSScriptAnalyzer | | 478 MB |
| `envoy` | `envoy --mode validate`, luajit | | 107 MB + luajit |
| `ansible-collections` | community.general, community.postgresql, community.sops, vmware.vmware, vmware.vmware_rest, oxlorg.opnsense | `ansible` | not measured |
| `postgres` | PostgreSQL server and client | | not measured |
| `ssh` | OpenSSH client tools: `ssh-keygen`, `ssh -G` (no keys, no agent in a box) | | not measured |
| `python-vsphere` | wheels: `vcf-sdk` (pyvmomi, vAPI clients) | `python` | |
| `python-mcp` | wheels: `mcp` (MCP Python SDK 2.x) | `python` | |
| `python-build` | wheels: build backends (hatchling, setuptools, wheel, flit-core, poetry-core, setuptools-scm, uv-build), for offline editable and local installs | `python` | |

Sizes are rough, from one amd64 build's layers. The apt-based groups are not measured.

- **Each group is self-contained** and always adds the same tools. A group that needs
  another one fails the install unless both are selected; it never pulls the other one in
  on its own.
- **Python wheel sets** (`python-<set>`) hold wheels without installing them. A project builds
  its own `.venv` from a set offline: `pip install --no-index --find-links
  /opt/python-wheels/<set> -r requirements.txt`, or `uv pip install --offline --find-links
  /opt/python-wheels/<set> ...`. A script that creates its own uv venvs runs unchanged with
  `UV_OFFLINE=1 UV_FIND_LINKS=/opt/python-wheels/<a>,/opt/python-wheels/<b>` (comma-separated).
  `uv sync` from a `uv.lock` that names PyPI is not expected to use them (uv installs the
  lock's recorded sources; not verified here).
  The set's exact lock is `/opt/python-wheels/<set>/requirements.txt`.
  Nothing is on `sys.path`. Each set has its own hash lock (`image/dev/python-wheels/<set>.txt`).
- **`make image-smoke` follows the image.** It checks that the record matches the image in
  both directions: every listed group's probe exists, and no unlisted group's probe does.
  It runs each built group's checks and prints `skipped: group X is not in this image` for
  the others.
- Changing the selection rebuilds the group layers only, never the core layers.
- `:playwright` needs the `node` group.

## Config validators

Infrastructure-as-code tooling in `:dev` (each tool in its [group](#optional-groups); shellcheck and bats are core) that runs to completion at **minimal egress**: no
provider downloads, no collection resolution, no plugin fetches. Syntax and lint only.

| Tool | What works offline |
| --- | --- |
| `promtool check config\|rules`, `promtool test rules` | Prometheus config, alerting and recording rules, rule unit tests |
| `terraform fmt -check` | HCL syntax and formatting (exit 3 = drift, 2 = syntax error) |
| `tflint` | the `terraform` ruleset bundled inside the binary |
| `ansible-lint` | playbook and role lint (`ANSIBLE_LINT_NODEPS=1` is set image-wide, see below) |
| `ansible-playbook --syntax-check`, `ansible-doc` with `ansible.windows` | the `ansible` group's collection: Windows playbooks' `win_*` module names resolve offline, and `ansible-doc` shows their options. Arguments are not checked: ansible-lint's `args` rule skips PowerShell modules. pywinrm is not included (a box cannot reach a Windows host) |
| `vector validate --no-environment` | config parse and topology, no component or health checks |
| `vmalert -dryRun -rule=...`, `vmalert-tool unittest`, `amtool check-config` | MetricsQL rules (which promtool cannot parse), rule unit tests, Alertmanager configs |
| `alloy fmt -t`, `alloy validate` | Alloy syntax and formatting, component references and argument schemas |
| `otelcol-contrib validate --config` | OpenTelemetry Collector (contrib distribution) config: loads it, runs every component's own validation and builds the pipeline graph, without starting a component. File, `env:` and `yaml:` config sources only; validate with the version you deploy |
| `envoy --mode validate -c` | Envoy config schema, references and filters, no listener opened. The binary also runs a whole proxy against local upstreams (`--disable-hot-restart`), to test a config end to end |
| `luajit` | Lua 5.1 as Envoy's Lua filter runs it, for unit tests of filter code outside Envoy |
| `Invoke-ScriptAnalyzer` (pwsh) | PowerShell lint. Bundles the Windows PowerShell 5.1 **compatibility profiles**, so `PSUseCompatibleSyntax` / `PSUseCompatibleCommands` can catch 7.x-only syntax that would fail on a 5.1 guest. |
| `shellcheck` | shell lint; also what this repo's `make lint` and pre-commit hook run |
| `bats` | shell test runner; this repo's `make test` |
| `pytest` (`python3-pytest`), `mypy`, Hypothesis (`python3-hypothesis`), `uv` / `uvx` | Python test runner, type checker (Debian's mypy, compiled), property-based testing under pytest, and project tool. A suite that needs only the image's Python and distro modules runs offline; `uv sync` / `uv run` with dependencies needs PyPI (`egress =`). `UV_PYTHON_DOWNLOADS=never`: uv uses the image's Python 3.13 and never downloads another |
| Python wheel sets, `/opt/python-wheels/<set>` | wheels (not installed) for libraries a project cannot fetch without PyPI; see [optional groups](#optional-groups) |
| `magick` (ImageMagick), Pillow (`python3-pil`), `rsvg-convert` (`librsvg2-bin`) | image conversion and inspection, to make and verify images, and SVG rendering to PNG (`airlock paste` converts on the host) |

**Deliberately out of scope**, because they need the network and would otherwise degrade to
a no-op in a box: `terraform init` / `validate`, `tflint --init` (external rulesets),
`ansible-galaxy collection install`, bare `vector validate`, `alloy run` (which starts
the components and reports usage upstream), and running `otelcol-contrib` itself or with a remote
config source (`http:`, `s3:`). They fail rather than lie. A project that
really needs one opens a narrow `egress =` in `.airlock/config` for a one-time fetch, and
caches the result with `artifact_dirs` (e.g. `.terraform`), which persists across sessions.
`ansible.windows` comes with the `ansible` group: ansible-core has no Windows modules,
and without it every `win_*` task fails syntax-check. The `ansible-collections` group adds
the set in `image/dev/ansible-collections.txt`; any other collection stays per project.
They live in Ansible's default collection path, `/usr/share/ansible/collections`: a project whose `ansible.cfg` sets
`collections_path` (or that exports `ANSIBLE_COLLECTIONS_PATH`) must keep that directory in
the list, or the collections disappear.

**Two settings are load-bearing:**

- `ANSIBLE_LINT_NODEPS=1` forces ansible-lint's offline mode. By default it installs
  `requirements.yml` collections and refreshes JSON schemas over the network, which the box
  refuses; offline mode skips the attempt.
- `POWERSHELL_UPDATECHECK=Off` and `POWERSHELL_TELEMETRY_OPTOUT=1` do the same for pwsh's
  startup update check.

**`make image-smoke` proves the table.** It runs each validator inside a real box at
minimal egress against a **known-bad** fixture, and fails if the tool accepts it. Checking
only that valid input passes would not catch a validator that has quietly stopped
validating. It also covers the offline halves of the infra clients (`kubectl kustomize`,
`helm lint|template`, `sops filestatus`), plus node, pwsh, the wheel sets, Go (`go test`, a short fuzz
run, `go vet`, and `GOTOOLCHAIN=local` refusing to download a newer toolchain) and
`airlock-pg-start`, each for the groups the image was built with. First, through the image's real entrypoint, it checks the box's init
(`scripts/init-checks.sh`), in the firewall and the proxy posture: PID 1 is dumb-init as `dev`,
no process runs as root or holds a capability, no file is setuid or setgid, and an orphaned
process is reaped.

## What is pinned

In `:base` and `:dev`, the validators and infra clients (except `drill`, which is a Debian
package) are pinned by version and sha256 in `image/dev/Dockerfile`, and so is everything
else those images download, except the Ansible collections: those by git commit. `:playwright` is not pinned: it installs Playwright and Chromium
with npm and Playwright's own installer, at whatever version is current.

- Node, by tarball checksum;
- Go, by go.dev tarball checksum, with `GOTOOLCHAIN=local` so it never fetches another
  toolchain (modules for a project with dependencies need `proxy.golang.org` and
  `sum.golang.org` in its `egress =`);
- the ansible-lint venv, by a hash for every package (`image/dev/ansible-requirements.txt`);
- the Python wheel sets, by a hash for every wheel (`image/dev/python-wheels/<set>.txt`);
- the `ansible.windows` collection and the `ansible-collections` set (`image/dev/ansible-collections.txt`), by commit, built from
  their own repositories, not from Galaxy;
- vmalert and vmalert-tool by the release's per-binary checksums, amtool by its tarball's;
- Claude Code, through a vendored copy of its installer (`image/claude-install.sh`), which
  checks the binary against the release manifest. `make claude-installer-diff` shows what
  upstream has changed; see [install.md](install.md#the-claude-code-installer-is-vendored).
- shellcheck and bats too (not apt), at the same versions `make bootstrap` vendors and CI
  runs, so lint results cannot differ between CI and a box. (A host with its own system
  shellcheck uses that one: `.tooling/` sits in a directory boxes can write to.)

Only Debian floats: the `debian:trixie-slim` base is pulled by tag, not digest, and its
packages move on the weekly refresh.

## Corporate or internal CA certificates

If you sit behind a TLS-inspecting proxy, or need to reach internal HTTPS services whose
certificates chain to a private PKI, give the images your CA chain. Put it in the host's own
directory, root's, kept with the rest of the host's config, and rebuild:

```sh
sudo install -d -m 0755 /etc/claude-airlock/ca
sudo install -m 0644 /path/to/your-root-ca.crt /etc/claude-airlock/ca/
make install-airlock          # rebuild the images
```

- `make install-airlock` checks every `.crt` there and lists each certificate's subject and
  fingerprint. It refuses the directory or a file that is a link, isn't root's, or is writable
  by group or others: every image trusts what is there, so whoever can write it can get into
  every box's trust. Each file must hold PEM CA certificates (`CA:TRUE`) and nothing else: no
  leaf certificates, **never private keys**.
- The directory is checked all the way up: it and every directory above it must be root's and
  not writable by group or others, with no link anywhere in its path. Each file is read once
  into a private copy, and that copy is what is checked and built.
- A file with comment or "Bag Attributes" lines is refused. To keep only the certificates
  (every one of a chain): `sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p'
  FILE > CLEAN.crt`. A root without `basicConstraints` (an old X.509 v1 root) is refused
  too. The checks need OpenSSL 1.1.1 or later.
- `AIRLOCK_CA_REQUIRED=1` in the host config makes an install with no CA certificate in the
  host's directory an error, for hosts that can't work without one. A bundle install (another
  account's version, such as the agent users') checks the bundle's images carry some instead. `AIRLOCK_CA_DIR` names
  another directory (same rules).
- Without root: `AIRLOCK_CA_DIR=clone` in the host config takes `image/certs/` in the clone
  instead (untracked by design; the certificate checks, not the ownership ones). Only with that
  setting: certificates found in the clone otherwise stop the install, since a box that can
  write the clone could have put them there. `AIRLOCK_CA_REQUIRED=1` never accepts them.
- Nothing here is needed on a normal home network; with no certificates the CA layer is a no-op.
- The chain is trusted by curl, git and Python only, never by Node, so Claude's own TLS
  stays on its built-in roots (see [security-model.md](security-model.md#a-private-ca-chain-stays-out-of-claudes-own-tls)).
