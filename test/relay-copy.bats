#!/usr/bin/env bats
# lib/relay-copy: the copy between one account's directory and another's (docs/gvisor.md), and
# agents/lib/agent-relay, which runs it for the agent's pastes, questions and answers. What a
# copy takes: a regular file with one link, under a cap, by a plain name, no link followed;
# what it never does: replace a name that must be new, leave a half-written file under a real
# name, or block on a FIFO.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"; S="$T/src"; D="$T/dst"
    mkdir -p "$S" "$D"
    rc() { timeout 20 python3 -I "$REPO/lib/relay-copy" "$@"; }
    # The same, with the module changed first by the Python statements in $1 (the module is `rc`):
    # a kernel without renameat2, a listing that fails, an hour that has passed.
    pyrc() {
        RC_PATCH="$1" timeout 60 python3 -I -c 'import importlib.machinery, importlib.util, os, sys
sys.dont_write_bytecode = True   # no __pycache__ beside the script
loader = importlib.machinery.SourceFileLoader("relay_copy", sys.argv[1])
rc = importlib.util.module_from_spec(importlib.util.spec_from_loader("relay_copy", loader)); loader.exec_module(rc)
exec(os.environ["RC_PATCH"])
sys.exit(rc.main(["relay-copy"] + sys.argv[2:]))' "$REPO/lib/relay-copy" "${@:2}"
    }
    tmps() { find "$1" -name '.*' -mindepth 1 | wc -l; }      # temporary names left behind
}

@test "file: a plain file is copied 0640 by default, with the mode asked for otherwise; the source stays" {
    printf 'hello\n' > "$S/a.txt"; chmod 0600 "$S/a.txt"
    run rc file "$S" a.txt "$D"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$D/a.txt")" = hello ]
    [ "$(stat -c %a "$D/a.txt")" = 640 ]
    [ -f "$S/a.txt" ]
    (umask 0; rc --mode 600 file "$S" a.txt "$T") ; [ "$(stat -c %a "$T/a.txt")" = 600 ]   # set, not left to the umask
    [ "$(tmps "$D")" = 0 ]
    run rc --mode 755 file "$S" a.txt "$D"; [ "$status" -eq 5 ]                # no execute bits
}

@test "file: a name that is there is never replaced (exit 4), unless asked to" {
    echo one > "$S/a"; echo old > "$D/a"
    run rc file "$S" a "$D"; [ "$status" -eq 4 ]; [ "$(cat "$D/a")" = old ]
    run rc file --replace "$S" a "$D"; [ "$status" -eq 0 ]; [ "$(cat "$D/a")" = one ]
    # a link under the name is not followed either way: the copy takes the link's place, or leaves it
    echo keep > "$T/outside"; rm "$D/a"; ln -s "$T/outside" "$D/a"
    run rc file "$S" a "$D"; [ "$status" -eq 4 ]; [ "$(cat "$T/outside")" = keep ]
    run rc file --replace "$S" a "$D"; [ "$status" -eq 0 ]
    [ ! -L "$D/a" ]
    [ "$(cat "$D/a")" = one ]
    [ "$(cat "$T/outside")" = keep ]
    [ "$(tmps "$D")" = 0 ]
}

@test "file: a link, a hard link, a FIFO, a directory, a device are refused; a missing source is exit 3" {
    echo secret > "$T/outside"; echo x > "$S/real"
    ln -s "$T/outside" "$S/link"; ln "$S/real" "$S/hard"; mkfifo "$S/fifo"; mkdir "$S/dir"; ln -s /dev/null "$S/null"
    for n in link hard real fifo dir null; do
        run rc file "$S" "$n" "$D"
        [ "$status" -eq 2 ] || { echo "$n: $status $output"; return 1; }
        [ ! -e "$D/$n" ] || { echo "$n was copied"; return 1; }
    done
    run rc file "$S" nope "$D"; [ "$status" -eq 3 ]
    run rc file "$T/nosuch" a "$D"; [ "$status" -eq 3 ]
    [ -z "$(ls -A "$D")" ]
}

@test "file: only a plain name: no path, no dot name, no control character" {
    mkdir "$S/sub"; echo x > "$S/sub/f"; echo x > "$S/.hidden"; echo x > "$T/up"
    for n in sub/f ../up .hidden . .. "" "$(printf 'a\nb')"; do
        run rc file "$S" "$n" "$D"
        [ "$status" -eq 5 ] || { echo "'$n': $status $output"; return 1; }   # the caller's mistake, not the source's
    done
    [ -z "$(ls -A "$D")" ]
}

@test "file: the source and destination directories themselves may not be links" {
    echo x > "$S/a"; ln -s "$S" "$T/slink"; ln -s "$D" "$T/dlink"
    run rc file "$T/slink" a "$D"; [ "$status" -eq 5 ]
    run rc file "$S" a "$T/dlink"; [ "$status" -eq 5 ]
    [ -z "$(ls -A "$D")" ]
}

