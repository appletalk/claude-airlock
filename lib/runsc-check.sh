# shellcheck shell=bash
# The runsc a box may run under (AIRLOCK_RUNTIME=runsc), checked the same way by the launcher and
# by `airlock doctor`. Sourced; defines one function.
#
# airlock_runsc_check <path>: the path resolved (no links left) on stdout, or the reason on stderr
# and 1. podman runs the runtime again for the box's whole life (stop, the cleanup after --rm), and
# runsc runs gVisor's helpers from gvisor-bin/ beside itself, so nothing but root may be able to
# replace any of them: the file is root's alone, so is every file and directory under gvisor-bin/,
# and every directory from it up to / is root's and writable by root alone (a sticky one, /tmp
# say, would let others add names but not replace root's). The caller passes the RESOLVED path on,
# so a link on the way, re-pointed later, changes nothing.
airlock_runsc_check() {
  local want="$1" c d p
  case "$want" in
    /*) ;;
    *) echo "'$want' is not an absolute path" >&2; return 1 ;;
  esac
  c="$(readlink -e -- "$want" 2>/dev/null)" || { echo "'$want' does not exist" >&2; return 1; }
  _airlock_root_only() {   # <path> <what>: root's, a regular file or a directory, no group/other write
    if [ -L "$1" ] || { [ ! -f "$1" ] && [ ! -d "$1" ]; }; then
      echo "$2 '$1' is not a regular file or directory" >&2; return 1
    fi
    if [ "$(stat -c %u "$1" 2>/dev/null)" != 0 ] || [ -n "$(find "$1" -maxdepth 0 -perm /022 -print 2>/dev/null)" ]; then
      echo "$2 '$1' is not root's alone (owner root, no group or other write)" >&2; return 1
    fi
  }
  [ -f "$c" ] || { echo "'$c' is not a regular file" >&2; return 1; }
  _airlock_root_only "$c" "runsc" || return 1
  d="${c%/*}/gvisor-bin"
  if [ -e "$d" ] || [ -L "$d" ]; then
    while IFS= read -r -d '' p; do
      _airlock_root_only "$p" "gVisor's helper" || return 1
    done < <(find "$d" -print0 2>/dev/null)
  fi
  p="${c%/*}"
  while :; do
    p="${p:-/}"
    if [ "$(stat -c %u "$p" 2>/dev/null)" != 0 ] || [ -n "$(find "$p" -maxdepth 0 -perm /022 ! -perm -1000 -print 2>/dev/null)" ]; then
      echo "'$p' (holding or above '$c') must be root's and writable by root alone, so nothing but root can replace runsc" >&2
      return 1
    fi
    [ "$p" = / ] && break
    p="${p%/*}"
  done
  printf '%s\n' "$c"
}
