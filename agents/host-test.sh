#!/bin/bash
# The agents' host checks (docs/agents.md): what the toolkit's tests can't run in a box. As root,
# after `airlock-agents-apply --confirm` and `<command> update`, with an attach open for the R1
# probes:
#
#   sudo /usr/local/lib/airlock-agents/host-test.sh
#
# Acts as each user against the real queue and inbox: who may create, list, read and write
# files, delete another's, chmod or move a dir. Each access is a probe that answers ok, denied
# (EACCES/EPERM) or error; an error is always a FAIL, so a broken check never passes as a
# denial. Then the kernel side: nftables drops each user's uid and subuids in the host's
# namespace, each user manager has its own network namespace (loopback only), /tmp and a /proc
# without other users' processes, no cron, its boxes still run there, the home mounts, the units.
# Changes nothing but its own probe files (dot-files, removed at the end; the workers ignore
# dot-files), and re-runs systemd-tmpfiles at the end so a failed chmod or ACL check leaves
# nothing changed. Prints PASS/FAIL per check; exit 1 on any FAIL.
#   AGENTS_PROBE_HOST  an outside address:port to try connecting to (default 1.1.1.1:443)
#   AGENTS_WAN_V4      this site's public IPv4, to check the web user can't reach it back (optional)
#   AGENTS_TEST_RELOAD=1  also reload nftables and check the agents' table survives it
# shellcheck disable=SC2016,SC2015  # sh -c '...' sh args on purpose; pass never fails
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root (sudo $0)" >&2; exit 2; }
for c in python3 setpriv nsenter systemd-run systemd-tmpfiles setfacl getfacl journalctl nft; do
    command -v "$c" >/dev/null || { echo "host-test: $c not found" >&2; exit 2; }
done
# shellcheck source=/dev/null
. "${AIRLOCK_AGENTS_ENV:-/etc/claude-airlock/agents/agents.env}"
A=$AGENTS_AGENT W=$AGENTS_WEB G=$AGENTS_GUARD OP=$AGENTS_OPERATOR CMD=$AGENTS_COMMAND
AU=$AGENTS_AGENT_UID WU=$AGENTS_WEB_UID GU=$AGENTS_GUARD_UID
Q=$AGENTS_QUEUE IN=$AGENTS_INBOX
TAG=".hostcheck-$$"
fails=0 passes=0 opens=0
pass() { passes=$((passes + 1)); echo "PASS $*"; }
fail() { fails=$((fails + 1)); echo "FAIL $*"; }
open_() { opens=$((opens + 1)); echo "OPEN $*"; }   # a known, registered residual that is still there
expect() {  # expect yes|no <what> <command...>: the command must succeed (yes) or fail (no)
    local want=$1 what=$2; shift 2
    if "$@" >/dev/null 2>&1; then got=yes; else got=no; fi
    if [ "$got" = "$want" ]; then pass "$what"; else fail "$what (expected $want, got $got)"; fi
}
as() {  # as <user> <command...>: that user with its own groups, umask 022
    local u=$1; shift
    setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups -- /bin/sh -c 'umask 022; exec "$@"' sh "$@"
}
# probe <user> read|write|create|list|unlink|chmod|chmodsame|stat|connect <path> | rename|link <from> <to>:
# prints ok, denied (EACCES, EPERM), rofs (EROFS), missing (ENOENT), xdev (EXDEV) or error:<reason>
# (chmodsame sets the mode a file already has: it asks whether a chmod is allowed, changing nothing)
PROBE='
import errno, os, sys
op, p = sys.argv[1], sys.argv[2]
try:
    if op == "read": os.close(os.open(p, os.O_RDONLY | os.O_NOFOLLOW))
    elif op == "write": os.close(os.open(p, os.O_WRONLY | os.O_NOFOLLOW))
    elif op == "create": os.close(os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644))
    elif op == "list": os.listdir(p)
    elif op == "unlink": os.unlink(p)
    elif op == "chmod": os.chmod(p, 0o777)
    elif op == "chmodsame":
        import stat; os.chmod(p, stat.S_IMODE(os.lstat(p).st_mode))
    elif op == "link": os.link(p, sys.argv[3])
    elif op == "rename": os.rename(p, sys.argv[3])
    elif op == "stat": os.stat(p)
    elif op == "connect":
        import socket; c = socket.socket(socket.AF_UNIX); c.connect(p)
    elif op == "empty":
        if os.listdir(p): print("error:not-empty"); sys.exit()
    elif op == "vsock":
        import socket; socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM).close()
    elif op == "io_uring":
        import ctypes; libc = ctypes.CDLL(None, use_errno=True)
        params = ctypes.create_string_buffer(120)
        if libc.syscall(425, 1, params) < 0:
            raise OSError(ctypes.get_errno(), "io_uring_setup")
    else:
        print("error:unknown-op"); sys.exit()
    print("ok")
except OSError as e:
    print("denied" if e.errno in (errno.EACCES, errno.EPERM) else "rofs" if e.errno == errno.EROFS else
          "refused" if e.errno == errno.EAFNOSUPPORT else "nosys" if e.errno == errno.ENOSYS else
          "missing" if e.errno == errno.ENOENT else "xdev" if e.errno == errno.EXDEV else
          "error:" + errno.errorcode.get(e.errno, str(e.errno)))
'
probe() { as "$1" python3 -I -c "$PROBE" "$2" "$3" "${4:-}" 2>&1 | tail -1; }
check() {  # check ok|denied|missing <what> <user> <op> <path> [<to>]
    local want=$1 what=$2 got; got="$(probe "$3" "$4" "$5" "${6:-}")"
    if [ "$got" = "$want" ]; then pass "$what"; else fail "$what (expected $want, got $got)"; fi
}
cleanup() {
    find "$Q" "$IN" -type f -name "$TAG*" -delete 2>/dev/null
    rm -f -- "$IN/pastes/hostcheck-$$-paste.png" "$IN/box/pastes/hostcheck-$$-paste.png"
    find "$Q" -mindepth 2 -maxdepth 2 -type d -name "$TAG-sub" -exec rm -rf --one-file-system {} + 2>/dev/null
    systemd-tmpfiles --create /etc/tmpfiles.d/airlock-agents-queue.conf /etc/tmpfiles.d/airlock-agents-inbox.conf >/dev/null 2>&1
}
trap cleanup EXIT

