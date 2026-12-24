# claude-airlock — zsh shell integration.
#
# Source this from ~/.zshrc or ~/.zshrc.local:
#     source /path/to/claude-airlock/shell/claude-airlock.zsh
#
# Provides:
#   airlock          run Claude Code inside the sandbox for the current project
#   alpaste          put the clipboard image where a box can read it (short for
#                    `airlock paste --copy`; `alpaste list [N]` shows recent ones)
#   claude           your normal host Claude, asking first only before it would share a conversation
#   command claude   always bypasses the guard to reach the raw binary
#
# This is the canonical copy of the `claude` override. If you pasted it directly
# into your rc file, consider replacing that with a `source` of this file so
# there is a single source of truth.

# Resolve the repo's launcher relative to THIS file, so `airlock` works whether
# or not bin/claude-airlock is on PATH. Kept (not unset) because `alpaste` needs it:
# an alias would not expand inside a function body defined here.
# :a, not :A: keep symlinks, so a file sourced through ~/.local/share/claude-airlock/current
# follows `current` to each new install instead of pinning the version it started on.
_AIRLOCK_LAUNCHER="${${(%):-%x}:a:h:h}/bin/claude-airlock"
if [[ -x "$_AIRLOCK_LAUNCHER" ]]; then
  alias airlock="$_AIRLOCK_LAUNCHER"
else
  _AIRLOCK_LAUNCHER='claude-airlock'   # fall back to PATH (installed by bin/install.sh)
  alias airlock='claude-airlock'
fi

# Short name for the clipboard bridge, with --copy on by default: after it runs, the
# PATH is on your clipboard, so Ctrl+V into the agent's prompt pastes text and the agent
# opens the file. `alpaste list [N]` lists recent pastes and must NOT copy anything.
alpaste() {
  emulate -L zsh
  if [[ "${1:-}" == list ]]; then
    "$_AIRLOCK_LAUNCHER" paste "$@"
  else
    "$_AIRLOCK_LAUNCHER" paste --copy "$@"
  fi
}

# Lock-aware host Claude (guard only — runs your normal claude, no sandbox).
# Asks first when this would open a conversation another live session (box or host) has
# open: --continue while one is live, or --resume of an id one recorded. Two sessions
# writing one conversation fork its history; separate conversations are fine.
# Kernel start-time token for a pid (field 22 of /proc/<pid>/stat), empty if it is gone.
# Mirrors _airlock_proc_start in the launcher: comm can contain spaces and parens, so
# strip through the FINAL ") " before indexing.
_airlock_pstart() {
  emulate -L zsh
  local s
  s="$(</proc/$1/stat)" 2>/dev/null || return 0
  s="${s##*\) }"
  print -r -- "${${(z)s}[20]}"
}

