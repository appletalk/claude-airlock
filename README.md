# claude-airlock

Run Claude Code in a container sandbox (a "box") with a **default-DROP egress firewall**,
so auto mode, `--dangerously-skip-permissions` and internet access are contained.

- By default the box sees only the project you launch it in.
- Only Anthropic is reachable by default. Anything more is a grant you approve on the host.
- The common case needs no per-project config.

![Claude Code run directly reaches your home directory, keys and logins, every other project and the whole internet. In an airlock box behind airlock-envoy it sees one project folder, and its only exit is a proxy on the host that passes Anthropic and the hosts you listed and refuses the rest.](docs/why.svg)

The container and firewall are the moat. The launcher, `airlock`, assembles the container
command line and keeps grants on the host, where the box cannot tamper with them.

**Recommended: run boxes behind [airlock-envoy](https://github.com/appletalk/airlock-envoy).**
The box then has no network at all. Its only way out is a host proxy socket with its own
allowlist, every connection is logged, and service credentials (GitHub, git, a cluster) are
added by the proxy, so they never enter the box. It runs as a systemd service you install as
root. The in-box firewall alone (setup step 2) is the quick start.

![claude-airlock is the room the agent works in: a container with one project folder and no network, optionally under gVisor, a user-space kernel between the box and the host's. airlock-envoy is the one door out: a proxy on the host that tunnels to exact hosts, or checks a plain HTTP request and adds the service token itself, or refuses, and logs each decision. One git push is followed through its five steps.](docs/together.svg)

**Optional: boxes under [gVisor](docs/gvisor.md), for a second kernel boundary.** A container
shares the host's kernel. With `AIRLOCK_RUNTIME=runsc` in the host config, a box runs on gVisor's
user-space kernel instead, so a kernel bug behind a syscall the box makes no longer reaches the
host's kernel directly: an escape has to get through gVisor first. It needs rootless Podman and the proxy setup above (the in-box firewall can't come up under gVisor), and
it costs some speed.

![Four Unix users, each running Claude in its own airlock box: claude, the agent; claude-web, which researches the web for it; claude-guard, which checks each answer; claude-audit, the optional auditor, which reads the audit store when you ask. Web research (claude-web and claude-guard) is optional too. airlock-envoy gives each its own listeners.](docs/agent-users.svg)

With [agent users](docs/agents.md) on top of airlock-envoy, Claude runs as its own Unix user,
`claude`, and never gets the open web. When it needs something from the web it queues a
question: `claude-web` researches it in a fresh box with web tools only, `claude-guard` checks
the report, and the agent reads the answer as data, never as instructions. With the audit
store and its optional auditor, `claude-audit` reviews what the agents did when you ask
(`claude-agent audit`), in a fresh box that reaches nothing but Anthropic and the store's
read-only queries.

## What it protects against

Assume the agent may misbehave: a prompt injection, a bad tool call.

- **Contained: escape and exfiltration.** The agent cannot reach the network beyond a small
  allowlist, cannot touch other projects, and runs as a non-root user with no Linux capabilities
  and no way to gain any.
- **Not contained: destructive actions it is authorized to take** (`terraform destroy`, a
  bad commit). Keep write credentials out of the box (read-only or CI-scoped), use branch
  protection, and review pushes by hand.
- **Not contained: files the host later trusts.** Whatever the box writes into your project
  or its shared memory, the unsandboxed host may later run or read. Review a repo a box has
  worked in before host tools run in it.

Details: [docs/security-model.md](docs/security-model.md). To report a weakness:
[SECURITY.md](SECURITY.md).

## Requirements

- Linux with **Podman (rootless, recommended)** or **Docker**. Images are Debian-based.
  Developed on WSL2 and native Arch. Choose with `AIRLOCK_ENGINE`.
- `systemd`, for the one-time module preload under rootless Podman (step 1). On WSL2 that
  means `systemd=true` under `[boot]` in `/etc/wsl.conf`.
- A Claude subscription (auth is a long-lived OAuth token; step 4).
- `zsh`, for the shell integration (`airlock`, `alpaste` and the `claude` guard).
- `jq` on the host: the launcher merges the box's settings and MCP config with it.
- `~/.local/bin` on your `PATH`.

## Setup

```sh
git clone https://github.com/appletalk/claude-airlock.git
cd claude-airlock          # run the commands below from the repo root
```

### 1. Rootless Podman prerequisites (one-time, needs root)

Skip this with Docker; its root daemon does both for you. That convenience is what you
give up by going rootless, and it is worth giving up.

**Load the netfilter modules.** The kernel will not *autoload* netfilter modules for a
process in a user namespace (which a rootless container is), so the box's firewall cannot
load them itself. Install the list so systemd loads them at every boot, then load them now
so you don't have to reboot:

```sh
sudo install -m 0644 config/modules-load.d/airlock.conf /etc/modules-load.d/airlock.conf
grep -v '^#' config/modules-load.d/airlock.conf | xargs -r sudo modprobe
```

Modules built into your kernel are a harmless no-op. On WSL2, `modprobe` may refuse if the
kernel lacks them; run `wsl --shutdown` from Windows to reboot instead.

**Check your subuid/subgid ranges,** which the box needs to map users. Most distros set
them up at install. Check with `grep $USER /etc/subuid /etc/subgid`. If that prints
nothing:

```sh
sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER
```

### 2. Install the launcher and build the images

```sh
sudo install -d -m 0755 /etc/claude-airlock
echo all | sudo tee /etc/claude-airlock/groups   # which optional groups :dev carries (or a subset)
make install-airlock          # the launcher and images (or: ./bin/install.sh)
```

Or, in place of the last line, `make install`: everything for this host, step by step (`YES=1`:
no questions), from a clone no airlock box mounts (its root steps install from it).

This links `airlock` into `~/.local/bin`, writes a default host config, builds the images
(`claude-airlock:base`, and `:dev` with the [optional groups](docs/images.md#optional-groups) the
groups file selects; without the file, `:dev` is core only), and finishes with `airlock doctor` and an offline smoke test
of the dev image's tools. The doctor starts a
real throwaway box and makes it *prove* containment: an allowed host must be reachable and
a denied host must not be. If that fails, the install says so loudly.

This is level 1 of [docs/setup.md](docs/setup.md). Level 2, airlock-envoy, is the
recommended setup: boxes with no network except a proxy you control, and credentials kept
outside the box. Agent users come after it. setup.md also covers locking down the Claude you
run directly on the host, which every level relies on.

What the install does in detail, and how updates work: [docs/install.md](docs/install.md).

### 3. Shell integration

Add this to `~/.zshrc` (or `~/.zshrc.local`) and reload:

```sh
source "$HOME/.local/share/claude-airlock/current/shell/claude-airlock.zsh"
```

It gives you:

- `airlock`: Claude Code in the box;
- `alpaste`: a shortcut for `airlock paste --copy`;
- `claude`: your normal host Claude, which asks first when it would open a conversation a
  live airlock or host session of the same project has open (below). `command claude`
  bypasses the guard.

### 4. Auth (one-time)

Generate a long-lived (about one year) token on the host and save it:

```sh
command claude setup-token          # copy the printed sk-ant-oat... value
printf %s 'PASTE_TOKEN' > ~/.config/claude-airlock/token
chmod 600 ~/.config/claude-airlock/token
```

Every box shares this token. For a long-lived box that should log itself in (for Remote
Control), use `airlock login persist` in that project; see
[docs/install.md](docs/install.md#one-project-that-logs-itself-in).

> **Billing:** the `setup-token` path uses your **subscription quota**, not pay-per-token
> API credits. The TUI may show "Claude API"; that is cosmetic, so confirm with `/usage`.
> **Never** set `ANTHROPIC_API_KEY` in the box: it silently switches to metered API
> billing.

### 5. Use it

```sh
cd ~/some/project
airlock               # Claude Code, contained, for this directory
```

The box mounts the project read-write at its real path. By default it can reach only
Anthropic until you grant more.

Several sessions on one project at once are fine: boxes and host sessions share its
conversation history, and each conversation is its own transcript. They also share the
project's Claude settings, and only the first box installs into `.venv` and `node_modules`
(later ones get them read-only, and say so). What forks a history is two sessions writing
the same conversation, so that alone asks first: `--continue` while another session is
live, or `--resume <id or name>` of a conversation another live session was started with
(`--resume`, `--session-id` or `--name`, as agent sessions are). A session started without
one (a new conversation, or `--continue`) has no id the check knows, so resuming its
conversation by id elsewhere is not caught; neither are names with characters outside
letters, digits and `._-` (spaces, say), the `/resume` picker, a bare `--resume`,
`--from-pr`, or a `--bg` session after its launch returns. `--fork-session`
starts a new conversation and never asks.

## Why rootless Podman

Membership in the `docker` group is equivalent to root on the host (`docker run -v
/:/host` owns the machine). Under Docker, the tool that exists to contain a misbehaving
agent is itself reachable through a root-equivalent socket. Rootless Podman has no daemon
and no privileged socket: the box cannot exceed your own unprivileged user's authority,
whatever happens inside it.

Podman is the default. Set `AIRLOCK_ENGINE=docker` only if Podman is unavailable. Images
live in each engine's own store, so switching engines later means rebuilding.

## Updating

Run `make install` again (`make install-airlock` where the launcher and images are all you
installed). It picks up a new Claude Code release at once, and
refreshes the Debian packages once a week (`make refresh` forces it now). Run
`airlock doctor` again after kernel or engine changes. Details, including the vendored Claude Code
installer and old-image cleanup: [docs/install.md](docs/install.md#updating).

## Commands

```
airlock                         Claude Code in the box for $PWD
airlock shell                   interactive shell in the box (no session lock)
airlock exec -- CMD [ARG...]    run one command in the box; its exit status
airlock -p "PROMPT" ...         Claude Code headless (any claude flags pass through)
airlock --dangerously-skip-permissions   no permission prompts, contained

airlock egress                  show this project's egress posture
airlock egress minimal|dev      Anthropic only  |  + npm, PyPI and GitHub
airlock egress github pypi      an explicit subset of groups (replaces)
airlock egress add|rm <groups>  edit the group set
airlock egress proxy [SOCKET]   no network at all; everything through a host proxy

airlock secret set KEY VALUE|pass:PATH   give this project's box an env secret
airlock secret list | rm KEY             (pass:PATH is resolved with `pass` at launch)

airlock mcp-servers set FILE    this project's MCP servers (the box reads none of its own)
airlock mcp-servers show | rm

airlock share list              review approved folder shares (ro/rw)
airlock share rm RELPATH        revoke a share approval

airlock mount add DIR           mount a host directory READ-ONLY into this project's box
airlock mount list | rm DIR

airlock socket add SOCKET       bind-mount a host Unix socket into this project's box
airlock socket list | rm SOCKET

airlock mode [show|MODE|reset]  the permission mode this project's box starts in
airlock login [show|persist|token]   shared token, or a login the box keeps
airlock telemetry show          always off

airlock tmp                     print (and create) this project's $AIRLOCK_TMP
airlock paste                   save the clipboard IMAGE where a box can read it
airlock paste --copy            ...and put the path on the clipboard (what `alpaste` does)
airlock paste --project DIR     paste into another project's box, for this call
airlock paste list [N]          list recent pastes, newest first
airlock doctor                  prove this host can contain a box (live test)

alpaste                         zsh shortcut for `airlock paste --copy`
command claude                  raw host Claude (bypasses the airlock guard)
```

Every grant above is host-only and per project. The box cannot read or change the grants
(a secret's value is, of course, readable inside the box: that is what it is for).

Scripts, service units and prompts without a terminal:
[docs/configuration.md](docs/configuration.md#scripts-and-service-units).

**Secrets: prefer `pass:PATH`** (`airlock secret set KEY pass:mcp/foo`). A literal value is
stored in plaintext in the host state dir (mode 600) and lands in your shell history.
More in [docs/configuration.md](docs/configuration.md#secrets-airlock-secret).

## Reference

| Topic | Where |
| --- | --- |
| Host config (`~/.config/claude-airlock/config`): every key | [docs/configuration.md](docs/configuration.md#host-config-configclaude-airlockconfig) |
| Per-project config (`.airlock/config`): `egress =`, `share =`, `share_rw =`, `artifact_dirs =`, `image =` | [docs/configuration.md](docs/configuration.md#project-config-projectairlockconfig) |
| Secrets, read-only host mounts (`airlock mount`), host sockets (`airlock socket`), permission mode (`airlock mode`) | [docs/configuration.md](docs/configuration.md) |
| Egress through a host proxy (`airlock egress proxy`), and plain HTTP through the proxy (git, gh, gt, kubectl without a credential in the box) | [docs/egress-proxy.md](docs/egress-proxy.md) |
| Scratch files (`$AIRLOCK_TMP`) and pasting images into a box (`airlock paste`) | [docs/scratch-and-pastes.md](docs/scratch-and-pastes.md) |
| Installing and updating, signing in (`airlock login`), telemetry, statusline | [docs/install.md](docs/install.md) |
| Running boxes as a dedicated user, and installing from a bundle | [docs/dedicated-user.md](docs/dedicated-user.md) |
| Agent users with their own sessions (`sudo make install-agents`) | [docs/agents.md](docs/agents.md) |
| Boxes under gVisor (`AIRLOCK_RUNTIME=runsc`), installing and updating runsc, the runtime benchmark | [docs/gvisor.md](docs/gvisor.md) |
| Images, offline config validators, corporate CA certs | [docs/images.md](docs/images.md) |
| Security model, known limitations, host hardening | [docs/security-model.md](docs/security-model.md) |
| Reporting a vulnerability | [SECURITY.md](SECURITY.md) |

## Development

```sh
make bootstrap   # vendor the pinned shellcheck (sha256) + bats (commit) into .tooling/; re-run to re-verify
make hooks       # install the git hooks (lint + tests, and no site details: see below)
make lint        # shellcheck the launcher, firewall and helper scripts (+ zsh -n on the integration)
make test        # run the bats suite against both engines (podman + docker)
make check       # lint + test (the pre-commit hook runs a lighter set: see hooks/pre-commit)
make image-smoke # prove the dev image's init and validators (offline; needs a built :dev)
make doctor      # live containment test on this host
```

This repository is public. Keep site details out of it, commit messages included: names of
people and hosts, domains, addresses, anything from one site's config. Use stand-ins (`alice`,
`example.org`, `10.0.0.10`). `scripts/private-names-check` (run by the hooks and a test) checks
against your own list of patterns, kept outside the repo: one regex per line in
`~/.config/claude-airlock/private-names`, or the file `AIRLOCK_PRIVATE_NAMES` or
`git config airlock.privateNames` names. Before publishing, run it over what you're about to
push: `scripts/private-names-check --range origin/main..main`.

`make help` lists every target. The launcher and the in-box firewall are Bash on purpose: they
compose the engine, `pass`, `jq` and `iptables`. Keep them shellcheck-clean; the bats suite drives
the real launcher with a stubbed engine.

`make lint` and `make test` prefer a system shellcheck and bats over `.tooling/`. That
directory is gitignored and inside a checkout a box can write, so re-run `make bootstrap`
with no box open on the checkout to re-verify it (see [SECURITY.md](SECURITY.md)).

## License

Copyright (C) 2026 Appletalk.

Licensed under the **GNU Affero General Public License v3.0 or later**; see
[LICENSE](LICENSE). If you run a modified version of this as a network service, the AGPL
requires you to offer its source to the users of that service.
