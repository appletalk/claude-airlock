# Shared by agents.bats and agents-checks.bats (split so each stays under the per-file test
# timeout): the test site, setup, and the stubs and queue helpers both halves use.

# site_file <agent size> <web size> <guard size>: the test site (sizes as the site file has them)
site_file() {
    cat > "$E/agents.conf" <<EOF
operator alice
command  agent
agent    agent        uid 1100 subuid 1100000 home $1
web      agent-web    uid 1101 subuid 1200000 home $2
guard    agent-guard  uid 1102 subuid 1300000 home $3
internal-name example.com
EOF
}
# env_set <KEY> <value>: change one name in the operator command's agents.env
env_set() { sed -i "s#^$1=.*#$1=$2#" "$AIRLOCK_AGENTS_ENV"; }

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; export REPO
    T="$BATS_TEST_TMPDIR"
    export AIRLOCK_AGENTS_ROOT="$T/root" LOG="$T/calls" AIRLOCK_AGENTS_SYSTEMD_VERSION=258
    R="$AIRLOCK_AGENTS_ROOT"
    # The site file and each user's claude-airlock config, where apply reads them (under the root).
    E="$R/etc/claude-airlock/agents"; mkdir -p "$E"
    site_file 1G 1G 1G
    for u in agent agent-web agent-guard; do "$REPO/agents/airlock-agents-apply" --user-conf "$u" > "$E/$u.conf"; done
    # The operator command's names, as apply renders them (its inbox and queue under the test dir).
    export AIRLOCK_AGENTS_ENV="$T/agents.env"
    "$REPO/agents/airlock-agents-apply" --env > "$AIRLOCK_AGENTS_ENV"
    # Each user's default claude-airlock config (what install writes on the first run).
    UC="$T/userconf"; mkdir -p "$UC"
    for u in agent agent-web agent-guard; do "$REPO/agents/airlock-agents-apply" --user-conf "$u" > "$UC/$u.conf"; done
    mkdir -p "$R/home/alice" "$R/home/agent" "$R/home/agent-web" "$R/home/agent-guard" "$R/etc" "$R/var/lib/systemd/linger" "$T/bin"
    chmod 755 "$R/home/alice"
    : > "$R/etc/subuid"; : > "$R/etc/subgid"; : > "$LOG"
    printf 'alice:100000:65536\n' > "$R/etc/subuid"; cp "$R/etc/subuid" "$R/etc/subgid"
    : > "$T/passwd"; : > "$T/group"
    export PASSWD="$T/passwd" GROUP="$T/group"
    # getent answers from the fake passwd/group files; alice (1000) always exists.
    cat > "$T/bin/getent" <<'S'
#!/bin/bash
db=$1 key=${2:-}; f=$PASSWD; [ "$db" = group ] && f=$GROUP
{ [ "$db" = group ] && echo "alice:x:1000:" || echo "alice:x:1000:1000::/home/alice:/bin/zsh"; cat "$f"; } \
    | awk -F: -v k="$key" 'k == "" || $1 == k || $3 == k { print; found = 1 } END { exit !found }'
S
    chmod +x "$T/bin/getent"
    # Every file apply renders for this site (the tests read them here; the operator's uid from getent).
    RENDER="$T/render"; PATH="$T/bin:$PATH" "$REPO/agents/airlock-agents-apply" --render "$RENDER" >/dev/null
    cat > "$T/bin/useradd" <<'S'
#!/bin/bash
echo "useradd $*" >> "$LOG"; n=$2; u="${*: -1}"; echo "$u:x:$n:$n::/home/$u:/bin/bash" >> "$PASSWD"
S
    cat > "$T/bin/groupadd" <<'S'
#!/bin/bash
echo "groupadd $*" >> "$LOG"; echo "$3:x:$2:" >> "$GROUP"
S
    # id -nG <user>: AGENT_GROUPS for agent, AGENT_WEB_GROUPS for agent-web, else the user's own.
    cat > "$T/bin/id" <<'S'
#!/bin/bash
case "$1" in
    -u) echo 0 ;;
    -nG) case "$2" in agent) echo "${AGENT_GROUPS:-agent}" ;; agent-web) echo "${AGENT_WEB_GROUPS:-agent-web}" ;; *) echo "$2" ;; esac ;;
    *) echo "uid=($1)" ;;
esac
S
    cat > "$T/bin/passwd" <<'S'
#!/bin/bash
echo "passwd $*" >> "$LOG"
[ "$1" = -S ] && echo "$2 ${PASSWD_STATE:-P}"
exit 0
S
    # getfacl -cpnE <path>: the named entries a test wrote for that path ($ACLS/<path, / as _>).
    export ACLS="$T/acls"; mkdir -p "$ACLS"
    cat > "$T/bin/getfacl" <<'S'