@test "file: over the cap is refused, at the cap is taken; a file that grows while read is cut off, not copied" {
    head -c 1000 /dev/zero > "$S/at"; head -c 1001 /dev/zero > "$S/over"
    run rc --cap 1000 file "$S" at "$D"; [ "$status" -eq 0 ]; [ "$(stat -c %s "$D/at")" = 1000 ]
    run rc --cap 1000 file "$S" over "$D"; [ "$status" -eq 2 ]; [ ! -e "$D/over" ]
    # a source whose size says 0 but that yields bytes without end (as a file appended to
    # faster than it is read would): read stops past the cap
    mkdir "$T/g"
    run python3 -I - "$REPO/lib/relay-copy" "$S" "$T/g" <<'PY'
import importlib.machinery, importlib.util, os, sys
sys.dont_write_bytecode = True   # no __pycache__ beside the script
loader = importlib.machinery.SourceFileLoader("relay_copy", sys.argv[1])
rc = importlib.util.module_from_spec(importlib.util.spec_from_loader("relay_copy", loader)); loader.exec_module(rc)
src = os.open("/dev/zero", os.O_RDONLY)
dst = os.open(sys.argv[3], os.O_RDONLY | os.O_DIRECTORY)
try:
    rc.write_temp(src, dst, 4096, 0o640)
except rc.Refused as e:
    assert "grew past" in str(e), e
    assert os.listdir(dst) == [], os.listdir(dst)
    sys.exit(0)
sys.exit("an endless source was copied")
PY
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "dir: a directory of plain files is copied whole (0750, files 0640), never over an existing one, never in part" {
    mkdir "$S/r"; echo a > "$S/r/report.md"; echo b > "$S/r/meta.json"
    run rc dir "$S" r "$D"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(stat -c %a "$D/r")" = 750 ]
    [ "$(stat -c %a "$D/r/report.md")" = 640 ]
    [ "$(cat "$D/r/meta.json")" = b ]
    echo changed > "$S/r/report.md"
    run rc dir "$S" r "$D"; [ "$status" -eq 4 ]; [ "$(cat "$D/r/report.md")" = a ]
    # an empty directory under the name is not replaced either
    mkdir "$D/e" "$S/e"; echo x > "$S/e/f"
    run rc dir "$S" e "$D"; [ "$status" -eq 4 ]; [ -z "$(ls -A "$D/e")" ]
    # one entry that isn't a plain file refuses the whole directory: nothing of it lands
    for bad in sub link fifo hard dot; do
        mkdir "$S/$bad"; echo ok > "$S/$bad/ok"
        case $bad in
            sub) mkdir "$S/$bad/d" ;; link) ln -s /etc/passwd "$S/$bad/l" ;; fifo) mkfifo "$S/$bad/p" ;;
            hard) ln "$S/$bad/ok" "$S/$bad/h" ;; dot) echo x > "$S/$bad/.x" ;;
        esac
        run rc dir "$S" "$bad" "$D"
        [ "$status" -eq 2 ] || { echo "$bad: $status $output"; return 1; }
        [ ! -e "$D/$bad" ] || { echo "$bad landed"; return 1; }
    done
    run rc dir "$S" nope "$D"; [ "$status" -eq 3 ]
    ln -s "$S/r" "$S/rl"; run rc dir "$S" rl "$D"; [ "$status" -eq 2 ]; [ ! -e "$D/rl" ]
    mkdir "$S/many"; for i in $(seq 33); do : > "$S/many/$i"; done
    run rc dir "$S" many "$D"; [ "$status" -eq 2 ]; [ ! -e "$D/many" ]
    [ "$(tmps "$D")" = 0 ]
}

@test "mirror: the destination holds what the source holds, and nothing else; a second pass changes nothing" {
    echo one > "$S/a.png"; echo two > "$S/b c.png"; echo stale > "$D/gone.png"; mkdir "$D/olddir"; echo x > "$D/olddir/f"
    run rc --mode 600 mirror "$S" "$D"; [ "$status" -eq 10 ] || { echo "$output"; return 1; }
    [ "$(ls -A "$D" | sort | tr '\n' ,)" = "a.png,b c.png," ]
    [ "$(cat "$D/b c.png")" = two ]
    [ "$(stat -c %a "$D/a.png")" = 600 ]
    run rc --mode 600 mirror "$S" "$D"; [ "$status" -eq 0 ]
    # a source replaced under the same name is copied again; one removed goes
    sleep 0.01; echo three > "$S/a.png"; rm "$S/b c.png"
    run rc mirror "$S" "$D"; [ "$status" -eq 10 ]
    [ "$(cat "$D/a.png")" = three ]
    [ ! -e "$D/b c.png" ]
    [ "$(tmps "$D")" = 0 ]
}

@test "mirror: links, hard links, FIFOs, directories, dot names, names off the pattern and files over the cap are left out" {
    echo ok > "$S/20261021T120000Z-a1b2c3.md"; echo secret > "$T/outside"
    ln -s "$T/outside" "$S/20261021T120001Z-a1b2c3.md"
    echo h > "$S/20261021T120002Z-a1b2c3.md"; ln "$S/20261021T120002Z-a1b2c3.md" "$T/another-name"
    mkfifo "$S/20261021T120003Z-a1b2c3.md"; mkdir "$S/20261021T120004Z-a1b2c3.md"
    echo x > "$S/.20261021T120005Z-a1b2c3.md"; echo x > "$S/notes.md"
    head -c 2000 /dev/zero > "$S/20261021T120006Z-a1b2c3.md"
    run rc --cap 1000 --match '[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}\.md' mirror "$S" "$D"
    [ "$status" -eq 10 ] || { echo "$output"; return 1; }
    [ "$(ls -A "$D")" = "20261021T120000Z-a1b2c3.md" ]
    [[ "$output" == *"7 name(s)"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *notes* && "$output" != *a1b2c3* ]]            # counted, never named
}

