# gVisor (runsc)

Status: **installed, not used yet.** Boxes run under crun today. gVisor puts a user-space kernel
between the box and the host's: a kernel bug the box can reach stops being a host escape. Before
any box runs under it, each host gets a benchmark, because the cost depends on the host and on
the work (see below). The launcher option comes after that.

gVisor needs the proxy egress posture (`airlock egress proxy`, or an agent user): its network
stack has no iptables, so the firewall posture can't come up under it.

## Install and update

`bin/update-runsc` installs runsc from upstream into `/usr/local/bin`, root-owned (the boxes'
runtime must not be writable by the users who run them). It tracks the latest release, installs
only runsc, its containerd shim and gVisor's `gvisor-bin/` helpers (anything else in the
download is refused or left out), and logs every change to `/var/log/update-runsc.log`.

```sh
sudo bin/update-runsc            # install, update to the latest signed release, or repair
sudo bin/update-runsc --check    # exit 10 when an update (or a repair) is waiting
sudo bin/update-runsc --first    # install when there is none, else only --check
sudo bin/update-runsc --unsigned # the bucket's latest tarball, on its checksum alone
```

**Signed, the default.** The only signature upstream publishes is on its apt repository, so the
release is taken through that chain, without apt (needs `gpg`, and `dpkg-deb` or `bsdtar`):

1. The suite's `InRelease` must carry exactly one good signature, by the pinned key (its
   fingerprint is in the script; the key is fetched from gvisor.dev once, must be that key and
   no other, and is kept in `/var/lib/claude-airlock/gvisor-archive-key.asc`). A revoked,
   expired or bad signature stops the run. The signed text must be the `release` suite's index,
   with a date that is not in the future.
2. The signed text names the package index's sha256; the index names the package's (one
   `runsc` entry, no more).
3. runsc, the shim and the helpers are taken from the package's `/usr/bin`. Nothing else in it
   is used and none of its scripts run.
4. The unpacked runsc must report the release the signed index named.

Two suites are read: `release` names the latest release, and the suite of that release's date
(`dists/<date>`) follows the date's point releases (`<date>.1` and up, where fixes land between
the weekly releases). When the date suite names a newer build of the same date, that one is
taken; it has to verify exactly like the first. A date suite the server says is not there is not
an error (upstream promises no apt path to a particular point release); the run says so and goes
by the release suite. So a server can hold a point release back by withholding it: that line,
and the unverified note below, are the only signs. A transfer that fails is a stop.

An index older than the last one seen, or a release older than the recorded one (whether or
not the installed files still match the record), stops the run:
the repository's index carries no expiry, so a replayed one would otherwise bring back a release
with known holes. Before trusting a change to the pinned fingerprint, compare it with
`gpg --show-keys` on the key from a second source.

**Unsigned, on request.** `--unsigned` takes the tarball from the release bucket and checks it
against the bucket's sha512: that shows the download is intact, not who published it. It is for
a build the signed repository does not have. A run notes when the bucket's latest tarball is not the
signed release's. That note is the bucket's word, unsigned like the tarball: look at upstream's
release list before acting on it; it never makes `--check` report something waiting. A copy taken
this way stays until a newer signed release replaces it, as long as its name reads as a release
dated today or earlier; any other name is replaced by the signed release at the next run. A copy
installed before signatures were checked counts as unsigned: the next plain run replaces it with
the verified package of the same release.

It never runs the installed binaries as root. What is installed is known from its record
(`/var/lib/claude-airlock/update-runsc.state`: the package's or tarball's checksum, whether it
was signed, the release and each file's sha256); a file that no longer matches the record, or that anyone but root can write,
counts as not installed, and the next run reinstalls it. The downloaded runsc is asked its
version as `nobody`, not as root.

It refuses while gVisor boxes are running (checked before the download and again before any
file is replaced; a box is any process running one of the installed files, whatever gVisor
names its processes, also one whose file an update since replaced; if root can't read the
processes, it stops): a box keeps the old binary open and works on, but its stop and cleanup would
run the new one against state the old one made. Stop them first (the agents' sessions:
`<command> stop`, and `<command> web stop` with web research), or pass `--force`. Boxes that
are created but stopped aren't seen; remove them before an update. `--check` changes nothing; a
changing run takes a lock, so only one runs at a time.

With agent users, `make install-agents` runs `update-runsc --first` (`runsc on`, the default in
`agents.conf`): it installs runsc when there is none, and otherwise only reports a waiting update;
see [agents.md](agents.md#gvisor-runsc).

## The benchmark

Run it on each host as the user whose boxes it is about (an agent user, through its shell):

```sh
make bench-runtime                 # in a checkout
bash ~/.local/share/claude-airlock/current/scripts/bench-runtime.sh    # an installed copy
```

It needs a `:dev` built with the `node`, `python` and `postgres` groups
([images.md](images.md#optional-groups)); without them those workloads read "fail". It
starts boxes the way the launcher starts a proxy-mode box and times the same work under
crun and under each gVisor platform this host can run:

| Variant | When |
|---|---|
| `crun` | always (today's runtime, the baseline) |
| `runsc-systrap` | runsc installed (gVisor's default platform) |
| `runsc-systrap-nodirectfs` | runsc installed (directfs off: slower file metadata, avoids a rootless directfs bug) |
| `runsc-kvm` | `/dev/kvm` usable by this user (never an agent user: their managers open no device nodes but the pseudo-devices and tun) |
| `runsc-ptrace` | WSL (systrap is reported to fail there) |

Every runsc box runs with `ignore-cgroups` (runsc can't set up cgroups under rootless podman
yet, so a box has no per-box memory or process limit of its own; an agent user's slice limits
still hold), `host-uds=open` (the box reaches the proxy through a host Unix socket) and
`network=none` (gVisor's own loopback-only network; its default takes over the network namespace
podman made, which rootless runsc may not enter, and the box is left without even a loopback).

Where `kernel.yama.ptrace_scope` is 2 (only processes with CAP_SYS_PTRACE may attach), systrap
starts only with directfs on: `runsc-systrap-nodirectfs` fails ("initialize systrap: unable to
attach: operation not permitted"), and so would `runsc-ptrace`.

The work: box start-up, a burst of 2000 short processes, git (status, log, clone, gc), a copy
and stat of many small files, node and `claude --version`, a Python venv and compileall, two
bats files and the whole suite once, pgbench, and an idle box's memory. Checks: a request
through the proxy, and a file changed on the host seen in the box. Medians of 5 runs (`--quick`:
one run, no whole suite). Expect up to an hour for every variant; `--quick` takes minutes.

Every variant gets an untimed warm-up box first, so the baseline doesn't carry the cold start.
Results go to `~/.cache/airlock-bench/<time>/`: `facts.txt` (the host) and `summary.tsv`
(medians, and how many times slower than crun) are the ones to keep. A workload that failed, or
never ran because its box died, reads FAIL; `--summarize <results.tsv>` redraws a summary.
