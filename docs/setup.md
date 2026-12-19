# Setup

Install in levels. **Level 2, airlock-envoy, is the recommended setup**; level 1 alone is the
quick start. The levels above it add agents.

**One command per repo, for installing and for every update after:** in airlock-envoy
`make install`, then here `make install`. Run both **from clones no airlock box mounts**: their
root steps install code from the clone, so a box that could write it could change what root
runs. Here `make install` checks the clone has no local changes before its first sudo and stops
if it has. Each says what its next step does and asks
`[Y/n/q]` (n skips that step, q stops); `make install YES=1` runs every step without asking. A
step that is already current says so. Here the steps are: the launcher and images (level 1),
the agents toolkit and its apply (level 3, where agents are set up, or if you choose to set
them up), the audit store's binaries (with `audit on`), the agents' own update and reload, and
`airlock-audit check`. gVisor's runsc is the exception: with agents set up, an install only
reports a waiting update, and `sudo update-runsc` applies it once the boxes are stopped
([gvisor.md](gvisor.md#install-and-update)). The per-level targets below still work alone.

| Level | You get | Install |
|---|---|---|
| 1. claude-airlock | Claude in a sandboxed container, with a firewall | `make install-airlock` |
| 2. airlock-envoy (recommended) | boxes with no network except a proxy you control; credentials kept outside the box | airlock-envoy's install |
| 3. Agent users | the agent in its own Unix account, with sessions you attach to | `sudo make install-agents` |
| 4. Web research | a separate user researches the web for the agent; answers are checked first | the same install, answering yes |

With every level installed, it looks like this. The two projects bring the code; two root-owned
files in `/etc`, which you keep in your config repo, say which users exist and what each
listener may reach:

![claude-airlock and airlock-envoy are each installed with make install; your configuration (site.conf, agents.conf, one box config per agent user) says who exists and who may reach what. You and the four agent users, claude, claude-web, claude-guard and claude-audit, each get their own airlock-envoy listeners.](installed.svg)

## Before any level: the host's own Claude

The boxes are only as safe as the Claude you run directly on the host, which runs as you and
outside every boundary. Lock it down once, as root:

```
sudo install -D -m 0644 config/host-managed-settings.json /etc/claude-code/managed-settings.json
```

If that file already exists, merge these keys into it instead. They do five things:

- **No Remote Control on the host** (`disableRemoteControl`). Claude's cross-session messaging
  runs over Remote Control and links every session on your account, so without this a session in
  a box (or an agent user's session) can list your host session and send it messages.
- **No messages from other sessions** (`crossSessionInbound: refuse`), for the same reason.
- **Approval before a message to another machine** (`isolatePeerMachines`): should Remote Control
  come back on, the host's Claude still asks you before it messages a session elsewhere.
- **No artifacts or cloud triggers** (the `deny` list): they are account-level state any session
  on the account can read or start. The list also keeps Claude's file tools off the login file
  (`~/.claude/.credentials.json`), which Claude Code reads itself.
- **No claude.ai connectors** (`ENABLE_CLAUDEAI_MCP_SERVERS=false`): the account's connectors
  stay out of the host session, as they do in every box.

Your boxes and most agent sessions can still use Remote Control; the host session can't.

One habit matters as much: **never run an interpreter or build tool on the host with its working
directory in a checkout a box or an agent user can write** (`python3 -`, `node`, `make`, `npx`,
`direnv`). Python puts the current directory first on its import path, so a `json.py` committed
there runs as you. Run them from elsewhere and pass paths, or use `python3 -I`. A host Claude
working in such a checkout should follow the same rule.

## 1. claude-airlock

```
sudo install -d -m 0755 /etc/claude-airlock
echo all | sudo tee /etc/claude-airlock/groups   # or the groups you use; without it, :dev is core only
make install-airlock
```

The groups file picks which [optional groups](images.md#optional-groups) `:dev` carries;
without it, `:dev` is core only. The install finishes by running `airlock doctor`, which
checks the sandbox really works, and an offline smoke test of the dev image's tools. Run it
again to update. Details are in the README.

## 2. airlock-envoy

Follow airlock-envoy's README. In short, in its clone:

```
make install
```

Then add a listener for yourself in `/etc/airlock-envoy/site.conf`, run
`sudo airlock-envoy-apply`, and point a project at it with
`airlock egress proxy /run/airlock-envoy/<you>/<listener>.sock`.

## Optional, with level 2: boxes under gVisor

gVisor puts a user-space kernel between a box and the host's kernel, so a kernel bug behind a
syscall the box makes no longer reaches the host's kernel directly: an escape has to get through
gVisor first. It needs rootless Podman and the proxy posture of level 2, and
costs some speed. Install runsc root-owned (like `make install`, from a clone no box mounts),
then turn it on in the host config (`~/.config/claude-airlock/config`):

```
sudo bin/update-runsc
echo AIRLOCK_RUNTIME=runsc >> ~/.config/claude-airlock/config
airlock doctor
```

The doctor starts a throwaway box under gVisor and checks it really is one. The setting applies
to every box of this account, and a box whose requirements aren't met is refused, never started
on the engine's own runtime instead: a project still on a firewall posture (`minimal`, `dev`) no
longer launches. Make the proxy the default too (`AIRLOCK_EGRESS_MODE=proxy` and
`AIRLOCK_EGRESS_PROXY=<socket>` in the same file), or move each project with `airlock egress
proxy`. Nothing updates runsc for you at this level: run `sudo bin/update-runsc --check` now and
then (exit 10: an update is waiting). What it
requires, what changes for a box (no per-box memory or process limit; another account's files
reach it only as copies) and updating runsc: [gvisor.md](gvisor.md).

## 3 and 4. Agent users and web research

See [agents.md](agents.md). This install also puts gVisor's runsc in `/usr/local/bin` (`runsc on`
in `agents.conf`, the default; `runsc off` skips it). An agent's boxes run under it only where
its config sets `AIRLOCK_RUNTIME=runsc`.