@test "mirror: a source that can't be listed removes nothing" {
    echo keep > "$D/a"
    run rc mirror "$T/nosuch" "$D"; [ "$status" -eq 3 ]; [ "$(cat "$D/a")" = keep ]
    mkdir "$S/closed"; chmod 000 "$S/closed"
    run rc mirror "$S/closed" "$D"; chmod 700 "$S/closed"
    [ "$status" -eq 5 ]; [ "$(cat "$D/a")" = keep ]
}

@test "move: each plain file moves once; what is already there, or isn't a plain file under the cap, is dropped; the source ends empty" {
    A=20261021T120000Z-a1b2c3 B=20261021T120001Z-bbbbbb
    echo qa > "$S/$A.json"; echo qb > "$S/$B.json"; echo first > "$D/$B.json"; echo secret > "$T/outside"
    ln -s "$T/outside" "$S/20261021T120002Z-cccccc.json"; mkdir "$S/20261021T120003Z-dddddd.json"; echo x > "$S/20261021T120003Z-dddddd.json/f"
    echo junk > "$S/notes.txt"; head -c 5000 /dev/zero > "$S/20261021T120004Z-eeeeee.json"
    echo h > "$S/20261021T120005Z-ffffff.json"; ln "$S/20261021T120005Z-ffffff.json" "$T/held-open"
    run rc --cap 1000 --match '[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}\.json' move "$S" "$D"
    [ "$status" -eq 10 ] || { echo "$output"; return 1; }
    [ -z "$(ls -A "$S")" ] || { ls -la "$S"; return 1; }
    [ "$(ls -A "$D" | sort | tr '\n' ,)" = "$A.json,$B.json," ]
    [ "$(cat "$D/$A.json")" = qa ]
    [ "$(cat "$D/$B.json")" = first ]       # never over the one that was there
    [ "$(stat -c %a "$D/$A.json")" = 640 ]
    [ "$(cat "$T/outside")" = secret ]
    [ "$(cat "$T/held-open")" = h ]
    run rc move "$S" "$D"; [ "$status" -eq 0 ]
}

@test "move: a write in progress (a dot name) is left for the next pass; one left by a crash goes after an hour, whatever its mtime says" {
    echo part > "$S/.x.tmp-1"; touch -d '2 hours ago' "$S/.x.tmp-1"     # its mtime is its writer's to set: not what counts
    run rc move "$S" "$D"; [ "$status" -eq 0 ]
    [ -f "$S/.x.tmp-1" ]
    echo old > "$S/.y.tmp-2"; touch -d '2099-01-01' "$S/.y.tmp-2"
    run pyrc 'rc.STALE_TMP = -1' move "$S" "$D"; [ "$status" -eq 10 ]   # the hour has passed for both
    [ -z "$(ls -A "$S")" ]
    # not for ever either way: a dot name over the cap, one that isn't a file, and any past the first 16 go at once
    head -c 5000 /dev/zero > "$S/.big"; mkdir "$S/.dir"; echo x > "$S/.dir/f"; ln -s /etc/passwd "$S/.link"
    run rc --cap 1000 move "$S" "$D"; [ "$status" -eq 10 ]
    [ -z "$(ls -A "$S")" ]
    for i in $(seq 40); do : > "$S/.w$i"; done
    run rc move "$S" "$D"; [ "$status" -eq 10 ]
    [ "$(ls -A "$S" | wc -l)" = 16 ]
    run rc move "$S" "$D"; [ "$status" -eq 0 ]
    [ -z "$(ls -A "$D")" ]
}

@test "usage: --loop only with mirror or move; an unknown command, a bad cap or mode is an error" {
    run rc --loop 1 file "$S" a "$D"; [ "$status" -eq 5 ]
    run rc nope "$S" "$D"; [ "$status" -eq 5 ]
    run rc --cap -1 mirror "$S" "$D"; [ "$status" -eq 5 ]
    run rc --mode 1640 mirror "$S" "$D"; [ "$status" -eq 5 ]
    echo a > "$S/a"
    ( rc --loop 1 mirror "$S" "$D" & p=$!; sleep 2.5; echo b > "$S/b"; sleep 2; kill "$p" ) 2>/dev/null
    [ -f "$D/a" ]
    [ -f "$D/b" ]
}

# ---- agents/lib/agent-relay ---------------------------------------------------------------------

relay_env() {
    export AIRLOCK_AGENTS_ENV="$T/agents.env" AGENTS_WEB_COPY="$REPO/lib/relay-copy"
    I="$T/inbox"; Q="$T/q"; B="$Q/box/agent"
    # (the operator's and the guard's uid are ours here, unless a test says otherwise)
    printf '%s\n' AGENTS_OPERATOR=alice "AGENTS_OPERATOR_UID=${RELAY_OP_UID:-$(id -u)}" AGENTS_AGENT=agent \
        "AGENTS_GUARD_UID=${RELAY_GUARD_UID:-$(id -u)}" "AGENTS_INBOX=$I" "AGENTS_QUEUE=${1-$Q}" > "$AIRLOCK_AGENTS_ENV"
    mkdir -p "$I/pastes" "$I/box/pastes" "$Q/requests" "$Q/answers" "$B/requests" "$B/answers"
    relay() { bash "$REPO/agents/lib/agent-relay"; }
}