#!/bin/bash
f="$ACLS/$(printf '%s' "${*: -1}" | tr / _)"; [ -f "$f" ] && cat "$f"; exit 0
S
    # stat -c <fmt> <path>: for paths with a sidecar in $STATS (owner:group:mode as numbers),
    # that answer for %u:%g:%a (a test can't chown to root or agent); otherwise the real stat.
    export STATS="$T/stats"; mkdir -p "$STATS"
    cat > "$T/bin/stat" <<'S'
#!/bin/bash
f="$STATS/$(printf '%s' "${*: -1}" | tr / _)"
if [ "$1 $2" = "-c %u:%g:%a" ] && [ -f "$f" ]; then cat "$f"; else exec /usr/bin/stat "$@"; fi
S
    # systemd-tmpfiles --create /etc/tmpfiles.d/<f>: log it, and make the d/D dirs of the rendered
    # file under the fake root with their modes (owners and ACLs can't be set in a test).
    cat > "$T/bin/systemd-tmpfiles" <<'S'
#!/bin/bash
echo "systemd-tmpfiles $*" >> "$LOG"
awk '$1 == "d" || $1 == "D" { print $2, $3 }' "$AIRLOCK_AGENTS_ROOT$2" | while read -r p m; do
    mkdir -p "$AIRLOCK_AGENTS_ROOT$p"; chmod "$m" "$AIRLOCK_AGENTS_ROOT$p"
done
S
    cat > "$T/bin/mountpoint" <<'S'
#!/bin/bash
[ -n "${MOUNTED:-}" ]
S
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/crun"                  # installed (the agents' box runtime)
    for c in systemctl loginctl mkfs.xfs chown nft systemd-sysusers; do
        printf '#!/bin/bash\necho "%s $*" >> "$LOG"\n' "$c" > "$T/bin/$c"
    done
    # Read-only queries are not actions: systemctl is-enabled/is-active and nft list answer
    # (NFT_LOADED: the agents' table is loaded and its unit enabled) without a log line.
    cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
case "$1" in is-enabled|is-active) [ -n "${NFT_LOADED:-}" ]; exit ;; esac
echo "systemctl $*" >> "$LOG"
S
    cat > "$T/bin/nft" <<'S'
#!/bin/bash
# nft list: the live table, here the installed file (NFT_LOADED) or nothing loaded
[ "$1" = -n ] && shift
if [ "$1 ${2:-}" = "list ruleset" ]; then cat "${NFT_RULESET:-/dev/null}"; exit; fi
if [ "$1" = list ]; then [ -n "${NFT_LOADED:-}" ] && cat "${NFT_LIVE:-$AIRLOCK_AGENTS_ROOT/etc/airlock-agents.nft}"; exit; fi
echo "nft $*" >> "$LOG"
S
    # setpriv: record the identity, run the command (as the test user).
    cat > "$T/bin/setpriv" <<'S'
#!/bin/bash
ids=(); while [[ "$1" == --* ]]; do ids+=("$1"); shift; done
echo "setpriv ${ids[*]} $*" >> "$LOG"; exec "$@"
S
    # install: owners can't be set in a test (no agent user); drop -o/-g, keep the rest.
    cat > "$T/bin/install" <<'S'
#!/bin/bash
args=(); while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
echo "install ${args[*]}" >> "$LOG"; exec /usr/bin/install "${args[@]}"
S
    chmod +x "$T"/bin/*
    export PATH="$T/bin:$PATH"
    mkdir -p "$R/usr/local/lib/airlock-agents/bin"; ln -sf "$T/bin/install" "$R/usr/local/lib/airlock-agents/bin/install"
    printf '#!/bin/bash\necho "nodump-refresh $*" >> "$LOG"\n' > "$R/usr/local/lib/airlock-agents/nodump-refresh"; chmod +x "$R/usr/local/lib/airlock-agents/nodump-refresh"
    P="$REPO/agents/airlock-agents-apply"
}

op_stubs() {
    # machinectl: log the call; for octl's /bin/sh wrapper, answer like the remote side
    # would (REMOTE_OUT, a CR, then the status marker; REMOTE_RC sets it).
    # orun's calls run for real: the remote /bin/sh script, with systemd-run a stub that runs
    # the command after "--" (so the status and marker handling are what's under test).
    cat > "$T/bin/machinectl" <<'S'
#!/bin/bash
echo "machinectl $*" >> "$LOG"
# orun: the remote shell is agent's execute-only copy of sh ($ND/sh, here bash), and the script
# calls "$nd/systemd-run" (here the stub below): run it for real
if [[ "$4" == */sh && "$5" == -c && "$6" == *'/systemd-run" --user --wait --pipe'* ]]; then
    exec "$4" -c "$6" "${@:7}"