claude() {
  emulate -L zsh
  local slug lock pid kind start ans rc
  # Must match the launcher's `sed 's#^-*##'` exactly - it strips ALL leading dashes and
  # zsh's `#-` strips only one. They diverged on any path whose second character is not
  # alphanumeric (/.cache/proj -> -cache-proj here vs cache-proj there), which put this
  # session's scratch dir and lock under a different slug than the registry and than
  # every box on the same project.
  slug="${PWD//[^a-zA-Z0-9]/-}"
  while [[ "$slug" == -* ]]; do slug="${slug#-}"; done
  # Claude keys ~/.claude/projects by the same transform WITHOUT the leading dashes
  # stripped - the launcher's HISTSLUG. That directory is shared read-write with every
  # box on this project, and host Claude auto-loads memory/ from it, following symlinks
  # (measured). A box that turned a memory file into a symlink to ~/.ssh/id_ed25519
  # would have the key read into THIS session's context and written back into the shared
  # transcript for the next box to collect. So refuse to start while any symlink exists
  # there. Before the lock and the registration, so nothing is left behind on refusal.
  # Refused rather than removed: it is either an attack you need to know about, or
  # something you did on purpose and it is not ours to delete.
  local histproj="$HOME/.claude/projects/${PWD//[^a-zA-Z0-9]/-}" links
  if [[ -d "$histproj" ]]; then
    # A directory find can't list may still open by name (mode 0311): not looked into is not
    # the same as empty, so that refuses too.
    # Tried again: a directory a live session removes meanwhile fails find too.
    local looked=0 try
    for try in 1 2 3; do
      if links="$(find "$histproj" -type l 2>/dev/null)"; then looked=1; break; fi
      sleep 0.2
    done
    if (( ! looked )); then
      print -u2 "claude: refusing to start: can't look through all of the shared session directory"
      print -u2 "  $histproj"
      print -u2 "  A box may have changed the permissions of a directory in it. Inspect it, restore"
      print -u2 "  them, then retry."
      return 1
    fi
    if [[ -n "$links" ]]; then
      print -u2 "claude: refusing to start: symlink(s) in the shared session directory $histproj"
      print -r -- "${(V)links//$'\n'/ | }" | sed 's/^/    /' >&2   # (V): control characters made visible
      print -u2 "  Host Claude follows symlinks when it loads this project's memory, so a box that"
      print -u2 "  planted one can make it read any file you can. Remove them, then retry."
      return 1
    fi
  fi
  lock="$HOME/.config/claude-airlock/state/$slug/session.lock"
  # Who has the conversation these arguments open: the launcher answers (one parser, the
  # registry, and for --continue a live lock holder that never registered). A launcher that
  # can't answer (missing, older, failing) fails closed: ask whenever the lock names a live
  # peer, as this wrapper always did.
  local holders reply
  reply="$("$_AIRLOCK_LAUNCHER" session holders $$ "$@" 2>/dev/null)"
  if [[ "$reply" == *airlock-holders:* ]]; then
    holders="${${reply##*airlock-holders:}%%$'\n'*}"
  else
    holders=""
    if [[ -f "$lock" ]]; then
      read -r pid kind _ start < "$lock"
      # Identity, not just a number: a recycled pid would otherwise prompt on every launch
      # forever. Locks from older versions carry no 4th field, so fall back to a bare check.
      if [[ -n "$pid" && "$pid" != $$ ]] && kill -0 "$pid" 2>/dev/null \
         && { [[ -z "$start" ]] || [[ "$start" == "$(_airlock_pstart $pid)" ]] }; then
        holders="$pid"
      fi
    fi
  fi
  if [[ -n "$holders" ]]; then
    print -u2 "claude: this would open a conversation another live session may have open (pid(s): $holders)."
    print -u2 "Two sessions writing one conversation fork its history."
    print -n -u2 "Continue anyway? [y/N] "
    if ! read -r ans || [[ "$ans" != (y|Y|yes|YES) ]]; then
      print -u2 "Aborted."; return 1
    fi
  fi
  mkdir -p "${lock:h}" || return 1
  # Same per-project scratch dir the box gets, at the same path, exported the same way.
  # Sessions are shared host<->box, so both sides must agree on where persistent scratch
  # lives — otherwise host Claude writes to bare /tmp and the box can't see it.
  # AIRLOCK_TMP_BASE mirrors the launcher's own default (per user); both read it from the
  # environment so an override cannot make the two sides disagree.
  local tmpdef="/tmp/airlock-$(id -un 2>/dev/null || id -u)" tbase tmode
  tbase="${AIRLOCK_TMP_BASE:-$tmpdef}"
  export AIRLOCK_TMP="$tbase/$slug"
  # The default base must be ours alone, by the launcher's rule (not a symlink, ours, no group
  # or other bits): anyone can make it first in a shared /tmp.
  if [[ "$tbase" == "$tmpdef" ]]; then
    mkdir -m 0700 "$tmpdef" 2>/dev/null
    # `command`: with zsh/stat loaded, `stat` is a builtin that takes no -c.
    tmode="$(command stat -c %a "$tmpdef" 2>/dev/null)"
    if [[ -L "$tmpdef" || ! -d "$tmpdef" || "$(command stat -c %u "$tmpdef" 2>/dev/null)" != "$(id -u)" \
          || "$tmode" != <-> ]] || (( 8#$tmode & 8#077 )); then
      print -u2 "claude: $tmpdef is not yours alone (a symlink, another owner, or open to others)."
      print -u2 "  Someone else may have made it to read or swap your scratch. Only its owner or root"
      print -u2 "  can remove it from /tmp: ask root to, or set AIRLOCK_TMP_BASE to a directory of your own."
      return 1
    fi
  fi
  # This check comes BEFORE the lock is written, and the order is load-bearing: it returns
  # early, ahead of the `always` block that would otherwise clean up, so a lock taken above
  # it survives - recording this interactive shell, which lives for days with a matching
  # start time and is therefore unprunable. Nothing to release if nothing was taken.
  # Not `mkdir -p ... && chmod ...` either: a failing mkdir there was silent, and the
  # session then ran with a scratch path that does not exist.
  if ! mkdir -p "$AIRLOCK_TMP" 2>/dev/null; then
    print -u2 "claude: cannot create the per-project scratch dir $AIRLOCK_TMP"
    print -u2 "  Check ownership of ${AIRLOCK_TMP_BASE:-$tmpdef}."
    return 1
  fi
  chmod 700 "$AIRLOCK_TMP"
  # Written atomically: a plain redirect truncates at open, so a peer reading in that
  # window sees a 0-byte lock and silently skips the concurrent-session warning.
  print "$$ host $(date +%s) $(_airlock_pstart $$)" > "$lock.tmp.$$"
  mv -f "$lock.tmp.$$" "$lock"
  # Join the SAME refcount the boxes use. A host session mounts nothing, but it holds
  # $AIRLOCK_TMP under the same name, so without this it is invisible to every box's
  # cleanup and its scratch dir is removed out from under it while it is still running.
  # Failure here is REPORTED, not swallowed. Suppressing stderr is fine; ignoring the
  # status is not - a launcher that is missing, non-executable, or refusing to run (no
  # container engine on PATH, AIRLOCK_TMP_BASE set in the config) leaves this session
  # unregistered, and a box may then remove $AIRLOCK_TMP out from under it. That is the
  # exact failure this registration exists to prevent, so it must not be invisible.
  if ! "$_AIRLOCK_LAUNCHER" session register $$ host "$@" 2>/dev/null; then
    print -u2 "claude: could not join the shared-mount refcount for this project."
    print -u2 "  A box may remove $AIRLOCK_TMP while this session is still using it."
    print -u2 "  Check: $_AIRLOCK_LAUNCHER session peers"
  fi
  # `always` runs on interrupt as well as on normal return. Without it, Ctrl-C killing
  # the foreground child makes zsh abandon the rest of this function: the lock and the
  # pidfile both survive, and because that pidfile records THIS interactive shell - alive
  # for days, start time still matching - nothing ever prunes it and every box on the
  # project skips its cleanup permanently.
  {
    command claude "$@"
    rc=$?
  } always {
    # Only drop the lock if it is still OURS. A session that started after us overwrote
    # it with its own pid, and deleting that leaves the live session with no lock at all.
    if [[ -f "$lock" ]]; then
      read -r pid _ < "$lock"
      [[ "$pid" == "$$" ]] && rm -f "$lock"
    fi
    # Deregister and let the launcher decide whether we were the last one out; it owns
    # the rmdir now. Doing it here unconditionally is what stranded live boxes on an
    # orphaned inode - reads empty, writes ENOENT - every time a host session exited.
    if ! "$_AIRLOCK_LAUNCHER" session release $$ 2>/dev/null; then
      print -u2 "claude: could not deregister from the shared-mount refcount."
      print -u2 "  Stale entry: ${HOME}/.config/claude-airlock/state/${slug}/sessions/$$"
    fi
  }
  return $rc
}