@test "agent-relay: pastes and answers reach the agent's own dirs, its questions the queue; what goes at the source goes in the copy" {
    relay_env; ID=20261021T120000Z-a1b2c3
    echo png > "$I/pastes/20261021-120000123.png"; echo "by hand" > "$I/pastes/Screenshot 2026-10-21.png"
    echo answer > "$Q/answers/$ID.md"; echo '{"q": 1}' > "$B/requests/$ID.json"
    chmod 0777 "$B/requests"                                    # a box opened its own dir: closed again
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    cmp "$I/pastes/Screenshot 2026-10-21.png" "$I/box/pastes/Screenshot 2026-10-21.png"
    cmp "$Q/answers/$ID.md" "$B/answers/$ID.md"
    [ "$(cat "$Q/requests/$ID.json")" = '{"q": 1}' ]
    [ "$(stat -c %a "$Q/requests/$ID.json")" = 640 ]
    [ -z "$(ls -A "$B/requests")" ]
    [ "$(stat -c %a "$B/requests")" = 700 ]
    rm "$I/pastes/20261021-120000123.png" "$Q/answers/$ID.md"
    run relay; [ "$status" -eq 0 ]
    [ ! -e "$I/box/pastes/20261021-120000123.png" ]
    [ ! -e "$B/answers/$ID.md" ]
    [ -f "$I/box/pastes/Screenshot 2026-10-21.png" ]
    [ -f "$Q/requests/$ID.json" ]                               # the queue's request is not the relay's to remove
}

@test "agent-relay: a question never replaces one in the queue; anything else a box left in requests/ is removed, nothing followed" {
    relay_env; ID=20261021T120000Z-a1b2c3
    echo theirs > "$Q/requests/$ID.json"; echo mine > "$B/requests/$ID.json"
    echo secret > "$T/outside"; ln -s "$T/outside" "$B/requests/20261021T120001Z-bbbbbb.json"
    mkdir -p "$B/requests/deep/er"; ln -s "$Q/answers" "$B/requests/deep/er/out"; echo x > "$B/requests/notes"
    head -c 20000 /dev/zero > "$B/requests/20261021T120002Z-cccccc.json"      # too long for the check: it still arrives, to fail there
    head -c 2000000 /dev/zero > "$B/requests/20261021T120003Z-dddddd.json"    # over what the relay takes at all
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$Q/requests/$ID.json")" = theirs ]
    [ "$(ls -A "$Q/requests" | sort | tr '\n' ' ')" = "$ID.json 20261021T120002Z-cccccc.json " ]
    [[ "$output" == *"dropped"* ]]                              # said (the unit's journal), by count
    [ -z "$(ls -A "$B/requests")" ]
    [ "$(cat "$T/outside")" = secret ]
    [ -d "$Q/answers" ]
}

@test "agent-relay: without web research only the pastes; a missing own dir fails the run and says which" {
    relay_env ""
    echo png > "$I/pastes/a.png"; echo '{}' > "$B/requests/20261021T120000Z-a1b2c3.json"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$I/box/pastes/a.png" ]
    [ -f "$B/requests/20261021T120000Z-a1b2c3.json" ]
    [ -z "$(ls -A "$Q/requests")" ]
    rmdir "$I/box/pastes" 2>/dev/null || rm -rf "$I/box/pastes"
    run relay; [ "$status" -eq 1 ]; [[ "$output" == *"no $I/box/pastes"* ]]
    relay_env; rm -rf "$B/answers"; ln -s "$Q/answers" "$B/answers"     # a link where its own dir should be
    run relay; [ "$status" -eq 1 ]; [[ "$output" == *"no $B/requests and answers"* ]]
}

@test "agent-relay: a paste over 100 MiB is left out and said, the rest still arrive" {
    relay_env ""
    truncate -s $((100 * 1024 * 1024 + 1)) "$I/pastes/huge.bin"; echo ok > "$I/pastes/small.png"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$I/box/pastes/small.png" ]
    [ ! -e "$I/box/pastes/huge.bin" ]
    [[ "$output" == *"1 name(s)"* ]]
}

@test "exit codes tell the source's doing (2, 3) from everything else (5): a destination that is missing, not a directory or not writable" {
    echo x > "$S/a"; mkdir "$S/r"; echo x > "$S/r/f"; : > "$T/file"; mkdir "$T/ro"; chmod 0555 "$T/ro"
    for dst in "$T/nosuch" "$T/file" "$T/ro"; do
        run rc file "$S" a "$dst"; [ "$status" -eq 5 ] || { echo "file -> $dst: $status $output"; return 1; }
        run rc dir "$S" r "$dst"; [ "$status" -eq 5 ] || { echo "dir -> $dst: $status $output"; return 1; }
        run rc mirror "$S" "$dst"; [ "$status" -eq 5 ] || { echo "mirror -> $dst: $status $output"; return 1; }
    done
    chmod 0755 "$T/ro"
    ln -s /etc/passwd "$S/l"; run rc file "$S" l "$D"; [ "$status" -eq 2 ]
    run rc file "$S" nope "$D"; [ "$status" -eq 3 ]
}

