# Shared by web-worker and guard-worker (docs/agents.md, web research). Sourced, not run.
#
# The host side of the pipeline: it lists queue names, checks them against the id shape,
# keeps its own state, launches boxes with fixed arguments and acts on their exit codes. It
# never reads a file a box or another user wrote: it only copies them, by relay-copy's rules (a
# regular, single-link file under a size cap, no link followed, never parsed). Every byte from
# the agent, the web or a Claude run is parsed in a box (agents/box/agent_web.py, in the queue's
# lib/).
#
# A box never mounts the queue. Its user owns <queue>/box/<user>/in and out, and those are what
# a step's box gets (in/ read-only): before a step the worker empties both and copies that id's
# inputs from the queue into in/ (stage_*); after it, it copies what the step left in out/ into
# the queue (install_*). On the host the kernel applies the queue's groups and ACLs to this
# user; in a box they don't count for much (docs/gvisor.md), and this way a box sees one id's
# files, never the queue.
# shellcheck shell=bash

# The site's names (rendered by airlock-agents-apply from agents.conf).
# shellcheck source=/dev/null
. "${AIRLOCK_AGENTS_ENV:-/etc/claude-airlock/agents/agents.env}"
# shellcheck disable=SC2034  # these are read by the scripts that source this
QUEUE="${AGENTS_WEB_QUEUE:-$AGENTS_QUEUE}"            # test hooks; never set in use
LIB="${AGENTS_WEB_LIB:-$QUEUE/lib}"
AIRLOCK="${AGENTS_WEB_AIRLOCK:-$HOME/.local/bin/airlock}"
COPY="${AGENTS_WEB_COPY:-/usr/local/lib/airlock-agents/relay-copy}"
case "${WORKER_ROLE:?}" in web) WORKER_USER="$AGENTS_WEB" ;; guard) WORKER_USER="$AGENTS_GUARD" ;; esac
WORKER="$WORKER_USER-worker"
BOX="$QUEUE/box/$WORKER_USER"                       # this user's own in/ and out/ (the apply makes them)
STATE="$HOME/.local/state/$WORKER"
WS="$HOME/${WORKSPACE_NAME:?}"                      # the one workspace: one Claude login, one state dir
TRIES=3
ID_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$'
export PATH=/usr/local/bin:/usr/bin

# Exit codes of agent_web.py (its EXIT_*).
# shellcheck disable=SC2034
EXIT_OK=0 EXIT_ERROR=2 EXIT_HELD=10 EXIT_NO_REPORT=11 EXIT_CHANGED=12 EXIT_HIGH=20 EXIT_QUARANTINE=21

mkdir -p "$STATE" "$WS"

# One JSON line per stage in this user's log dir: the time, id, stage, result and an exit code.
# Every field is ours (ids are checked before they get here), so no quoting is needed.
log_stage() {  # log_stage <id> <stage> <result> [exit]
    printf '{"ts":"%s","user":"%s","id":"%s","stage":"%s","result":"%s","exit":%s}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$USER" "$1" "$2" "$3" "${4:-0}" >> "$LOGD/stages.jsonl"
    echo "$1 $2: $3${4:+ (exit $4)}"
}

state_of() { cat "$STATE/$1" 2>/dev/null || echo new; }
set_state() { printf '%s\n' "$2" > "$STATE/$1.tmp" && mv -f "$STATE/$1.tmp" "$STATE/$1"; }

