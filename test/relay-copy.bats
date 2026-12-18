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
    tmps() { find "$1" -name '.*' -mindepth 1 | wc -l; }      # temporary names left behind
}

@test "file: a plain file is copied 0640 by default, with the mode asked for otherwise; the source stays" {
    printf 'hello\n' > "$S/a.txt"; chmod 0600 "$S/a.txt"
    run rc file "$S" a.txt "$D"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$D/a.txt")" = hello ] && [ "$(stat -c %a "$D/a.txt")" = 640 ] && [ -f "$S/a.txt" ]
    (umask 0; rc --mode 600 file "$S" a.txt "$T") ; [ "$(stat -c %a "$T/a.txt")" = 600 ]   # set, not left to the umask
    [ "$(tmps "$D")" = 0 ]
    run rc --mode 755 file "$S" a.txt "$D"; [ "$status" -eq 2 ]                # no execute bits
}

@test "file: a name that is there is never replaced (exit 4), unless asked to" {
    echo one > "$S/a"; echo old > "$D/a"
    run rc file "$S" a "$D"; [ "$status" -eq 4 ]; [ "$(cat "$D/a")" = old ]
    run rc file --replace "$S" a "$D"; [ "$status" -eq 0 ]; [ "$(cat "$D/a")" = one ]
    # a link under the name is not followed either way: the copy takes the link's place, or leaves it
    echo keep > "$T/outside"; rm "$D/a"; ln -s "$T/outside" "$D/a"
    run rc file "$S" a "$D"; [ "$status" -eq 4 ]; [ "$(cat "$T/outside")" = keep ]
    run rc file --replace "$S" a "$D"; [ "$status" -eq 0 ]
    [ ! -L "$D/a" ] && [ "$(cat "$D/a")" = one ] && [ "$(cat "$T/outside")" = keep ]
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
        [ "$status" -eq 2 ] || { echo "'$n': $status $output"; return 1; }
    done
    [ -z "$(ls -A "$D")" ]
}

@test "file: the source and destination directories themselves may not be links" {
    echo x > "$S/a"; ln -s "$S" "$T/slink"; ln -s "$D" "$T/dlink"
    run rc file "$T/slink" a "$D"; [ "$status" -eq 2 ]
    run rc file "$S" a "$T/dlink"; [ "$status" -eq 2 ]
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
    rc.write_temp(src, dst, "grows", 4096, 0o640)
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
    [ "$(stat -c %a "$D/r")" = 750 ] && [ "$(stat -c %a "$D/r/report.md")" = 640 ] && [ "$(cat "$D/r/meta.json")" = b ]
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
    [ "$(cat "$D/b c.png")" = two ] && [ "$(stat -c %a "$D/a.png")" = 600 ]
    run rc --mode 600 mirror "$S" "$D"; [ "$status" -eq 0 ]
    # a source replaced under the same name is copied again; one removed goes
    sleep 0.01; echo three > "$S/a.png"; rm "$S/b c.png"
    run rc mirror "$S" "$D"; [ "$status" -eq 10 ]
    [ "$(cat "$D/a.png")" = three ] && [ ! -e "$D/b c.png" ]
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
    [ "$status" -eq 2 ]; [ "$(cat "$D/a")" = keep ]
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
    [ "$(cat "$D/$A.json")" = qa ] && [ "$(cat "$D/$B.json")" = first ]       # never over the one that was there
    [ "$(stat -c %a "$D/$A.json")" = 640 ] && [ "$(cat "$T/outside")" = secret ] && [ "$(cat "$T/held-open")" = h ]
    run rc move "$S" "$D"; [ "$status" -eq 0 ]
}

@test "move: a write in progress (a dot name) is left for the next pass; one left by a crash goes after an hour" {
    echo part > "$S/.x.tmp-1"; echo old > "$S/.y.tmp-2"; touch -d '2 hours ago' "$S/.y.tmp-2"
    run rc move "$S" "$D"; [ "$status" -eq 10 ]
    [ -f "$S/.x.tmp-1" ] && [ ! -e "$S/.y.tmp-2" ] && [ -z "$(ls -A "$D")" ]
    run rc move "$S" "$D"; [ "$status" -eq 0 ]
}