USERS="$A${W:+ $W $G}"
OP_HOME="$(getent passwd "$OP" | cut -d: -f6)"
for u in $USERS $OP nobody; do
    id "$u" >/dev/null 2>&1 || { echo "no user $u: provision first" >&2; exit 2; }
done
ALL="$USERS $OP nobody"
yn() { [[ " $2 " == *" $1 "* ]] && echo ok || echo denied; }

if [ -n "$W" ]; then   # web research: its queue
echo "== the queue: who may create, list, read and write in each dir"
# dir|writers|readers (who aren't writers)
matrix=(
    "requests|$A $OP|$W $G"
    "held|$W|$OP"
    "decisions|$OP|$W $G"
    "reports|$W|$G"
    "answers|$G|$A $OP"
    "quarantine|$G|$OP"
    "log||$OP $W $G"
    "log/$W|$W|$OP"
    "log/$W/transcripts|$W|$OP"
    "log/$G|$G|$OP"
    "log/$G/transcripts|$G|$OP"
)
for row in "${matrix[@]}"; do
    IFS='|' read -r d writers readers <<<"$row"
    for u in $ALL; do
        check "$(yn "$u" "$writers")" "$d: $u create" "$u" create "$Q/$d/$TAG-$u"
        check "$(yn "$u" "$writers $readers")" "$d: $u list" "$u" list "$Q/$d"
    done
    first=${writers%% *}
    [ -n "$first" ] || continue
    # A writer's file the way step 4 writes them (mktemp, chmod 0640, rename); one left 0600; and
    # one its owner made world-readable (0644): only the dir's own readers ever get in.
    as "$first" sh -c 'cd "$1" && t="$(mktemp -p . "$2.XXXXXX")" && echo probe > "$t" && chmod 0640 "$t" && mv "$t" "$2"' sh "$Q/$d" "$TAG-new" \
        || fail "$d: $first could not write its probe"
    as "$first" sh -c 'cd "$1" && t="$(mktemp -p . "$2.XXXXXX")" && echo probe > "$t" && mv "$t" "$2"' sh "$Q/$d" "$TAG-0600"
    as "$first" sh -c 'cd "$1" && echo probe > "$2" && chmod 0644 "$2"' sh "$Q/$d" "$TAG-0644"
    for u in $ALL; do
        [ "$u" = "$first" ] && continue
        check "$(yn "$u" "$writers $readers")" "$d: $u read $first's 0640 file" "$u" read "$Q/$d/$TAG-new"
        check "$(yn "$u" "$writers $readers")" "$d: $u read $first's 0644 file" "$u" read "$Q/$d/$TAG-0644"
        check denied "$d: $u write $first's file" "$u" write "$Q/$d/$TAG-new"
        check denied "$d: $u read $first's 0600 file" "$u" read "$Q/$d/$TAG-0600"
    done
    check denied "$d: $first chmod the dir" "$first" chmod "$Q/$d"
    out="$(as "$first" setfacl -m "u:nobody:rwx" "$Q/$d" 2>&1)" && fail "$d: $first changed the dir's ACL" \
        || { [[ "$out" == *"Operation not permitted"* ]] && pass "$d: $first can't change the dir's ACL" || fail "$d: setfacl failed otherwise: $out"; }
    if as "$first" mv "$Q/$d" "$Q/$d.$TAG-moved" >/dev/null 2>&1; then
        mv "$Q/$d.$TAG-moved" "$Q/$d"; fail "$d: $first moved the dir away (moved back)"
    else pass "$d: $first can't move the dir away"; fi
done
# Subdirs (reports/<id>/, quarantine/<id>/): made 0750 by their writer, traversable by the readers.
for row in "reports|$W|$G" "quarantine|$G|$OP"; do
    IFS='|' read -r d w r <<<"$row"
    as "$w" sh -c 'mkdir -m 0750 "$1" && echo probe > "$1/f" && chmod 0640 "$1/f"' sh "$Q/$d/$TAG-sub" || fail "$d: $w could not make a subdir"
    check ok "$d: $r reads a file in $w's subdir" "$r" read "$Q/$d/$TAG-sub/f"
    check denied "$d: $A can't read a file in $w's subdir" "$A" read "$Q/$d/$TAG-sub/f"
    rm -rf --one-file-system "${Q:?}/$d/$TAG-sub"
done

echo "== requests/: nobody rewrites, removes or replaces another's request"
as "$A" sh -c 'echo q > "$1" && chmod 0640 "$1"' sh "$Q/requests/$TAG-$A-req" || fail "$A could not write its request probe"
as "$OP" sh -c 'echo q > "$1" && chmod 0660 "$1"' sh "$Q/requests/$TAG-$OP-req" || fail "$OP could not write a request probe"
check denied "$A write $OP's request (even one $OP left 0660)" "$A" write "$Q/requests/$TAG-$OP-req"
check denied "$OP write $A's request" "$OP" write "$Q/requests/$TAG-$A-req"
check denied "$A delete $OP's request" "$A" unlink "$Q/requests/$TAG-$OP-req"
check denied "$OP delete $A's request" "$OP" unlink "$Q/requests/$TAG-$A-req"
check denied "$A rename over $OP's request" "$A" rename "$Q/requests/$TAG-$A-req" "$Q/requests/$TAG-$OP-req"
check ok "$A delete its own request" "$A" unlink "$Q/requests/$TAG-$A-req"

