# Images

`make install-airlock` builds the images in layers.

| Image | What it is |
| --- | --- |
| `claude-airlock:base` | Debian + Claude Code + the egress firewall and proxy bridge, and little else: curl, jq and a bare `python3` (no pip or venv). No git, gh or editor; those are in `:dev`. |
| `claude-airlock:os` | The base without Claude Code (its `os` build stage). Not a box image: `:dev` builds on it and copies Claude Code from `:base` as its last layer. |
| `claude-airlock:dev` *(default)* | Base + git, gh, make, less, vim, neovim, zsh, ripgrep, xxd, file, tree, sqlite3, moreutils, zstd, shfmt, Python (pip, venv, pytest, mypy, Hypothesis, uv), Node, Go, PowerShell, build tools, PostgreSQL, YAML tooling, ACL tools (`setfacl`, `getfacl`), rsync, infra clients (kubectl, helm, sops, gt, fj, drill; no credentials baked in), and the [offline config validators](#config-validators). |
| `claude-airlock:playwright` | Dev + headless Chromium + the Playwright MCP. Not built by the install. |

- **Choose an image** with `AIRLOCK_IMAGE` in the host config, or per project with
  `image = claude-airlock:playwright` in `.airlock/config` (it must be a `claude-airlock:*`
  tag).
- **Build `:playwright` on demand:** `docker build -t claude-airlock:playwright
  image/playwright` (with podman, `podman build`).
- **Build `:dev` by hand:** build `:base` and `:os` first, e.g. `podman build --target os
  -t claude-airlock:os image`.
- **PostgreSQL in a box:** start it with `airlock-pg-start` (`localhost:5432`, ephemeral).

## Config validators

Infrastructure-as-code tooling in `:dev` that runs to completion at **minimal egress**: no
provider downloads, no collection resolution, no plugin fetches. Syntax and lint only.

| Tool | What works offline |
| --- | --- |
| `promtool check config\|rules`, `promtool test rules` | Prometheus config, alerting and recording rules, rule unit tests |
| `terraform fmt -check` | HCL syntax and formatting (exit 3 = drift, 2 = syntax error) |
| `tflint` | the `terraform` ruleset bundled inside the binary |
| `ansible-lint` | playbook and role lint (`ANSIBLE_LINT_NODEPS=1` is set image-wide, see below) |
| `ansible-playbook --syntax-check`, `ansible-doc` with `ansible.windows` | the one baked-in collection: Windows playbooks' `win_*` module names resolve offline, and `ansible-doc` shows their options. Arguments are not checked: ansible-lint's `args` rule skips PowerShell modules. pywinrm is not included (a box cannot reach a Windows host) |
| `vector validate --no-environment` | config parse and topology, no component or health checks |
| `alloy fmt -t`, `alloy validate` | Alloy syntax and formatting, component references and argument schemas |
| `otelcol-contrib validate --config` | OpenTelemetry Collector (contrib distribution) config: loads it, runs every component's own validation and builds the pipeline graph, without starting a component. File, `env:` and `yaml:` config sources only; validate with the version you deploy |
| `envoy --mode validate -c` | Envoy config schema, references and filters, no listener opened. The binary also runs a whole proxy against local upstreams (`--disable-hot-restart`), to test a config end to end |
| `luajit` | Lua 5.1 as Envoy's Lua filter runs it, for unit tests of filter code outside Envoy |
| `Invoke-ScriptAnalyzer` (pwsh) | PowerShell lint. Bundles the Windows PowerShell 5.1 **compatibility profiles**, so `PSUseCompatibleSyntax` / `PSUseCompatibleCommands` can catch 7.x-only syntax that would fail on a 5.1 guest. |
| `shellcheck` | shell lint; also what this repo's `make lint` and pre-commit hook run |
| `bats` | shell test runner; this repo's `make test` |
| `pytest` (`python3-pytest`), `mypy`, Hypothesis (`python3-hypothesis`), `uv` / `uvx` | Python test runner, type checker (Debian's mypy, compiled), property-based testing under pytest, and project tool. A suite that needs only the image's Python and distro modules runs offline; `uv sync` / `uv run` with dependencies needs PyPI (`egress =`). `UV_PYTHON_DOWNLOADS=never`: uv uses the image's Python 3.13 and never downloads another |
| `magick` (ImageMagick), Pillow (`python3-pil`) | image conversion and inspection; backs `airlock paste` where the clipboard offers BMP |

**Deliberately out of scope**, because they need the network and would otherwise degrade to
a no-op in a box: `terraform init` / `validate`, `tflint --init` (external rulesets),
`ansible-galaxy collection install`, bare `vector validate`, `alloy run` (which starts
the components and reports usage upstream), and running `otelcol-contrib` itself or with a remote
config source (`http:`, `s3:`). They fail rather than lie. A project that
really needs one opens a narrow `egress =` in `.airlock/config` for a one-time fetch, and
caches the result with `artifact_dirs` (e.g. `.terraform`), which persists across sessions.
`ansible.windows` is the one collection the image carries itself: ansible-core has no
Windows modules, and without it every `win_*` task fails syntax-check. It lives in Ansible's default
collection path, `/usr/share/ansible/collections`: a project whose `ansible.cfg` sets
`collections_path` (or that exports `ANSIBLE_COLLECTIONS_PATH`) must keep that directory in
the list, or the collection disappears.

**Two settings are load-bearing:**

- `ANSIBLE_LINT_NODEPS=1` forces ansible-lint's offline mode. By default it installs
  `requirements.yml` collections and refreshes JSON schemas over the network. The firewall
  **drops** rather than rejects, so that would stall instead of failing.
- `POWERSHELL_UPDATECHECK=Off` and `POWERSHELL_TELEMETRY_OPTOUT=1` do the same for pwsh's
  startup update check.

**`make image-smoke` proves the table.** It runs each validator inside a real box at
minimal egress against a **known-bad** fixture, and fails if the tool accepts it. Checking
only that valid input passes would not catch a validator that has quietly stopped
validating. It also covers the offline halves of the infra clients (`kubectl kustomize`,
`helm lint|template`, `sops filestatus`), plus node, pwsh, Go (`go test`, a short fuzz
run, `go vet`, and `GOTOOLCHAIN=local` refusing to download a newer toolchain) and
`airlock-pg-start`. First, through the image's real entrypoint, it checks the box's init
(`scripts/init-checks.sh`), in the firewall and the proxy posture: PID 1 is dumb-init as `dev`,
no process runs as root or holds a capability, no file is setuid or setgid, and an orphaned
process is reaped.

## What is pinned

In `:base` and `:dev`, the validators and infra clients (except `drill`, which is a Debian
package) are pinned by version and sha256 in `image/dev/Dockerfile`, and so is everything
else those images download. `:playwright` is not pinned: it installs Playwright and Chromium
with npm and Playwright's own installer, at whatever version is current.

- Node, by tarball checksum;
- Go, by go.dev tarball checksum, with `GOTOOLCHAIN=local` so it never fetches another
  toolchain (modules for a project with dependencies need `proxy.golang.org` and
  `sum.golang.org` in its `egress =`);
- the ansible-lint venv, by a hash for every package (`image/dev/ansible-requirements.txt`);
- the `ansible.windows` collection, by Galaxy tarball checksum;
- Claude Code, through a vendored copy of its installer (`image/claude-install.sh`), which
  checks the binary against the release manifest. `make claude-installer-diff` shows what
  upstream has changed; see [install.md](install.md#the-claude-code-installer-is-vendored).
- shellcheck and bats too (not apt), at the same versions `make bootstrap` vendors and CI
  runs, so lint results cannot differ between CI and a box. (A host with its own system
  shellcheck uses that one: `.tooling/` sits in a directory boxes can write to.)

Only the Debian packages float, on the weekly refresh.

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