# A failed attempt. Only a step that ran and failed counts (agent_web.py's EXIT_ERROR): after
# $TRIES the id is given up (the operator sees it in `<command> web ls`). A box that didn't run at all (the
# launcher or the engine failing: any other code) isn't the id's fault and is retried on the
# next pass without counting. The count keeps the flow it belongs to (an approved id stays
# approved).
failed() {  # failed <id> <stage> <exit>
    local st n flow=""
    if [ "$3" != "$EXIT_ERROR" ]; then log_stage "$1" "$2" "box did not run, will retry" "$3"; return 0; fi
    st="$(state_of "$1")"
    case "$st" in approved*) flow=approved- ;; esac
    case "$st" in *tries-[0-9]*) n=$(( ${st##*tries-} + 1 )) ;; *) n=1 ;; esac
    if [ "$n" -ge "$TRIES" ]; then set_state "$1" failed; log_stage "$1" "$2" "failed, gave up" "$3"
    else set_state "$1" "${flow}tries-$n"; log_stage "$1" "$2" "failed, will retry" "$3"; fi
}

# The workspace starts empty for every run: nothing of one question reaches the next. -delete
# never follows a link. If it can't be emptied, nothing runs in it.
clear_ws() {
    find "$WS" -mindepth 1 -delete && [ -z "$(find "$WS" -mindepth 1 -print -quit)" ] \
        || { echo "the workspace $WS could not be emptied; nothing runs until it is" >&2; return 1; }
    # and the box's memory dir for this workspace (AIRLOCK_SHARE_MEMORY=off keeps one per
    # workspace in the launcher's state; the launcher makes it again, empty)
    rm -rf -- "$HOME/.config/claude-airlock/state/$(printf '%s' "$WS" | sed 's#[^a-zA-Z0-9]#-#g; s#^-*##')/box-memory"
}

# A deterministic step in a box: python3 -I on agent_web.py, with this user's in/ (read-only)
# and out/ and the queue's lib/ mounted.
box_step() {  # box_step <step> <args...>
    (cd "$WS" && AIRLOCK_EXTRA_MOUNTS="$BOX/in:ro $BOX/out:rw $LIB:ro" "$AIRLOCK" exec -- python3 -I "$LIB/agent_web.py" "$@") </dev/null
}

# in/ and out/ empty and this user's alone, with the out/ directories the step may write: nothing
# of one step or id reaches the next. A box had out/ read-write and may have left anything there
# (find -delete and chmod -R follow no link). If they can't be emptied, the step doesn't run,
# and that isn't counted against the id.
stage_reset() {  # stage_reset [out dir...]
    local d
    [ -d "$BOX/in" ] && [ ! -L "$BOX/in" ] && [ -d "$BOX/out" ] && [ ! -L "$BOX/out" ] \
        || { echo "no $BOX/in and out (airlock-agents-apply makes them); nothing runs until they exist" >&2; return 1; }
    chmod -R u+rwX,go-rwx "$BOX/in" "$BOX/out" 2>/dev/null
    find "$BOX/in" "$BOX/out" -mindepth 1 -delete && [ -z "$(find "$BOX/in" "$BOX/out" -mindepth 1 -print -quit)" ] \
        || { echo "$BOX/in and out could not be emptied; nothing runs until they are" >&2; return 1; }
    for d in "$@"; do mkdir -m 0700 "$BOX/out/$d" || return 1; done
}

# One input of the step, copied from the queue into in/ under the same name. A source that isn't
# there is no failure here: the step says what it misses.
stage_file() {  # stage_file <queue dir> <name> [<source dir, when not $QUEUE/<queue dir>>]
    local rc=0
    [ -d "$BOX/in/$1" ] || mkdir -m 0700 "$BOX/in/$1" || return 1
    python3 -I "$COPY" --mode 600 file "${3:-$QUEUE/$1}" "$2" "$BOX/in/$1" || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 3 ]
}
stage_dir() {  # stage_dir <queue dir> <id>: a directory of files (reports/<id>, quarantine/<id>)
    local rc=0
    [ -d "$BOX/in/$1" ] || mkdir -m 0700 "$BOX/in/$1" || return 1
    python3 -I "$COPY" --mode 600 dir "$QUEUE/$1" "$2" "$BOX/in/$1" || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 3 ]
}

# What the step left in out/, copied into the queue (0640, a directory 0750: the default ACLs
# give the readers the group bits). A name the queue already has is kept, and counts as done
# (installed before a crash), unless the copy may replace it (held/, which a re-check rewrites).
install_file() {  # install_file [--replace] <queue dir> <name>
    local rep=() rc=0
    [ "$1" != --replace ] || { rep=(--replace); shift; }
    python3 -I "$COPY" file "${rep[@]}" "$BOX/out/$1" "$2" "$QUEUE/$1" || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 4 ]
}
install_dir() {  # install_dir <queue dir> <id>
    local rc=0
    python3 -I "$COPY" dir "$BOX/out/$1" "$2" "$QUEUE/$1" || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 4 ]
}

# A run's transcript, copied into the log: found by the session id the run was given, in this
# user's ~/.claude/projects/<workspace slug>/ (where the launcher shares a box's history), a regular file with one link (a box could plant a link or a
# hard link to some other file of this user's in its own state), under 50 MB.
copy_transcript() {  # copy_transcript <session-uuid> <id>
    local src dst="$LOGD/transcripts/$2.jsonl"
    src="$(find -P "$HOME/.claude/projects" -mindepth 2 -maxdepth 2 \
        -name "$1.jsonl" -type f -links 1 -size -50M 2>/dev/null | head -1)"
    if [ -z "$src" ]; then log_stage "$2" transcript "not found"; return 0; fi
    cp -- "$src" "$dst.tmp" && chmod 0640 "$dst.tmp" && mv -f -- "$dst.tmp" "$dst"
}

new_uuid() { cat /proc/sys/kernel/random/uuid; }

# The queue's ids: names of the given glob that have the id shape (anything else is skipped and
# logged once by its count, never by name: a name is text its writer chose).
ids_in() {  # ids_in <dir> <suffix>
    local f n bad=0
    for f in "$1"/*"$2"; do
        [ -e "$f" ] || continue
        n="${f%/}"; n="${n##*/}"; [ "$2" = / ] || n="${n%"$2"}"
        if [[ "$n" =~ $ID_RE ]]; then echo "$n"; else bad=$((bad + 1)); fi
    done
    [ "$bad" -eq 0 ] || echo "skipped $bad name(s) that are not ids in ${1##*/}/" >&2
}