# ---- what the review found --------------------------------------------------------------------

@test "--owner: only files of the accounts that write the source are taken, judged on the open file; a directory of someone else's is refused whole" {
    me="$(id -u)"; echo mine > "$S/a"; mkdir "$S/r"; echo x > "$S/r/f"
    run rc --owner 4242 file "$S" a "$D"; [ "$status" -eq 2 ]
    [[ "$output" == *"not owned by an account that writes there"* ]]
    [ ! -e "$D/a" ]
    run rc --owner "4242,$me" file "$S" a "$D"; [ "$status" -eq 0 ]
    [ "$(cat "$D/a")" = mine ]
    run rc --owner 4242 dir "$S" r "$D"; [ "$status" -eq 2 ]
    [ ! -e "$D/r" ]
    run rc --owner "$me" dir "$S" r "$D"; [ "$status" -eq 0 ]
    mkdir "$T/m" "$T/q"
    run rc --owner 4242 mirror "$S" "$T/m"; [ "$status" -eq 0 ]
    [ -z "$(ls -A "$T/m")" ]
    run rc --owner 4242 move "$S" "$T/q"; [ "$status" -eq 10 ]             # dropped, not moved
    [ -z "$(ls -A "$T/q")" ]
    [ ! -e "$S/a" ]
    for bad in x 1,x -1 '' 5-3 1-; do run rc --owner "$bad" mirror "$S" "$D"; [ "$status" -eq 5 ] || { echo "'$bad': $status"; return 1; }; done
    # a range (an account's subordinate ids, for what its boxes wrote): inside it is taken, outside not
    echo ranged > "$S/b"
    run rc --owner "1,$((me + 1))-$((me + 9))" file "$S" b "$D"; [ "$status" -eq 2 ]
    run rc --owner "1,$((me > 3 ? me - 3 : 0))-$((me + 9))" file "$S" b "$D"; [ "$status" -eq 0 ]
    # the hard-link race the link count can't close (link, open, unlink: one link again by the
    # time it is counted): the owner of the open file is still the other account's
    echo SECRET > "$T/outside"; ln "$T/outside" "$S/h"
    run pyrc 'real = rc.os.fstat
class St:
    def __init__(self, st): self.st = st
    def __getattr__(self, k): return 1 if k == "st_nlink" else 4242 if k == "st_uid" else getattr(self.st, k)
rc.os.fstat = lambda fd: St(real(fd))' --owner "$me" file "$S" h "$D"
    [ "$status" -eq 2 ]
    [ ! -e "$D/h" ]
}

@test "move: nothing a box leaves in the source stops the rest: a closed directory, a read-only one, a tree deeper than the descriptor limit" {
    A=20261021T120000Z-a1b2c3 B=20261021T120001Z-bbbbbb
    mkdir "$S/a-closed"; echo x > "$S/a-closed/f"; chmod 000 "$S/a-closed"
    mkdir -p "$S/b-ro/sub"; echo x > "$S/b-ro/sub/f"; chmod 500 "$S/b-ro/sub" "$S/b-ro"
    ( cd "$S" && d=deep && mkdir "$d" && cd "$d" && for i in $(seq 300); do mkdir d && cd d; done && echo x > f )
    echo qa > "$S/$A.json"; echo qb > "$S/$B.json"
    run bash -c "ulimit -n 64; timeout 120 python3 -I '$REPO/lib/relay-copy' --match '[0-9TZ-]+[0-9a-f]{6}\\.json' move '$S' '$D'"
    [ "$status" -eq 10 ] || { echo "$status $output"; return 1; }
    [ -z "$(ls -A "$S")" ] || { ls -la "$S"; return 1; }
    [ "$(ls -A "$D" | sort | tr '\n' ,)" = "$A.json,$B.json," ]
    # one that can't be removed at all is counted, the entries before and after it still move,
    # and the exit says so (5)
    echo q1 > "$S/20261021T120002Z-cccccc.json"; echo junk > "$S/20261021T120005Z-bad"; echo q9 > "$S/20261021T120009Z-dddddd.json"
    run pyrc 'real, ls = rc.remove, rc.os.listdir
def remove(dirfd, name, until=None):
    if name.endswith("-bad"): raise PermissionError(13, "Permission denied")
    return real(dirfd, name, until)
rc.remove = remove
rc.os.listdir = lambda fd: sorted(ls(fd))' --match '[0-9TZ-]+[0-9a-f]{6}\.json' move "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    [ -f "$D/20261021T120002Z-cccccc.json" ]
    [ -f "$D/20261021T120009Z-dddddd.json" ]
    [ "$(ls -A "$S")" = 20261021T120005Z-bad ]
}