@test "usage: --loop only with mirror or move; an unknown command, a bad cap or mode is an error" {
    run rc --loop 1 file "$S" a "$D"; [ "$status" -eq 2 ]
    run rc nope "$S" "$D"; [ "$status" -eq 2 ]
    run rc --cap -1 mirror "$S" "$D"; [ "$status" -eq 2 ]
    run rc --mode 1640 mirror "$S" "$D"; [ "$status" -eq 2 ]
    echo a > "$S/a"
    ( rc --loop 1 mirror "$S" "$D" & p=$!; sleep 2.5; echo b > "$S/b"; sleep 2; kill "$p" ) 2>/dev/null
    [ -f "$D/a" ] && [ -f "$D/b" ]
}

# ---- agents/lib/agent-relay ---------------------------------------------------------------------

relay_env() {
    export AIRLOCK_AGENTS_ENV="$T/agents.env" AGENTS_WEB_COPY="$REPO/lib/relay-copy"
    I="$T/inbox"; Q="$T/q"; B="$Q/box/agent"
    printf '%s\n' AGENTS_OPERATOR=alice AGENTS_AGENT=agent "AGENTS_INBOX=$I" "AGENTS_QUEUE=${1-$Q}" > "$AIRLOCK_AGENTS_ENV"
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
    [ "$(cat "$Q/requests/$ID.json")" = '{"q": 1}' ] && [ "$(stat -c %a "$Q/requests/$ID.json")" = 640 ] && [ -z "$(ls -A "$B/requests")" ]
    [ "$(stat -c %a "$B/requests")" = 700 ]
    rm "$I/pastes/20261021-120000123.png" "$Q/answers/$ID.md"
    run relay; [ "$status" -eq 0 ]
    [ ! -e "$I/box/pastes/20261021-120000123.png" ] && [ ! -e "$B/answers/$ID.md" ] && [ -f "$I/box/pastes/Screenshot 2026-10-21.png" ]
    [ -f "$Q/requests/$ID.json" ]                               # the queue's request is not the relay's to remove
}

@test "agent-relay: a question never replaces one in the queue; anything else a box left in requests/ is removed, nothing followed" {
    relay_env; ID=20261021T120000Z-a1b2c3
    echo theirs > "$Q/requests/$ID.json"; echo mine > "$B/requests/$ID.json"
    echo secret > "$T/outside"; ln -s "$T/outside" "$B/requests/20261021T120001Z-bbbbbb.json"
    mkdir -p "$B/requests/deep/er"; ln -s "$Q/answers" "$B/requests/deep/er/out"; echo x > "$B/requests/notes"
    head -c 20000 /dev/zero > "$B/requests/20261021T120002Z-cccccc.json"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$Q/requests/$ID.json")" = theirs ] && [ "$(ls -A "$Q/requests")" = "$ID.json" ]
    [ -z "$(ls -A "$B/requests")" ] && [ "$(cat "$T/outside")" = secret ] && [ -d "$Q/answers" ]
}

@test "agent-relay: without web research only the pastes; a missing own dir fails the run and says which" {
    relay_env ""
    echo png > "$I/pastes/a.png"; echo '{}' > "$B/requests/20261021T120000Z-a1b2c3.json"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$I/box/pastes/a.png" ] && [ -f "$B/requests/20261021T120000Z-a1b2c3.json" ] && [ -z "$(ls -A "$Q/requests")" ]
    rmdir "$I/box/pastes" 2>/dev/null || rm -rf "$I/box/pastes"
    run relay; [ "$status" -eq 1 ]; [[ "$output" == *"no $I/box/pastes"* ]]
    relay_env; rm -rf "$B/answers"; ln -s "$Q/answers" "$B/answers"     # a link where its own dir should be
    run relay; [ "$status" -eq 1 ]; [[ "$output" == *"no $B/requests and answers"* ]]
}

@test "agent-relay: a paste over 100 MiB is left out and said, the rest still arrive" {
    relay_env ""
    truncate -s $((100 * 1024 * 1024 + 1)) "$I/pastes/huge.bin"; echo ok > "$I/pastes/small.png"
    run relay; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$I/box/pastes/small.png" ] && [ ! -e "$I/box/pastes/huge.bin" ]
    [[ "$output" == *"1 name(s)"* ]]
}
