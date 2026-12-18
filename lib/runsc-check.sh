# shellcheck shell=bash
# The runsc a box may run under (AIRLOCK_RUNTIME=runsc), checked the same way by the launcher and
# by `airlock doctor`. Sourced; defines two functions.
#
# airlock_runsc_check <path>: the path on stdout, or the reason on stderr and 1. podman runs the
# runtime again for the box's whole life (stop, the cleanup after --rm), and runsc runs gVisor's
# helpers from gvisor-bin/ beside itself, so nothing but root may be able to replace any of them:
# - the path is absolute and the real one (no link on the way: whoever owns a link could point it
#   at another binary before the next launch);
# - the file is root's alone, so is everything under gvisor-bin/ (all of it readable, no links),
#   and neither is on a FUSE filesystem (its owner reports whatever owner it likes);
# - runsc's own directory is root's and writable by root alone; every directory above it the same,
#   or sticky (/tmp: others may add names there, never replace root's).
airlock_runsc_check() {
  local want="$1" c d p
  case "$want" in
    /*) ;;
    *) echo "'$want' is not an absolute path" >&2; return 1 ;;
  esac
  c="$(readlink -e -- "$want" 2>/dev/null)" || { echo "'$want' does not exist" >&2; return 1; }
  [ "$c" = "$want" ] || { echo "'$want' goes through a link or isn't the real path ($c): name the real path" >&2; return 1; }
  if [ ! -f "$c" ] || [ -L "$c" ]; then echo "'$c' is not a regular file" >&2; return 1; fi
  _airlock_runsc_root_only "$c" "runsc" || return 1
  d="${c%/*}/gvisor-bin"
  if [ -e "$d" ] || [ -L "$d" ]; then
    find "$d" >/dev/null 2>&1 || { echo "'$d' can't be read whole: every helper has to be checked" >&2; return 1; }
    while IFS= read -r -d '' p; do
      _airlock_runsc_root_only "$p" "gVisor's helper" || return 1
    done < <(find "$d" -print0 2>/dev/null)
  fi
  p="${c%/*}"
  p="${p:-/}"
  if [ "$(stat -c %u "$p" 2>/dev/null)" != 0 ] || [ -n "$(find "$p" -maxdepth 0 -perm /022 -print 2>/dev/null)" ]; then
    echo "'$p' (holding '$c') must be root's and writable by root alone" >&2; return 1
  fi
  while [ "$p" != / ]; do
    p="${p%/*}"; p="${p:-/}"
    if [ "$(stat -c %u "$p" 2>/dev/null)" != 0 ] || [ -n "$(find "$p" -maxdepth 0 -perm /022 ! -perm -1000 -print 2>/dev/null)" ]; then
      echo "'$p' (above '$c') must be root's and writable by root alone, or sticky" >&2; return 1
    fi
  done
  printf '%s\n' "$c"
}

# _airlock_runsc_root_only <path> <what>: a regular file or directory, root's, no group or other
# write, not on FUSE.
_airlock_runsc_root_only() {
  if [ -L "$1" ] || { [ ! -f "$1" ] && [ ! -d "$1" ]; }; then
    echo "$2 '$1' is not a regular file or directory" >&2; return 1
  fi
  if [ "$(stat -c %u "$1" 2>/dev/null)" != 0 ] || [ -n "$(find "$1" -maxdepth 0 -perm /022 -print 2>/dev/null)" ]; then
    echo "$2 '$1' is not root's alone (owner root, no group or other write)" >&2; return 1
  fi
  case "$(stat -f -c %T "$1" 2>/dev/null)" in
    fuse*) echo "$2 '$1' is on a FUSE filesystem, whose owner reports any owner it likes" >&2; return 1 ;;
  esac
}