@test "mirror: a long name in another script is copied like any other; one file that can't be written doesn't stop the rest or the removals" {
    long="$(printf 'é%.0s' $(seq 120)).png"                          # 244 bytes: no room for a suffix
    echo img > "$S/$long"; echo ok > "$S/ok.png"; echo stale > "$D/stale"
    run rc mirror "$S" "$D"; [ "$status" -eq 10 ] || { echo "$status $output"; return 1; }
    [ "$(cat "$D/$long")" = img ]
    [ -f "$D/ok.png" ]
    [ ! -e "$D/stale" ]
    echo new > "$S/b.png"; echo old > "$D/gone"
    run pyrc 'real = rc.write_temp
def write_temp(src, dstfd, cap, mode, mtime_ns=None):
    if rc.os.fstat(src).st_size == 4: raise OSError(28, "No space left on device")
    return real(src, dstfd, cap, mode, mtime_ns)
rc.write_temp = write_temp' mirror "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    [ ! -e "$D/gone" ]
    [ ! -e "$D/b.png" ]
    run rc mirror "$S" "$D"; [ "$status" -eq 10 ]
    [ "$(cat "$D/b.png")" = new ]
}

@test "mirror: a source rewritten to the same size and mtime is still copied again (its change time tells)" {
    echo aaa > "$S/a"; run rc mirror "$S" "$D"; [ "$status" -eq 10 ]
    cp -p "$S/a" "$T/ref"; sleep 0.02; echo bbb > "$S/a"; touch -r "$T/ref" "$S/a"
    run rc mirror "$S" "$D"; [ "$status" -eq 10 ]
    [ "$(cat "$D/a")" = bbb ]
    run rc mirror "$S" "$D"; [ "$status" -eq 0 ]
}

@test "mirror: a listing that fails removes nothing" {
    echo keep > "$D/a"; echo x > "$S/b"
    run pyrc 'real = rc.os.listdir
calls = []
def listdir(fd):
    calls.append(fd)
    if len(calls) == 1: raise OSError(5, "Input/output error")
    return real(fd)
rc.os.listdir = listdir' mirror "$S" "$D"
    [ "$status" -eq 5 ]
    [ "$(cat "$D/a")" = keep ]
    [ ! -e "$D/b" ]
}

@test "where the kernel has no rename-without-replace: a file is linked into place, a directory renamed after a look; never over an existing name" {
    nor='rc.rename_new = lambda *a: False'
    echo one > "$S/a"; mkdir "$S/r"; echo x > "$S/r/f"
    run pyrc "$nor" file "$S" a "$D"; [ "$status" -eq 0 ]
    [ "$(cat "$D/a")" = one ]
    [ "$(stat -c %h:%a "$D/a")" = 1:640 ]
    [ "$(tmps "$D")" = 0 ]
    echo two > "$S/a"
    run pyrc "$nor" file "$S" a "$D"; [ "$status" -eq 4 ]
    [ "$(cat "$D/a")" = one ]
    echo keep > "$T/outside"; ln -s "$T/outside" "$D/l"; echo three > "$S/l"
    run pyrc "$nor" file "$S" l "$D"; [ "$status" -eq 4 ]
    [ "$(cat "$T/outside")" = keep ]
    run pyrc "$nor" dir "$S" r "$D"; [ "$status" -eq 0 ]
    [ -f "$D/r/f" ]
    echo y > "$S/r/f"
    run pyrc "$nor" dir "$S" r "$D"; [ "$status" -eq 4 ]
    [ "$(cat "$D/r/f")" = x ]
    mkdir "$T/q" "$T/o"; echo first > "$T/q/n"; echo second > "$T/o/n"; echo fresh > "$T/o/m"
    run pyrc "$nor" move "$T/o" "$T/q"; [ "$status" -eq 10 ]
    [ "$(cat "$T/q/n")" = first ]
    [ "$(cat "$T/q/m")" = fresh ]
    [ "$(tmps "$D")" = 0 ]
    [ "$(tmps "$T/q")" = 0 ]
    # and the call itself, where there is one: a new name lands, an existing one is refused
    echo real > "$S/z"; run rc file "$S" z "$D"; [ "$status" -eq 0 ]
    run rc file "$S" z "$D"; [ "$status" -eq 4 ]
}

@test "a copy that is ended by a signal leaves no temporary file; one a kill left behind goes after an hour, and nothing else does" {
    head -c 3000000 /dev/zero > "$S/big"
    run pyrc 'import signal
real = rc.os.read
def read(fd, n):
    data = real(fd, n)
    rc.os.kill(rc.os.getpid(), signal.SIGTERM)
    return data
rc.os.read = read' --cap 4000000 file "$S" big "$D"
    [ "$status" -eq 143 ] || { echo "$status $output"; return 1; }
    [ -z "$(ls -A "$D")" ]
    : > "$D/.relay-0123456789abcdef.tmp"; mkdir "$D/.relay-fedcba9876543210.tmp"; : > "$D/.relay-fedcba9876543210.tmp/f"
    : > "$D/.other"; : > "$D/.relay-short.tmp"; echo x > "$S/a"
    run rc file "$S" a "$D"; [ "$status" -eq 0 ]                               # fresh: left alone
    [ -e "$D/.relay-0123456789abcdef.tmp" ]
    run pyrc 'rc.STALE_TMP = -1' file --replace "$S" a "$D"; [ "$status" -eq 0 ]
    [ "$(ls -A "$D" | sort | tr '\n' ,)" = ".other,.relay-short.tmp,a," ]
}

@test "arguments: a bad pattern, a name that looks like an option, and options after -- are an error, never a traceback" {
    echo x > "$S/a"; echo x > "$S/-x"
    run rc --match '(' mirror "$S" "$D"; [ "$status" -eq 5 ]
    [[ "$output" != *Traceback* ]]
    run rc file -- "$S" -x "$D"; [ "$status" -eq 5 ]
    [ -z "$(ls -A "$D")" ]
    run rc mirror -- "$S" "$D"; [ "$status" -eq 10 ]                           # in a mirror it is a name like any other
    [ -f "$D/-x" ]
}

