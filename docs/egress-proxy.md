# Egress through a host proxy: `airlock egress proxy`

The third egress posture, beside `minimal` and `dev`, and the recommended one with
[airlock-envoy](https://github.com/appletalk/airlock-envoy) as the proxy
([setup.md](setup.md), level 2). The box gets **no network at all**. Its only way out is one
host proxy's Unix socket, and the proxy decides what is reachable (and can log every
connection).

## Use it

For one project:

```
airlock egress proxy /run/airlock-envoy/alice/main.sock   # this project
airlock egress show                                       # posture, socket, and its check
airlock egress minimal                                    # back to the in-box firewall
```

Or as the default for every project, in the host config:

```
AIRLOCK_EGRESS_MODE=proxy
AIRLOCK_EGRESS_PROXY=/run/airlock-envoy/alice/main.sock
```

A project that sets another posture is named at each launch, so a box running outside the
proxy is never silent.

The socket must pass the [socket rule](configuration.md#the-socket-rule). Either the proxy's
service account owns it and grants your uid on it (an ACL; the box connects as you, under
Docker as uid 1000), or the proxy hands you the socket itself: yours alone (0600, no ACL) in a
directory only root writes. Boxes under gVisor need the second form, since gVisor ignores ACLs.

This posture is also what lets boxes run under gVisor (`AIRLOCK_RUNTIME=runsc`, opt-in), a
user-space kernel between the box and the host's: [gvisor.md](gvisor.md).

[airlock-envoy](https://github.com/appletalk/airlock-envoy) is one such proxy: Envoy behind
a systemd socket unit, an allowlist per listener, and an audit log of every connection.
Anything that speaks HTTP `CONNECT` on a socket that passes the rule works too. Install
order is in [setup.md](setup.md).

## How it works

- The box starts with `--network none`: loopback and nothing else, no route, no resolver.
- The proxy socket is mounted at its real path. The entrypoint bridges it to
  `127.0.0.1:3128` and points `HTTPS_PROXY` and `HTTP_PROXY` there.
- Sockets you granted with `airlock socket add` stay mounted too. They bypass the proxy, so
  each launch and `airlock egress show` name them.

Everything in the box has to go through the proxy, so tools that ignore the proxy
variables fail rather than leak. The box has no DNS, and SSH remotes or raw TCP have no
route. An image without the proxy bridge is refused with a message to rebuild it.

## Guarantees

- **The network namespace enforces it, not the proxy variables.** A box that unsets
  `HTTPS_PROXY`, kills the bridge or starts its own relay gains nothing: there is still no
  route out except the sockets mounted into it. The entrypoint also refuses to start Claude
  if it finds any interface besides loopback.
- **It fails closed.** If the socket is missing, or fails the socket rule at launch, the
  box does not start. It never falls back to a network. A posture the launcher does not
  recognise (`AIRLOCK_EGRESS_MODE=Proxy`, say) refuses the launch too, rather than being
  read as `minimal`.
- **The box cannot change it.** The posture lives in the host state dir, and there is no
  `.airlock/config` key for it.
- **One policy: the proxy's.** Egress groups, `egress =` lines and `AIRLOCK_EXTRA_EGRESS`
  do not apply while it is set. A launch says so if any are present, and `airlock egress
  add|rm` are refused. An `egress =` entry that is malformed or points at the host still
  stops the launch, as in every posture. To widen what a box can reach, widen the proxy's
  allowlist, or give the project a socket for a different listener.
- **Secrets cannot steer it.** `airlock secret` refuses `AIRLOCK_*` and `*_PROXY` keys,
  and a launch skips any already stored. That includes a corporate `HTTPS_PROXY` for a
  networked project: set such a proxy in the host config's `AIRLOCK_EXTRA_EGRESS` and the
  tool's own config instead, or use this posture with that proxy behind the socket.
- **No firewall capabilities.** With no network to filter, the box also drops `NET_ADMIN`
  and `NET_RAW`.

## Plain HTTP through the proxy

A proxy can serve some hosts by **plain HTTP**: the box sends `http://<host>/...`, and the
proxy checks the request, adds the credential and does the TLS (airlock-envoy's `http`
lines). This is how a box uses git, gh, gt and kubectl without holding a credential.

If the proxy writes a client manifest next to its socket (`<name>.clients` beside
`<name>.sock`; airlock-envoy does), each launch points the box's clients at those hosts.

### git

In the box's own `~/.gitconfig`, remotes on each git host (rules `git`, `git-read`,
`forgejo` or `any`) are rewritten to `http://<host>/`. These forms are rewritten:

- `https://<host>/`, `https://<host>:443/`
- `git@<host>:`, `<host>:`
- `ssh://git@<host>/`, `ssh://git@<host>:22/`, `ssh://<host>/`, `git+ssh://git@<host>/`
- `git://<host>/`
- `ssh://git@<host>:PORT/` for each port in `AIRLOCK_GIT_SSH_PORTS` (host config, e.g.
  `AIRLOCK_GIT_SSH_PORTS=2222`)

The repo's own config, which your host git also reads, keeps its ssh or https URLs.

Not rewritten, because git matches the prefix exactly, so these fail with no route out:

- a host in another case (`git@GitHub.com:`);
- a user in an https URL (`https://user@<host>/`);
- another ssh user;
- an `~/.ssh/config` alias;
- other names of the host (`www.`).

These rewrites win over a repo's own `insteadOf` for the same host, so such a repo also
goes through the proxy, with the proxy's identity.

### gh

If `api.github.com` is one of the hosts and the proxy has a credential for it, a read-only
box gh config (`GH_CONFIG_DIR=/etc/airlock-box/gh`) sends gh's requests over the proxy
socket itself (`http_unix_socket`), with a placeholder `GH_TOKEN` the proxy replaces.

- Without a credential gh is not set up (GitHub refuses the placeholder, and gh will not
  run without a token).
- Under rules other than `github-api` (say `github-issues`), the launch says which writes
  will get 403.
- gh's telemetry and update checks are off.
- gh reaches only `api.github.com` this way. Uploads and other GitHub hosts are refused by
  the proxy.
- If the proxy scopes the host to some repos (airlock-envoy's `repos`), it refuses GraphQL,
  which most `gh pr` and `gh issue` commands use. The manifest doesn't say which hosts are
  scoped, so the box's CLAUDE.md section for GitHub and git hosts says what a 403 for another
  repo or for `/graphql` means, and gives the `gh api` (REST) forms for PRs, issues, comments
  and checks.

### gt

For the Forgejo host (rules `forgejo`) the proxy has a credential for, the box's `gt` (the Gitea
CLI) is set up from the environment, the way `gh` is: `GITEA_CLI_HOST=http://<host>`,
`GITEA_INSTANCE_SSH_HOST=<host>` and `GITEA_TOKEN`, a placeholder the proxy replaces with the
bot's. No config file is written. gt matches the repo's (rewritten) remote to that instance.

- gt takes one instance from the environment, so with several Forgejo hosts it gets the first;
  the launch says so, and the box's CLAUDE.md says gt isn't set up for the others.
- A `GITEA_TOKEN` secret wins over the placeholder, and the launch names it: it puts a real
  token in the box, which the proxy otherwise keeps out. A `GITEA_CLI_HOST`,
  `GITEA_INSTANCE_URL` or `GITEA_INSTANCE_SSH_HOST` secret is kept too (and named): the launcher
  then sets no gt host, and the box's CLAUDE.md says gt isn't set up for the proxy host.
- Your own gt config is never mounted (`.config/gitea-cli` is on the deny list, as is
  `.config/tea`).

`fj` (forgejo-cli) is in the image too, for its `--help`: it gets no login (it reads only its own
key file, `~/.local/share/forgejo-cli/keys.json`, which the box doesn't have and the mount deny
list keeps out), so it can't reach the Forgejo host.

### kubectl

For each Kubernetes API server (rules `kubernetes-read`) the proxy has a credential for,
the box gets a read-only kubeconfig (`KUBECONFIG=/etc/airlock-box/kube/config`) with
`server: http://<host>` and no user or token. kubectl goes through the proxy variables and
the proxy adds the token. There is one context per server; the first is current.

- A `KUBECONFIG` secret takes its place (the launch says so).
- When the proxy's token has expired, kubectl reports "the server has asked for the client
  to provide credentials". Renew it on the host.

### curl and the rest

Use `http://<host>/` URLs. The proxy variables already point there.

### Tokens in the box anyway

While the proxy holds any credential, the launch names every secret that looks like a
GitHub token, by key (`GH_TOKEN`, `GITHUB_*_TOKEN`, `*_PAT`, ...) or by value (`ghp_`,
`github_pat_`, ...), never printing it. It warns and launches; remove them with `airlock
secret rm`. A `GH_TOKEN` secret also takes the placeholder's place.

### The box's CLAUDE.md

The box CLAUDE.md ([configuration.md](configuration.md#the-boxs-claudemd)) gets a section listing these hosts: how to reach each
(`http://`, never `https://`), what its rules allow and refuse, and which client is set up
for it. So boxed Claude neither tries `https://` nor guesses at the limits. It is written
each launch from the manifest. With no hosts (or no usable manifest), there is no section.

### Per session, and which images

Each session gets its own copy of the git and gh config, removed when it ends, so a later
launch in another posture never changes what a running box's git does. If the launcher is
killed while its box runs on, the next launch sweeps that copy: the box keeps its git
config but its gh config empties, so gh fails closed (no network) until the box is
relaunched.

The clients (git, gh, gt, kubectl) are in `:dev` (gh, gt and kubectl in their
[groups](images.md#optional-groups)) and the images built on it. A `:base` box gets the
same config files but has no client to read them.

### The manifest is checked

`airlock egress show` lists the hosts. The manifest ends up in git config, so it is used
only if:

- it is owned by root, writable only by root, and in a root-owned directory;
- it is at most 64 KiB;
- every line is `<host> <port> <rules> yes|no`, with a valid lowercase host name or IPv4
  address.

Otherwise the launch says why and goes on with no client set up. No manifest, nothing
changes.

### The proxy's interception CA

When a listener intercepts the Anthropic tunnel (airlock-envoy's `intercept` line), the proxy
publishes its CA as `<listener>.ca.crt` beside the socket (`work.sock` -> `work.ca.crt`). The
launcher then mounts it read-only at `/etc/airlock-box/proxy-ca.crt` and sets
`NODE_EXTRA_CA_CERTS` to it, so the box's Claude Code trusts the proxy for those hosts. Only
Node-based programs read that variable: curl, git and Python in the box don't trust the CA. The
box's CLAUDE.md gets a short section saying its Anthropic requests are inspected and that a 400
starting `airlock-envoy:` is policy. `airlock egress show` names the CA, why it isn't used, or
that it waits on a socket the launch refuses.

The CA decides what the box's Claude accepts, so it is held to the manifest's rules and is used
only if:

- it is a regular file (not a symlink), owned by root and writable only by root, in a
  root-owned directory only root may write;
- it is at most 64 KiB;
- it is shaped as PEM certificates and nothing else (the shape is checked, not the base64 or
  the certificate itself): one or more `BEGIN`/`END CERTIFICATE` blocks, each with base64
  lines, and no keys, comments, blank lines or other bytes (Unix line ends).

Otherwise the launch says why and goes on without it (the box then fails TLS to Anthropic
through that listener, which is the safe way to fail). While a CA is published, a project
secret named `NODE_EXTRA_CA_CERTS` is ignored, with a note; without one, it applies.
No file, nothing changes.

To make that fail closed, set `AIRLOCK_REQUIRE_INTERCEPT=1` in the config (or the launching
environment). A launch is then refused, with the reason, when the box's posture isn't a proxy or
its socket has no usable CA beside it: a project moved to a listener that doesn't intercept, a
CA that failed to publish. The proxy side has its own check (airlock-envoy's
`intercept-required` site line); this one catches what the site file can't see, the socket a
project's boxes actually use.

To let a project start only where its requests to the model are recorded, name it in
`AIRLOCK_REQUIRE_RECORD`: absolute paths separated by colons (each covers what is below it, and
a workspace above it), or `all`. A path that doesn't exist is read as `all`, with a message, so a
typo can't leave a project unrecorded. `airlock egress show` says whether it is required and met. A launch is refused unless the box goes out through a listener whose client manifest says
`# record: on` (airlock-envoy's `record`), and has no other granted socket.