fi
# a unit's NeedDaemonReload: UNREAD names the managers (user@) that haven't read their changed units
case "$*" in *"show -p NeedDaemonReload"*)
    r=no; for a; do case "$a" in *@) case " ${UNREAD:-} " in *" ${a%@} "*) r=yes ;; esac ;; esac; done
    printf '%s\r\nagent-rc=0\r\n' "$r"; exit 0 ;; esac
case "$*" in *"agent-rc="*) printf '%s\r\nagent-rc=%s\r\n' "${REMOTE_OUT:-remote output}" "${REMOTE_RC:-0}" ;; esac
exit 0
S
    cat > "$T/bin/systemd-run" <<'S'
#!/bin/bash
while [ "$1" != -- ]; do shift; done; shift
exec "$@"
S
    chmod +x "$T/bin/systemd-run"
    chmod +x "$T/bin/machinectl"
    # agent's execute-only copies, as stubs: sh is bash, systemd-run the stub above
    export AGENTS_NODUMP_DIR="$T/nd"; mkdir -p "$T/nd"
    ln -sf /bin/bash "$T/nd/sh"; ln -sf "$T/bin/systemd-run" "$T/nd/systemd-run"; ln -sf /bin/true "$T/nd/systemctl"
    for b in sh systemd-run systemctl; do echo 0:0:711 > "$STATS/$(printf '%s' "$T/nd/$b" | tr / _)"; done   # root's, 0711
    O="$REPO/agents/operator"
}

# The fake state a provisioned host would show for the queue and the inbox: owner, group and
# mode (stat sidecars) and named ACL entries (getfacl sidecars), read from the repo's
# tmpfiles.d files, so provision only says ok if those files and its own table agree.
fake_queue_state() {
    python3 -I - "$RENDER/etc/tmpfiles.d/airlock-agents-queue.conf" "$RENDER/etc/tmpfiles.d/airlock-agents-inbox.conf" "$R" "$STATS" "$ACLS" <<'PY'
import os, sys
web, inbox, root, stats, acls = sys.argv[1:]
ids = {"root": "0", "alice": "1000", "": ""}
modes = {}
def side(d, p, text):
    with open(os.path.join(d, (root + p).replace("/", "_")), "w") as f: f.write(text)
for conf in (web, inbox):
    for line in open(conf):
        f = line.split()
        if not f or f[0].startswith("#"): continue
        if f[0] in ("d", "D"):
            os.makedirs(root + f[1], exist_ok=True)
            u, g = (ids.get(x, x) for x in (f[3], f[4]))
            side(stats, f[1], f"{u}:{g}:{int(f[2], 8):o}\n")
            modes[f[1]] = int(f[2], 8)
        elif f[0] == "a":
            out = []
            for e in f[6].split(","):
                d = e.startswith("d:"); e = e[2:] if d else e
                t, who, perm = e.split(":")
                out.append(("default:" if d else "") + {"u": "user", "g": "group", "m": "mask"}[t] + ":" + ids.get(who, who) + ":" + perm)
            # what tmpfiles adds to a default ACL (assumed; tests/agent-web-host.sh checks it on
            # the host): group and other from the dir's own bits unless given
            if any(o.startswith("default:") for o in out):
                m = modes[f[1]]
                rwx = lambda b: "".join(c if b & v else "-" for c, v in (("r", 4), ("w", 2), ("x", 1)))
                if not any(o.startswith("default:group::") for o in out): out.append("default:group::" + rwx(m >> 3 & 7))
                out.append("default:other::" + rwx(m & 7))
            side(acls, f[1], "\n".join(out) + "\n")
PY
    # The rendered files in place, as an apply leaves them.
    cp -a "$RENDER/." "$R/"
    # pastes/ is alice:agent 2750 and the provisioned users exist, as on the host.
    printf 'agent:x:1100:1100::/home/agent:/bin/bash\nagent-web:x:1101:1101::/home/agent-web:/bin/bash\nagent-guard:x:1102:1102::/home/agent-guard:/bin/bash\n' > "$PASSWD"
    printf 'agent:x:1100:\nagent-web:x:1101:\nagent-guard:x:1102:\n' > "$GROUP"
}

web_queue() {  # a queue alice can use, with the real lib/ (web.py)
    export AGENTS_WEB_QUEUE="$T/q"; Q="$AGENTS_WEB_QUEUE"; env_set AGENTS_QUEUE "$Q"
    for d in requests held decisions answers quarantine log/agent-web; do mkdir -p "$Q/$d"; done
    ln -s "$RENDER/srv/agent-web/lib" "$Q/lib"
    ID=20261021T120000Z-a1b2c3
}
req() {  # req <id> <question>
    printf '{"id": "%s", "question": "%s", "why": "w", "asked_by": "agent", "created": "2026-10-21T12:00:00Z"}' "$1" "$2" > "$Q/requests/$1.json"
}