@test "agent-relay: answers by their id only and its alone; a step that fails fails the run after the others ran; it goes on until a pass changes nothing" {
    relay_env; ID=20261021T120000Z-a1b2c3
    echo answer > "$Q/answers/$ID.md"; echo notes > "$Q/answers/notes.md"; echo x > "$Q/answers/$ID.md.bak"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(ls -A "$B/answers")" = "$ID.md" ]
    [ "$(stat -c %a "$B/answers/$ID.md")" = 600 ]
    # the queue's requests/ can't be written: the question stays for the next run, the pastes still arrive
    echo '{}' > "$B/requests/$ID.json"; echo png > "$I/pastes/a.png"; chmod 0555 "$Q/requests"
    run relay; chmod 0755 "$Q/requests"
    [ "$status" -eq 1 ] || { echo "$status $output"; return 1; }
    [[ "$output" == *"the questions failed"* ]]
    [ -f "$B/requests/$ID.json" ]
    [ -f "$I/box/pastes/a.png" ]
    run relay; [ "$status" -eq 0 ]
    [ -f "$Q/requests/$ID.json" ]
    # passes: a copier that reports a change twice, then none: three passes of three steps, no more
    cat > "$T/copy10" <<PY
import os, sys
n = int(open("$T/n").read()) if os.path.exists("$T/n") else 0
open("$T/n", "w").write(str(n + 1))
sys.exit(10 if n < 6 else 0)
PY
    AGENTS_WEB_COPY="$T/copy10" run relay; [ "$status" -eq 0 ]
    [ "$(cat "$T/n")" = 9 ]
    # and it never spins: one that always reports a change ends after 20 passes
    printf 'import sys\nopen("%s", "a").write("x")\nsys.exit(10)\n' "$T/always" > "$T/copyalways"
    AGENTS_WEB_COPY="$T/copyalways" run relay; [ "$status" -eq 0 ]
    [ "$(wc -c < "$T/always")" = 60 ]
}