echo "== box/: what the boxes mount is each user's own, and closed to everyone else even if its owner opens it"
# No box mounts the queue dirs above: a box reaches only what its user owns (docs/gvisor.md).
boxdirs=("$A|$Q/box/$A/requests" "$A|$Q/box/$A/answers" "$W|$Q/box/$W/in" "$W|$Q/box/$W/out" "$G|$Q/box/$G/in" "$G|$Q/box/$G/out")
for row in "${boxdirs[@]}"; do
    u=${row%%|*} d=${row#*|} up=${row#*|}; up=${up%/*}
    [ "$(stat -c %U:%G "$d" 2>/dev/null)" = "$u:$(id -gn "$u")" ] && pass "$d is $u's own" || fail "$d is not $u's own (owner and group)"
    # The dir above is the user's too and closed to everyone else. No box mounts it, so whatever a
    # box does to the mode of the dir it has (0777, say), nobody else gets as far as that dir:
    # probed here as "can't even stat it", which holds for any mode of the dir itself. (Its mode
    # isn't changed for the test: a launch or a step during it would be refused the mount.)
    [ "$(stat -c %U:%G:%a "$up" 2>/dev/null)" = "$u:$(id -gn "$u"):700" ] && pass "$up is $u's own, 0700" || fail "$up is not $u's own 0700"
    [ -z "$(getfacl -sp "$d" "$up" 2>/dev/null)" ] && pass "$d and the dir above carry no ACL" || fail "$d or the dir above carries an ACL"
    check ok "$d: $u create" "$u" create "$d/$TAG-$u"
    for o in $ALL; do
        [ "$o" = "$u" ] && continue
        check denied "$up: $o list" "$o" list "$up"
        check denied "$d: $o can't reach it, whatever its mode" "$o" stat "$d"
        check denied "$d: $o read $u's file" "$o" read "$d/$TAG-$u"
        check denied "$d: $o create" "$o" create "$d/$TAG-$o"
    done
done
for u in $USERS; do check denied "$u create in $Q/box" "$u" create "$Q/box/$TAG-$u"; done

fi

echo "== the queue dir itself and the inbox"
if [ -n "$W" ]; then
    check denied "$A create in $Q" "$A" create "$Q/$TAG-top"
    check denied "$W create in $Q" "$W" create "$Q/$TAG-top"
fi
f=$IN/airlock/$TAG-bundle
as "$OP" sh -c 'echo b > "$1" && chmod 0640 "$1"' sh "$f" || fail "$OP could not write $f"
for u in $A $W $G; do check ok "$u read a bundle file in airlock/" "$u" read "$f"; done
check denied "nobody read a bundle file" nobody read "$f"
for u in $W $G; do
    check denied "$u create in airlock/" "$u" create "$IN/airlock/$TAG-$u"
    check denied "$u list pastes/" "$u" list "$IN/pastes"
done
# What $A's boxes mount: its own copy of the pastes (its relay keeps it), in a dir of its own
# closed to everyone else (as the queue's box/ dirs above).
[ "$(stat -c %U:%G "$IN/box/pastes" 2>/dev/null)" = "$A:$(id -gn "$A")" ] && pass "$IN/box/pastes is $A's own" || fail "$IN/box/pastes is not $A's own"
[ "$(stat -c %U:%G:%a "$IN/box" 2>/dev/null)" = "$A:$(id -gn "$A"):700" ] && pass "$IN/box is $A's own, 0700" || fail "$IN/box is not $A's own 0700"
[ -z "$(getfacl -sp "$IN/box" "$IN/box/pastes" 2>/dev/null)" ] && pass "$IN/box and box/pastes carry no ACL" || fail "$IN/box or box/pastes carries an ACL"
check ok "$A create in box/pastes" "$A" create "$IN/box/pastes/$TAG-$A"
for o in $ALL; do
    [ "$o" = "$A" ] && continue
    check denied "$IN/box: $o list" "$o" list "$IN/box"
    check denied "box/pastes: $o can't reach it, whatever its mode" "$o" stat "$IN/box/pastes"
done
for l in default.target.wants/$A-relay.path timers.target.wants/$A-relay.timer; do
    [ "$(readlink "/etc/systemd/user/$l")" = "/etc/systemd/user/${l#*/}" ] && pass "$l enabled" \
        || fail "$l not enabled (sudo airlock-agents-apply --confirm)"
done
for unit in "$A-relay.path" "$A-relay.timer"; do
    expect yes "$A: $unit active in its manager" systemctl --user -M "$A@" is-active --quiet "$unit"
done
# The relay end to end: a paste the operator drops reaches $A's copy, and goes from it when it
# goes. (A name of its own: the copy takes no dot names, which every other probe here has.)
PASTE="hostcheck-$$-paste.png"
as "$OP" sh -c 'echo p > "$1" && chmod 0640 "$1"' sh "$IN/pastes/$PASTE" || fail "$OP could not write a paste probe"
for _ in $(seq 20); do [ -e "$IN/box/pastes/$PASTE" ] && break; sleep 1; done
expect yes "a paste reaches $A's own copy within 20 s (its relay)" test -f "$IN/box/pastes/$PASTE"
[ "$(stat -c %U:%a "$IN/box/pastes/$PASTE" 2>/dev/null)" = "$A:600" ] && pass "the copy is $A's, 0600" || fail "the copy is not $A's 0600"
# one that isn't the operator's is not taken (the relay copies only its writer's files)
as "$A" sh -c 'echo p > "$1"' sh "$IN/box/pastes/$TAG-direct" 2>/dev/null
rm -f "$IN/pastes/$PASTE"
for _ in $(seq 20); do [ -e "$IN/box/pastes/$PASTE" ] || break; sleep 1; done
expect no "a paste removed goes from $A's copy within 20 s" test -e "$IN/box/pastes/$PASTE"
expect no "and what was in the copy but never in pastes/ is gone with it" test -e "$IN/box/pastes/$TAG-direct"
# The relay isn't started by its own writes (a start every 2 minutes, and one per change).
n="$(journalctl USER_UNIT="$A-relay.service" --since -10min -o cat 2>/dev/null | grep -c '^Starting ' || true)"
[ "${n:-0}" -le 30 ] && pass "$A's relay started $n time(s) in 10 minutes (not spinning)" || fail "$A's relay started $n times in 10 minutes: it triggers itself"
[ "$(cat /proc/sys/fs/protected_hardlinks 2>/dev/null)" = 1 ] && pass "fs.protected_hardlinks is 1 (nobody links a file they couldn't read and write into a dir a copy reads)" \
    || fail "fs.protected_hardlinks is not 1: an account can hard-link another's file into a shared dir, and the copies' link count check can be raced"
# Every directory $A's config hands its boxes is $A's own, or root's and readable by all (lib/).
# (The config is a shell file: read as the launcher reads it, in a shell of its own, and only if
# it is root's and nobody else may write it.)
conf=/etc/claude-airlock/agents/$A.conf
if [ "$(stat -c %u "$conf" 2>/dev/null)" = 0 ] && [ -z "$(find "$conf" -maxdepth 0 -perm /022 2>/dev/null)" ]; then pass "$conf is root's, writable by root alone"
else fail "$conf is not root's, or others may write it: not read"; conf=/dev/null; fi
# shellcheck disable=SC2016,SC1090  # expanded in that shell
for d in $(bash -c 'set +u; set -f; AIRLOCK_PASTE_DIR="" AIRLOCK_EXTRA_MOUNTS=""; . "$1" >/dev/null 2>&1; printf "%s\n" "${AIRLOCK_PASTE_DIR:+$AIRLOCK_PASTE_DIR:ro}" $AIRLOCK_EXTRA_MOUNTS' _ "$conf" 2>/dev/null); do
    case "$d" in /*:ro|/*:rw) d=${d%:*} ;; *) continue ;; esac
    if [ "$(stat -c %U:%G "$d" 2>/dev/null)" = "$A:$(id -gn "$A")" ]; then pass "$conf: $d is $A's own"
    elif [ "$(stat -c %U "$d" 2>/dev/null)" = root ] && [ -n "$(find "$d" -maxdepth 0 -perm -005 2>/dev/null)" ]; then pass "$conf: $d is root's, readable by all"
    else fail "$conf: $d is neither $A's own nor root's and readable by all: a box can't rely on reaching it (docs/gvisor.md)"; fi
done

echo "== tmpfiles and provision agree, and a re-run changes nothing"
systemd-tmpfiles --create /etc/tmpfiles.d/airlock-agents-queue.conf /etc/tmpfiles.d/airlock-agents-inbox.conf \
    && pass "systemd-tmpfiles --create is clean" || fail "systemd-tmpfiles --create reported errors (above)"
out="$(airlock-agents-apply --check 2>&1)"
grep -q "^ok   $Q: every dir root's" <<<"$out" && pass "airlock-agents-apply --check: the queue is ok" \
    || fail "airlock-agents-apply --check doesn't call the queue ok: $(grep -A12 "$Q" <<<"$out" | head -14)"
grep -q "^ok   $IN " <<<"$out" && pass "airlock-agents-apply --check: the inbox is ok" || fail "airlock-agents-apply --check: the inbox isn't ok"
grep -q "nothing to change" <<<"$out" && pass "airlock-agents-apply --check: nothing to change" || fail "airlock-agents-apply --check: $(grep -E '^(would|airlock-agents-apply):' <<<"$out")"
echo "   getfacl of the queue, for the record:"; getfacl -Rpn "$Q" 2>/dev/null | grep -v "$TAG" | sed 's/^/     /'

echo "== nftables: no network for their uids and subuids in the host's namespace"
nft_external=0; [[ " ${AGENTS_EXTERNAL:-} " == *" nftables "* ]] && nft_external=1
if [ "$nft_external" = 0 ]; then
    expect yes "the agents' table is loaded (inet airlock-agents)" nft list table inet airlock-agents
    if [ -n "${AGENTS_TEST_RELOAD:-}" ]; then   # opt in: reloads the host's firewall
        systemctl reload nftables
        expect yes "the agents' table survives an nftables reload" nft list table inet airlock-agents
    fi
else echo "     (nftables is managed elsewhere: the drops below are probed, not the table)"; fi
probe_host="${AGENTS_PROBE_HOST:-1.1.1.1:443}"
export probe_host   # read by tcp() in the shells below
tcp() { timeout 4 bash -c "exec 3<>/dev/tcp/${probe_host%:*}/${probe_host##*:}"; }
if setpriv --reuid=65534 --regid=65534 --clear-groups -- bash -c "$(declare -f tcp); tcp"; then
    ids=""
    for u in $USERS; do
        s0="$(awk -F: -v u="$u" '$1 == u { print $2 }' /etc/subuid | head -1)"
        ids="$ids $(id -u "$u") $s0 $((s0 + 65535))"
    done
    for id in $ids; do
        expect no "uid $id can't connect out" setpriv --reuid="$id" --regid="$id" --clear-groups -- bash -c "$(declare -f tcp); tcp"
    done
    [ "$nft_external" = 1 ] || for u in $USERS; do
        expect yes "$u's drops are logged with its prefix" sh -c 'journalctl -k --since "-2 min" | grep -q "airlock-agents-$1-drop: "' sh "$u"
    done
else
    fail "control: nobody (65534) can't connect to $probe_host either, so the nftables checks are inconclusive"
fi

echo "== web can't reach our own services: the host can't connect to our WAN v4 (NAT reflection off)"
# $W's web Envoy refuses internal names and ranges, but our WAN v4 is public and rotates, so
# it isn't listed; the router not reflecting it is what keeps $W's web (and the logs $A
# reads, which would record the request) off our own services.
# No outside service to learn it: pass it in (AGENTS_WAN_V4=<addr> sudo -E ...), else skipped.
wan="${AGENTS_WAN_V4:-}"
if [[ "$wan" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    if timeout 6 bash -c "exec 3<>/dev/tcp/$wan/443" 2>/dev/null; then
        fail "the host reaches our WAN v4 ($wan:443): NAT reflection is on, so $W's web can reach our services (add the WAN v4 to internal-net, or turn reflection off)"
    else pass "the host can't connect to our WAN v4 ($wan:443): no reflection"; fi
else
    echo "     (AGENTS_WAN_V4 not given: reflection probe skipped)"
fi

echo "== the user managers: their own network, /tmp, /proc, homes, runtime dirs; no system bus"
echo "   (a manager gets a new drop-in only once user@<uid> has restarted: reboot first)"
users="$A:$AU"; [ -z "$W" ] || users="$users $W:$WU $G:$GU"
# mgr <user> <op> <path> [<to>]: the probe run as a unit in that user's manager (its namespaces)
# WSL with interop working for root outside the sandboxes: the Windows program the per-user
# interop probe runs (empty: not WSL, interop off, or no such program; the probe is skipped).
WIN_EXE=""
if grep -qsiE 'microsoft|wsl' /proc/sys/kernel/osrelease; then
    for w in /mnt/c/Windows/System32/whoami.exe /mnt/c/WINDOWS/system32/whoami.exe; do
        [ -f "$w" ] || continue
        if timeout 20 "$w" >/dev/null 2>&1; then WIN_EXE=$w
        else echo "     (Windows interop doesn't work for root here either: the interop probe would mean nothing, skipped)"; fi
        break
    done
fi
mgr() { systemd-run --user -M "$1@" --wait --pipe --quiet --collect --expand-environment=no -- python3 -I -c "$PROBE" "$2" "$3" "${4:-}" 2>&1 | tail -1; }
mcheck() {  # mcheck <want...> <what> <user> <op> <path> [<to>]: the result must be one of the wants
    local wants=() got
    while [[ "$1" =~ ^(ok|denied|missing|rofs|refused|nosys|xdev)$ ]]; do wants+=("$1"); shift; done
    got="$(mgr "$2" "$3" "$4" "${5:-}")"
    if [[ " ${wants[*]} " == *" $got "* ]]; then pass "$1"; else fail "$1 (expected ${wants[*]}, got ${got:-nothing})"; fi
}
declare -A img=([$A]=claude-airlock:dev [$W]=claude-airlock:base [$G]=claude-airlock:base)
for spec in $users; do
    u=${spec%:*} n=${spec#*:}
    pid="$(systemctl show -p MainPID --value "user@$n.service")"
    if [ -z "$pid" ] || [ "$pid" = 0 ]; then fail "user@$n.service isn't running (linger on? loginctl enable-linger $u)"; continue; fi
    [ "$(readlink "/proc/$pid/ns/net")" != "$(readlink /proc/1/ns/net)" ] && pass "user@$n: its own network namespace" || fail "user@$n: the host's network namespace"
    links="$(nsenter -t "$pid" -n ip -o link | awk -F': ' '{print $2}' | tr '\n' ' ')"
    [ "$links" = "lo " ] && pass "user@$n: loopback only" || fail "user@$n: links $links"
    [ "$(readlink "/proc/$pid/ns/mnt")" != "$(readlink /proc/1/ns/mnt)" ] && pass "user@$n: its own mount namespace" || fail "user@$n: no private mounts"
    # controls: the probe runs there, and its own things are there
    mcheck ok "user@$n: control: its own /proc/self" "$u" stat /proc/self/cmdline
    mcheck ok "user@$n: control: its own home" "$u" list "/home/$u"
    mcheck ok "user@$n: control: its own runtime dir" "$u" list "/run/user/$n"
    # ProtectProc=invisible (with crun as the box runtime): no one else's processes
    mcheck missing denied "user@$n: pid 1 (root's) invisible" "$u" stat /proc/1/cmdline
    for other in $users; do
        o=${other%:*} on=${other#*:}; [ "$o" = "$u" ] && continue
        opid="$(systemctl show -p MainPID --value "user@$on.service")"
        [ -n "$opid" ] && [ "$opid" != 0 ] && mcheck missing denied "user@$n: $o's manager (pid $opid) invisible" "$u" stat "/proc/$opid/cmdline"
    done
    rt="$(systemd-run --user -M "$u@" --wait --pipe --quiet --collect --expand-environment=no -- podman info --format '{{.Host.OCIRuntime.Name}}' 2>/dev/null)"
    [ "$rt" = crun ] && pass "user@$n: podman's runtime is crun" || fail "user@$n: podman's runtime is '$rt', not crun"
    mcheck missing denied "user@$n: no system bus" "$u" connect /run/dbus/system_bus_socket
    # its own /run: no host socket that answers anyone (resolved can reach the network for its caller)
    for sk in /run/systemd/resolve/io.systemd.Resolve /run/nscd/socket /var/lib/sss/pipes/nss /run/avahi-daemon/socket; do
        [ -e "$sk" ] && mcheck missing denied "user@$n: no $sk" "$u" connect "$sk"
    done
    # ...but its airlock-envoy sockets are there (its only way out)
    for sk in /run/airlock-envoy/"$u"/*.sock; do
        [ -S "$sk" ] && mcheck ok "user@$n: reaches its Envoy socket ${sk##*/}" "$u" connect "$sk"
        # ...read-only and a mount of its own here: a socket it owns (airlock-envoy's socket-owner
        # client) can't have its mode opened, nor be linked into a directory it can write
        [ -S "$sk" ] && mcheck rofs "user@$n: can't chmod its Envoy socket ${sk##*/}" "$u" chmodsame "$sk"
        [ -S "$sk" ] && mcheck xdev rofs "user@$n: can't link its Envoy socket ${sk##*/} into its runtime dir" "$u" link "$sk" "/run/user/$n/$TAG-door"
    done
    rm -f "/run/user/$n/$TAG-door"
    for other in $users; do
        o=${other%:*} on=${other#*:}
        [ "$o" = "$u" ] && continue
        mcheck missing denied "user@$n: no /home/$o" "$u" list "/home/$o"
        mcheck missing denied "user@$n: no /run/user/$on" "$u" list "/run/user/$on"
        mcheck missing denied "user@$n: $o's cgroups hidden" "$u" list "/sys/fs/cgroup/user.slice/user-$on.slice"
    done
    mcheck missing denied "user@$n: no $OP's home" "$u" list "$OP_HOME"
    # nor the operator's, the system's or the VMs' cgroup names (by namespace on systemd 258+)
    opuid="$(id -u "$OP")" || { fail "user@$n: no uid for the operator $OP"; opuid=none; }
    for cg in "/sys/fs/cgroup/user.slice/user-$opuid.slice" /sys/fs/cgroup/system.slice /sys/fs/cgroup/machine.slice; do
        [ -d "$cg" ] && mcheck missing denied "user@$n: ${cg#/sys/fs/cgroup/} hidden" "$u" list "$cg"
    done
    # ...and, in its own cgroup namespace, rooted at user@N.service: the manager's own init.scope sits
    # at the root (a root on init.scope itself, systemd 257's bug, would show no init.scope there;
    # app.slice would look the same either way), and a unit it starts is under /app.slice
    if grep -qx 'ProtectControlGroups=private' "/etc/systemd/system/user@$n.service.d/10-airlock-agents.conf" 2>/dev/null; then
        mcheck ok "user@$n: its namespace is rooted at the manager's service (init.scope at the root)" "$u" list /sys/fs/cgroup/init.scope
        mcheck ok "user@$n: control: its own cgroup tree (app.slice) is there" "$u" list /sys/fs/cgroup/app.slice
        unitcg="$(systemd-run --user -M "$u@" --wait --pipe --quiet --collect -- cat /proc/self/cgroup 2>/dev/null)"
        [[ "$unitcg" == 0::/app.slice/* ]] && pass "user@$n: its units sit under /app.slice in its own cgroup namespace" \
            || fail "user@$n: a unit's cgroup from inside is '$unitcg', want 0::/app.slice/..."
    fi
    # Nothing of /mnt (WSL: the Windows drives, WSLg's sockets), no hypervisor devices, no vsock
    if [ -d /mnt ]; then
        mcheck ok "user@$n: /mnt is empty here (on WSL: no drives, no WSLg sockets)" "$u" empty /mnt
        # ...because it is the sandbox's read-only tmpfs, not merely empty on this host
        mcheck rofs "user@$n: /mnt is the sandbox's read-only tmpfs" "$u" create "/mnt/$TAG-$u"
    fi
    # (hidden by a mode-0000 node mounted over each: the path stays, opening it is refused)
    for dv in /dev/dxg /dev/vsock; do
        [ -e "$dv" ] && mcheck missing denied "user@$n: $dv can't be opened" "$u" read "$dv"
    done
    # DevicePolicy=closed: no device nodes but the pseudo-devices and tun (control: /dev/null, tun)
    mcheck ok "user@$n: control: /dev/null opens" "$u" read /dev/null
    [ -e /dev/net/tun ] && mcheck ok "user@$n: control: /dev/net/tun opens (pasta)" "$u" read /dev/net/tun
    for dv in /dev/kvm /dev/vhost-net /dev/vhost-vsock /dev/vfio/vfio /dev/fuse /dev/dri/renderD* /dev/dri/card*; do
        [ -e "$dv" ] && mcheck denied "user@$n: $dv can't be opened (device policy)" "$u" read "$dv"
    done
    if ! grep -q '^RestrictAddressFamilies=' "/etc/systemd/system/user@$n.service.d/10-airlock-agents.conf" 2>/dev/null; then
        echo "     (no RestrictAddressFamilies for $u: systemd before 255, see its drop-in; vsock is open to it)"
    elif python3 -I -c 'import socket; socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM).close()' 2>/dev/null; then
        mcheck refused "user@$n: no AF_VSOCK socket (WSL interop rides vsock to Windows)" "$u" vsock -
    else
        echo "     (AF_VSOCK isn't available to root here either: that probe would mean nothing, skipped)"
    fi
    if [ "$u" != "$A" ]; then
        # ProtectSystem=strict: read-only outside its paths (EROFS, not merely a permission)
        if [ "$(stat -c %a /var/spool/mail 2>/dev/null)" = 1777 ]; then
            mcheck rofs "user@$n: /var/spool/mail (world-writable on the host) is read-only here" "$u" create "/var/spool/mail/$TAG-$u"
        else
            echo "     (/var/spool/mail isn't world-writable on this host: that probe would mean nothing, skipped)"
        fi
        other_q=$([ "$u" = "$W" ] && echo answers || echo held)
        # the permission check comes before the read-only mount's, so a dir it can't write says denied
        mcheck rofs denied "user@$n: no writing into $Q/$other_q" "$u" create "$Q/$other_q/$TAG-mgr"
        # ...and its own paths really are writable (a mistyped ReadWritePaths entry would not be)
        mcheck ok "user@$n: writes its home" "$u" create "/home/$u/$TAG-w"
        mcheck ok "user@$n: writes its runtime dir" "$u" create "/run/user/$n/$TAG-w"
        mcheck ok "user@$n: writes its private /var/tmp" "$u" create "/var/tmp/$TAG-w"
        if [ "$u" = "$W" ]; then rw="held reports log/$W box/$W/in box/$W/out"; else rw="answers quarantine log/$G box/$G/in box/$G/out"; fi
        for q in $rw; do mcheck ok "user@$n: writes $q/" "$u" create "$Q/$q/$TAG-w"; done
        rm -f "/home/$u/$TAG-w" "/run/user/$n/$TAG-w"
    else
        # the agent's relay runs here: its own copies and, with web research, the queue's requests/
        mcheck ok "user@$n: writes its own copy of the pastes" "$u" create "$IN/box/pastes/$TAG-w"
        mcheck rofs denied "user@$n: no writing into $IN/pastes" "$u" create "$IN/pastes/$TAG-mgr"
        if [ -n "$W" ]; then
            for q in requests "box/$A/requests" "box/$A/answers"; do mcheck ok "user@$n: writes $q/" "$u" create "$Q/$q/$TAG-w"; done
            mcheck rofs denied "user@$n: no writing into $Q/answers" "$u" create "$Q/answers/$TAG-mgr"
        fi
    fi
    expect yes "user@$n: a rootless podman box runs (${img[$u]})" \
        systemd-run --user -M "$u@" --wait --pipe --quiet --collect --expand-environment=no -- podman run --rm --network none --entrypoint /bin/true "${img[$u]}"
    # ...and Node runs in it (it calls io_uring_setup at startup: refused with ENOSYS, it falls
    # back; killed, every Node program in the boxes would die)
    expect yes "user@$n: Node runs in a box (${img[$u]}; skipped inside if the image has none)" \
        systemd-run --user -M "$u@" --wait --pipe --quiet --collect --expand-environment=no -- podman run --rm --network none --entrypoint /bin/sh "${img[$u]}" -c 'command -v node >/dev/null || exit 0; node -e 0'
    # io_uring outside the boxes too: an error, not a kill (SIGSYS would print nothing at all)
    if grep -q '^SystemCallFilter=.*io_uring' "/etc/systemd/system/user@$n.service.d/10-airlock-agents.conf" 2>/dev/null; then
        mcheck nosys "user@$n: io_uring_setup fails with ENOSYS (not killed)" "$u" io_uring -
    fi
    # WSL: Windows interop end to end. A real Windows program copied into its home, run in its
    # manager, must fail; run as root outside, it must work, or the probe would mean nothing.
    if [ -n "$WIN_EXE" ]; then
        install -m 0755 -o "$u" -g "$(id -g "$u")" "$WIN_EXE" "/home/$u/$TAG-win.exe"
        expect no "user@$n: a Windows program can't run in its sandbox (interop unreachable)" \
            timeout 30 systemd-run --user -M "$u@" --wait --pipe --quiet --collect -- "/home/$u/$TAG-win.exe"
        rm -f "/home/$u/$TAG-win.exe"
    fi
    expect yes "user@$n: AIRLOCK_CONFIG=/etc/claude-airlock/agents/$u.conf" sh -c "systemctl show -p Environment --value user@$n.service | grep -q 'AIRLOCK_CONFIG=/etc/claude-airlock/agents/$u.conf'"
    # no cron or at jobs: the spool read-only in its manager, and the user denied
    for sp in /var/spool/cron /var/spool/at; do
        [ -d "$sp" ] && mcheck rofs denied "user@$n: $sp read-only" "$u" create "$sp/$TAG-$u"
    done
    for f in cron at; do
        if [ -f "/etc/$f.allow" ]; then expect no "$u not in /etc/$f.allow" grep -qxF "$u" "/etc/$f.allow"
        elif [ -f "/etc/$f.deny" ]; then expect yes "$u in /etc/$f.deny" grep -qxF "$u" "/etc/$f.deny"
        else echo "     (no /etc/$f.allow or $f.deny: $f's default applies, as apply leaves it)"; fi
    done
    expect yes "user-$n.slice: memory ceiling set" sh -c "[ \"\$(systemctl show -p MemoryMax --value user-$n.slice)\" != infinity ]"
    opts="$(findmnt -no SOURCE,OPTIONS "/home/$u")"
    [[ "$opts" == /dev/loop* && "$opts" == *nodev* && "$opts" == *nosuid* ]] && pass "/home/$u: its image, nodev,nosuid" || fail "/home/$u: $opts"
    expect yes "/home/$u: $u's, 0700" sh -c "[ \"\$(stat -c %U:%a /home/$u)\" = $u:700 ]"
done

if [ -n "$W" ]; then
echo "== step 4: the in-box scripts and the queue workers"
for u in $A $W $G; do
    check denied "$u create in lib/" "$u" create "$Q/lib/$TAG-$u"
    check ok "$u read lib/agent_web.py" "$u" read "$Q/lib/agent_web.py"
done
expect yes "lib/ root's, 0755" sh -c "[ \"\$(stat -c %U:%G:%a $Q/lib)\" = root:root:755 ]"
# The box CLAUDE.md parts the launcher adds for the agent: present and root's, or it leaves them out.
for f in web-research-rule.md web-research.md; do
    expect yes "lib/$f root's, 0644" sh -c "[ -f $Q/lib/$f ] && [ ! -L $Q/lib/$f ] && [ \"\$(stat -c %u:%a $Q/lib/$f)\" = 0:644 ]"
    check ok "$A read lib/$f" "$A" read "$Q/lib/$f"
done
for l in default.target.wants/$W-worker.path timers.target.wants/$W-worker.timer \
         default.target.wants/$G-worker.path timers.target.wants/$G-worker.timer; do
    [ "$(readlink "/etc/systemd/user/$l")" = "/etc/systemd/user/${l#*/}" ] && pass "$l enabled" \
        || fail "$l not enabled (sudo airlock-agents-apply --confirm)"
done
# Enabled isn't running: a failed watch leaves questions to the 10-minute timer.
for u in $W $G; do
    for unit in "$u-worker.path" "$u-worker.timer"; do
        expect yes "$u: $unit active in its manager" systemctl --user -M "$u@" is-active --quiet "$unit"
    done
done

fi

echo "== R1: $A's the host-side processes run from execute-only copies (non-dumpable)"
for pair in sh:bash systemd-run:systemd-run systemctl:systemctl install:install; do
    c=/usr/local/lib/airlock-agents/bin/${pair%%:*}
    [ "$(stat -c %U:%G:%a "$c" 2>/dev/null)" = root:root:711 ] && cmp -s "/usr/bin/${pair#*:}" "$c" \
        && pass "$c: root's, 0711, current" || fail "$c: missing, not 0711 root's, or stale (sudo /usr/local/lib/airlock-agents/nodump-refresh)"
done
check denied "$A read its copy of systemd-run" "$A" read /usr/local/lib/airlock-agents/bin/systemd-run
[ "$(cat /proc/sys/fs/suid_dumpable)" != 1 ] && pass "fs.suid_dumpable is not 1 (an unreadable exec stays non-dumpable)" \
    || fail "fs.suid_dumpable is 1: every process stays dumpable and the copies protect nothing"
# Every agent-user process in the host's own mount namespace right now must be non-dumpable (its
# /proc/<pid>/fd root-owned; /proc/<pid> itself always shows the owner). Scope: processes in
# the host's mount namespace by real uid of an agent user, i.e. what `$CMD` and a host shell start. Run this while an attach (and, ideally, an $A update) is open.
init_mnt="$(readlink /proc/1/ns/mnt)" seen=0
for d in /proc/[0-9]*; do
    uid="$(awk '/^Uid:/ {print $2}' "$d/status" 2>/dev/null)"
    [[ " $AU $WU $GU " == *" $uid "* ]] || continue
    [ "$(readlink "$d/ns/mnt" 2>/dev/null)" = "$init_mnt" ] || continue
    seen=$((seen + 1)); p=${d#/proc/}; comm="$(cat "$d/comm" 2>/dev/null)"
    owner="$(stat -c %U "$d/fd" 2>/dev/null)" || continue   # exited meanwhile
    if [ "$owner" = root ]; then pass "R1: $p ($comm, uid $uid) in the host's namespaces is non-dumpable"
    elif [ "$comm" = systemd-stdio-b ]; then open_ "R1: $p (systemd-stdio-bridge of a 'systemd-run -M', uid $uid) is dumpable: admin-only window"
    else fail "R1: $p ($comm, uid $uid) in the host's namespaces is dumpable"; fi
done
[ "$seen" -gt 0 ] || echo "     (no agent-user process in the host's namespaces right now: re-run with '$CMD attach' open)"
echo "   (an attach through '$CMD' now leaves no reachable process below; a hand-typed"
echo "    'machinectl shell <user>@' or 'systemd-run -M <user>@' still does, as does this script's own"
echo "    systemd-stdio-bridge: admin-only windows, R1 in docs/agents.md)"
echo "== R1 (registered residual): a user process in the host's namespaces opens the host's view to the user"
# While `$CMD attach`/`$CMD shell` (or orun during `$CMD update`, or a host shell as the user)
# runs, a process of the user's sits in the host's mount namespace; same uid and dumpable, so code in
# the manager reaches the host's tree through /proc/<pid>/root. OPEN until fixed.
# The marker is the admin's home: in the host's own tree it is there, in every manager's view (and in
# podman's namespaces, which are copies of it) /home is a tmpfs without it. A different mount
# namespace alone proves nothing (podman's pause process and conmon live in copies of the view).
admin_home="$OP_HOME"
[ -d "$admin_home" ] || { fail "R1 probe: no $admin_home on the host to use as the marker"; admin_home=""; }
for spec in $users; do
    [ -n "$admin_home" ] || break
    u=${spec%:*}
    found="$(systemd-run --user -M "$u@" --wait --pipe --quiet --collect --expand-environment=no -- sh -c \
        'me=$(readlink /proc/self/ns/mnt); for p in /proc/[0-9]*; do m=$(readlink $p/ns/mnt 2>/dev/null) || continue; [ "$m" != "$me" ] && [ -d "$p/root$1" ] && echo "${p#/proc/}:$(cat $p/comm 2>/dev/null)"; done' sh "$admin_home" 2>/dev/null | head -5 | tr '\n' ' ')"
    if [ -n "$found" ]; then open_ "R1: $u's manager reaches the host's tree through /proc/<pid>/root of $found(a process of $u in the host's namespaces)"
    else pass "R1: no $u process in the host's namespaces reachable from its manager right now (re-run during '$CMD attach' to see R1)"; fi
done

echo "== an agent that opens its own home or runtime dir still hands $A nothing"
for spec in $users; do
    [ "${spec%:*}" != "$A" ] || continue
    u=${spec%:*} n=${spec#*:}
    systemd-run --user -M "$u@" --wait --pipe --quiet --collect --expand-environment=no -- sh -c \
        'chmod 0755 "$HOME" "$XDG_RUNTIME_DIR" && echo x > "$HOME/'"$TAG"'" && echo x > "$XDG_RUNTIME_DIR/'"$TAG"'" && chmod 0644 "$HOME/'"$TAG"'" "$XDG_RUNTIME_DIR/'"$TAG"'"' \
        || fail "$u: could not plant its probe"
    mcheck missing denied "$A: $u's opened home file unreachable" "$A" read "/home/$u/$TAG"
    mcheck missing denied "$A: $u's opened runtime-dir file unreachable" "$A" read "/run/user/$n/$TAG"
    rm -f "/home/$u/$TAG" "/run/user/$n/$TAG"; chmod 0700 "/home/$u" "/run/user/$n"
done

for u in $USERS; do
    m="/etc/systemd/system/home-${u//-/\\x2d}.mount"
    expect yes "systemd-analyze verify $m" systemd-analyze verify "$m"
done

echo
echo "host-test: $passes passed, $fails failed, $opens open (registered residuals, see the OPEN lines)"
[ "$fails" = 0 ]