@test "agent-relay: only the operator's pastes, the guard's answers and its own questions are taken" {
    relay_env; ID=20261021T120000Z-a1b2c3
    echo png > "$I/pastes/a.png"; echo answer > "$Q/answers/$ID.md"; echo '{}' > "$B/requests/$ID.json"
    RELAY_OP_UID=4242 RELAY_GUARD_UID=4242 relay_env                 # the pastes and answers here are nobody's it knows
    run relay
    [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
    [ -z "$(ls -A "$I/box/pastes")" ]
    [ -z "$(ls -A "$B/answers")" ]
    [ -f "$Q/requests/$ID.json" ]                                    # its own questions go by its real uid: moved
    relay_env; run relay; [ "$status" -eq 0 ]
    [ -f "$I/box/pastes/a.png" ]
    [ -f "$B/answers/$ID.md" ]
}

@test "move: a directory chain thousands deep goes in linear time; one that keeps growing ends the entry, not the pass" {
    python3 -I -c 'import os, sys
os.chdir(sys.argv[1]); os.mkdir("deep"); os.chdir("deep")
for _ in range(8000): os.mkdir("d"); os.chdir("d")
open("f", "w").close()' "$S"
    echo q > "$S/20261021T120000Z-a1b2c3.json"
    run bash -c "ulimit -n 32; timeout 30 python3 -I '$REPO/lib/relay-copy' move '$S' '$D'"
    [ "$status" -eq 10 ] || { echo "$status $output"; return 1; }
    [ -z "$(ls -A "$S")" ]
    [ -f "$D/20261021T120000Z-a1b2c3.json" ]
    # no time left for a tree (as one that grows faster than it is emptied): that entry fails, the question still moves
    mkdir -p "$S/grow/a/b"; echo q > "$S/20261021T120001Z-bbbbbb.json"
    run pyrc 'rc.TREE_SECONDS = -1' move "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    [ -f "$D/20261021T120001Z-bbbbbb.json" ]
    run rc move "$S" "$D"; [ "$status" -eq 10 ]
    [ -z "$(ls -A "$S")" ]
    # nor more directories than the limit in one entry; the next pass goes on where it ended
    mkdir -p "$S/many/a" "$S/many/b" "$S/many/c"
    run pyrc 'rc.TREE_STEPS = 2' move "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    run rc move "$S" "$D"; [ "$status" -eq 10 ]
    [ -z "$(ls -A "$S")" ]
    # and all the removals of a pass share one budget: none left, every entry fails at once, nothing hangs
    mkdir -p "$S/p1/a" "$S/p2/a"; echo q > "$S/20261021T120002Z-cccccc.json"
    run pyrc 'rc.PASS_SECONDS = -1' move "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    [ -f "$D/20261021T120002Z-cccccc.json" ]
    [ -d "$S/p1" ]
}

@test "removal follows nothing and never reads a failure as done: a link inside a tree, a closed tree, no /proc" {
    mkdir -p "$T/outside/keep" "$S/t/sub"; echo secret > "$T/outside/keep/f"; chmod 500 "$T/outside"
    ln -s "$T/outside" "$S/t/link"; ln -s "$T/outside/keep" "$S/t/sub/link2"
    mkdir -p "$S/t/sub/a/b"; echo x > "$S/t/sub/a/b/f"; chmod 000 "$S/t/sub/a/b" "$S/t/sub/a" "$S/t/sub"   # closed at every level
    run rc move "$S" "$D"; [ "$status" -eq 10 ] || { echo "$status $output"; return 1; }
    [ -z "$(ls -A "$S")" ]
    [ "$(cat "$T/outside/keep/f")" = secret ]
    [ "$(stat -c %a "$T/outside")" = 500 ]
    chmod 700 "$T/outside"
    # where there is no /proc to reopen a directory through: the entry is not removed, and that is said (5), not "dropped"
    mkdir "$S/dir"; echo x > "$S/dir/f"
    run pyrc 'real_open, real_chmod = rc.os.open, rc.os.chmod
def op(path, flags, mode=0o777, *, dir_fd=None):
    if isinstance(path, str) and path.startswith("/proc/"): raise FileNotFoundError(2, "No such file or directory")
    return real_open(path, flags, mode, dir_fd=dir_fd)
def ch(path, mode, **kw):
    if isinstance(path, str) and path.startswith("/proc/"): raise FileNotFoundError(2, "No such file or directory")
    return real_chmod(path, mode, **kw)
rc.os.open, rc.os.chmod = op, ch' move "$S" "$D"
    [ "$status" -eq 5 ] || { echo "$status $output"; return 1; }
    [ -f "$S/dir/f" ]
}

@test "leftovers of a killed copy are swept by every kind of copy, and only our own: move, dir; never another account's" {
    stale=.relay-0123456789abcdef.tmp
    mkdir "$T/q" "$T/dd" "$S/r"; echo x > "$S/r/f"; echo q > "$S/n"
    : > "$T/q/$stale"; : > "$T/dd/$stale"; : > "$D/$stale"
    run pyrc 'rc.STALE_TMP = -1' dir "$S" r "$T/dd"; [ "$status" -eq 0 ]
    [ ! -e "$T/dd/$stale" ]
    rm -rf "$S/r"
    run pyrc 'rc.STALE_TMP = -1' move "$S" "$T/q"; [ "$status" -eq 10 ]
    [ ! -e "$T/q/$stale" ]
    # one that isn't ours (another writer of a shared destination left it): not ours to remove
    echo x > "$S/a"
    run pyrc 'rc.STALE_TMP = -1; rc.os.geteuid = lambda: 4242' file "$S" a "$D"; [ "$status" -eq 0 ]
    [ -e "$D/$stale" ]
}

@test "dir: a directory that isn't its writer's is refused though its files are; --loop goes on after a pass that failed" {
    mkdir "$S/r"; echo x > "$S/r/f"
    run pyrc 'import stat as st_mod
real = rc.os.fstat
class St:
    def __init__(self, st): self.st = st
    def __getattr__(self, k): return 4242 if k == "st_uid" and st_mod.S_ISDIR(self.st.st_mode) else getattr(self.st, k)
rc.os.fstat = lambda fd: St(real(fd))' --owner "$(id -u)" dir "$S" r "$D"
    [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
    [ ! -e "$D/r" ]
    ( rc --loop 1 mirror "$T/later" "$D" 2>/dev/null & p=$!; sleep 1.5; mkdir "$T/later"; echo b > "$T/later/b"; sleep 2.5; kill "$p" ) 2>/dev/null
    [ -f "$D/b" ]
}

@test "agent-relay: the answers come before the questions (nothing a box left in requests/ holds them up); no uid for the operator, no run" {
    relay_env
    printf 'import sys\nopen("%s", "a").write(" ".join(a for a in sys.argv[1:] if a in ("mirror", "move") or a.endswith(("/pastes", "/answers", "/requests"))) + "\\n")\n' "$T/order" > "$T/copylog"
    AGENTS_WEB_COPY="$T/copylog" run relay; [ "$status" -eq 0 ]
    [ "$(sed -n 1p "$T/order")" = "mirror $I/pastes $I/box/pastes" ]
    [ "$(sed -n 2p "$T/order")" = "mirror $Q/answers $B/answers" ]
    [ "$(sed -n 3p "$T/order")" = "move $B/requests $Q/requests" ]
    sed -i '/^AGENTS_OPERATOR_UID=/d' "$AIRLOCK_AGENTS_ENV"; : > "$T/order"
    AGENTS_WEB_COPY="$T/copylog" run relay
    [ "$status" -eq 1 ]
    [[ "$output" == *"names no uid for alice"* ]]
    [ ! -s "$T/order" ]
    # nor with root's uid, or no guard uid while there is a queue
    for bad in "AGENTS_OPERATOR_UID=0" "AGENTS_OPERATOR_UID=1000,0-4294967295" "AGENTS_GUARD_UID="; do
        relay_env; sed -i "/^${bad%%=*}=/d" "$AIRLOCK_AGENTS_ENV"; echo "$bad" >> "$AIRLOCK_AGENTS_ENV"
        AGENTS_WEB_COPY="$T/copylog" run relay
        [ "$status" -eq 1 ] || { echo "$bad: $status $output"; return 1; }
        [ ! -s "$T/order" ]
    done
}
