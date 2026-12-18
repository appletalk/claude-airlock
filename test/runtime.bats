#!/usr/bin/env bats
# AIRLOCK_RUNTIME=runsc: the box under gVisor. What matters: it only ever comes from the host
# (config or environment, never .airlock/config), everything that rules it out stops the launch
# (never a quiet fall back to the engine's own runtime), and the box gets exactly the flags the
# design needs, before `run`. The engine is stubbed; owners come from the same `stat` stub as
# egress-proxy.bats, and kernel.yama.ptrace_scope from a `sysctl` stub.

load helper
setup() {
  setup_airlock_env
  SVC=777
  export FAKE_OWNERS="$BATS_TEST_TMPDIR/owners" FAKE_FSTYPE=tmpfs FAKE_PTRACE_SCOPE=1
  : > "$FAKE_OWNERS"
  cat > "$STUBBIN/stat" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = -f ] && [ -n "${FAKE_FSTYPE:-}" ]; then echo "$FAKE_FSTYPE"; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ] && [ -s "${FAKE_OWNERS:-}.modes" ]; then
  m="$(awk -v p="$3" '{ q = $0; sub(/^[^ ]+ /, "", q) } q == p { m = $1 } END { print m }' "$FAKE_OWNERS.modes")"
  [ -n "$m" ] && { echo "$m"; exit 0; }
fi
if [ "$1" = -c ] && { [ "$2" = %u ] || [ "$2" = %u:%g ]; } && [ -s "${FAKE_OWNERS:-}" ]; then
  u="$(awk -v p="$3" '{ q = $0; sub(/^[^ ]+ /, "", q) } q == p { u = $1 } END { print u }' "$FAKE_OWNERS")"
  [ -n "$u" ] && { if [ "$2" = %u ]; then echo "$u"; else echo "$u:$u"; fi; exit 0; }
fi
exec /usr/bin/stat "$@"
STUB
  cat > "$STUBBIN/sysctl" <<'STUB'
#!/usr/bin/env bash
[ "$*" = "-n kernel.yama.ptrace_scope" ] && { echo "${FAKE_PTRACE_SCOPE:-1}"; exit 0; }
exit 1
STUB
  chmod +x "$STUBBIN/stat" "$STUBBIN/sysctl"
  SD="$BATS_TEST_TMPDIR/svc"; mkdir -p "$SD"; chmod 755 "$SD"; rootdirs "$SD"
  S="$SD/anthropic.sock"; mksock "$S"; owns "$SVC" "$S"
  # a runsc as update-runsc installs it: root's 0755, its helpers too, every directory up to /
  # root's (owners faked by path, so the canonical one)
  # (deep enough that its upper directories aren't the proxy socket's too)
  RD="$(readlink -f "$BATS_TEST_TMPDIR")/r/a/b/rbin"; mkdir -p "$RD/gvisor-bin"; chmod 755 "$RD" "$RD/gvisor-bin"; rootdirs "$RD"
  export TEST_RUNSC="$RD/runsc"; printf '#!/bin/sh\n' > "$TEST_RUNSC"; chmod 755 "$TEST_RUNSC"; owns 0 "$TEST_RUNSC"
  printf 'x\n' > "$RD/gvisor-bin/gvisor_sentry"; chmod 755 "$RD/gvisor-bin/gvisor_sentry"
  owns 0 "$RD/gvisor-bin"; owns 0 "$RD/gvisor-bin/gvisor_sentry"
  export TEST_EGRESS_MODE=proxy TEST_EGRESS_PROXY="$S"
  # gVisor is podman-only here: under the suite's docker pass too, the runsc cases run podman
  export AIRLOCK_ENGINE_OVERRIDE=podman
}

mksock() { python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"; }
owns() { printf '%s %s\n' "$1" "$2" >> "$FAKE_OWNERS"; }
rootdirs() { local d="$1"; while :; do owns 0 "$d"; [ "$d" = / ] && break; d="$(dirname "$d")"; done; }
launched() { engine_args | grep -q '^ENGINE_INVOKED='; }
has_arg() { engine_args | grep -qx -- "$1"; }
# the engine's arguments before `run` (its global flags), one per line
before_run() { engine_args | sed -n '/^run$/q;p'; }

@test "default: the engine's own runtime, no gVisor flags, the per-box limits passed" {
  p="$(mkproj rdef)"
  run _launch "$p"
  launched || { echo "$output"; return 1; }
  [ -z "$(before_run)" ] || { before_run; return 1; }
  has_arg --pids-limit
}

@test "runsc: the flags before run, in this order, and nothing else there" {
  p="$(mkproj rrun)"
  TEST_RUNTIME=runsc run _launch "$p"
  launched || { echo "$output"; return 1; }
  [ "$(before_run | tr '\n' ' ')" = "--runtime $TEST_RUNSC --runtime-flag ignore-cgroups --runtime-flag network=none --runtime-flag host-uds=open --runtime-flag directfs=false --runtime-flag oci-seccomp " ] \
    || { before_run; return 1; }
  # still a proxy-mode box with the profile
  has_arg --network=none && has_arg "$S:$S:ro"
  engine_args | grep -q '^seccomp=.*/image/seccomp.json$'
}

@test "runsc: no per-box limits passed (gVisor here can't apply them); a memory cap set by hand is named" {
  p="$(mkproj rlim)"
  TEST_RUNTIME=runsc run _launch "$p"
  launched
  refute has_arg --pids-limit
  refute has_arg --memory
  [[ "$output" != *"AIRLOCK_MEMORY"* ]]
  : > "$ENGINE_ARGS_FILE"
  TEST_RUNTIME=runsc TEST_MEMORY=8g run _launch "$p"
  launched
  refute has_arg --memory
  [[ "$output" == *"AIRLOCK_MEMORY=8g doesn't apply under gVisor"* ]] || { echo "$output"; return 1; }
}

@test "runsc: refused on a firewall posture, and nothing starts" {
  p="$(mkproj rfw)"
  TEST_EGRESS_MODE=minimal TEST_EGRESS_PROXY="" TEST_RUNTIME=runsc run _launch "$p"
  [ "$status" -ne 0 ]
  [[ "$output" == *"AIRLOCK_RUNTIME=runsc: gVisor needs the proxy posture"* ]] || { echo "$output"; return 1; }
  refute launched
}

@test "runsc: refused under docker" {
  export AIRLOCK_ENGINE_OVERRIDE=docker
  p="$(mkproj rdock)"
  TEST_RUNTIME=runsc run _launch "$p"
  [ "$status" -ne 0 ]
  [[ "$output" == *"gVisor runs under rootless podman here, not docker"* ]] || { echo "$output"; return 1; }
  refute launched
}

# what a refusal says, and that nothing started
refused_with() {  # refused_with <text>
  [ "$status" -ne 0 ] || { echo "launched"; return 1; }
  [[ "$output" == *"$1"* ]] || { echo "$output"; return 1; }
  ! launched || { echo "engine ran"; return 1; }
}

@test "runsc: the path must be absolute and exist" {
  p="$(mkproj rpath)"
  TEST_RUNTIME=runsc TEST_RUNSC="$RD/nope" run _launch "$p"; refused_with "'$RD/nope' does not exist"
  TEST_RUNTIME=runsc TEST_RUNSC="rbin/runsc" run _launch "$p"; refused_with "'rbin/runsc' is not an absolute path"
}

@test "runsc: the file must be root's alone" {
  p="$(mkproj rfile)"
  owns 1000 "$TEST_RUNSC"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "runsc '$TEST_RUNSC' is not root's alone"
  owns 0 "$TEST_RUNSC"; chmod 775 "$TEST_RUNSC"
  TEST_RUNTIME=runsc run _launch "$p"; chmod 755 "$TEST_RUNSC"; refused_with "runsc '$TEST_RUNSC' is not root's alone"
}

@test "runsc: gVisor's helpers beside it must be root's alone, and no link among them" {
  p="$(mkproj rhelp)"
  owns 1000 "$RD/gvisor-bin/gvisor_sentry"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "gVisor's helper '$RD/gvisor-bin/gvisor_sentry' is not root's alone"
  owns 0 "$RD/gvisor-bin/gvisor_sentry"; chmod 775 "$RD/gvisor-bin"
  TEST_RUNTIME=runsc run _launch "$p"; chmod 755 "$RD/gvisor-bin"; refused_with "gVisor's helper '$RD/gvisor-bin' is not root's alone"
  ln -s /bin/true "$RD/gvisor-bin/extra"
  TEST_RUNTIME=runsc run _launch "$p"; rm "$RD/gvisor-bin/extra"; refused_with "gVisor's helper '$RD/gvisor-bin/extra' is not a regular file or directory"
}

@test "runsc: every directory up to / must be root's and writable by root alone" {
  p="$(mkproj rdirs)"
  owns 1000 "$RD"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "'$RD' (holding '$TEST_RUNSC') must be root's"
  owns 0 "$RD"; owns 1000 "$(dirname "$RD")"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "'$(dirname "$RD")' (above '$TEST_RUNSC')"
  owns 0 "$(dirname "$RD")"
  top="$(readlink -f "$BATS_TEST_TMPDIR")/r"; owns 1000 "$top"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "'$top' (above '$TEST_RUNSC')"
  owns 0 "$top"
  for m in 775 777; do
    chmod $m "$RD"
    TEST_RUNTIME=runsc run _launch "$p"; chmod 755 "$RD"; refused_with "'$RD' (holding '$TEST_RUNSC')"
  done
}

@test "runsc: a path through a link, or not the real one, is refused (a link's owner could re-point it)" {
  p="$(mkproj rlink)"
  L="$(readlink -f "$BATS_TEST_TMPDIR")/via"; ln -s "$RD" "$L"
  TEST_RUNTIME=runsc TEST_RUNSC="$L/runsc" run _launch "$p"; refused_with "goes through a link or isn't the real path ($TEST_RUNSC)"
  TEST_RUNTIME=runsc TEST_RUNSC="$RD/gvisor-bin/../runsc" run _launch "$p"; refused_with "isn't the real path"
  TEST_RUNTIME=runsc TEST_RUNSC="$RD" run _launch "$p"; refused_with "'$RD' is not a regular file"
}

@test "runsc: nested helpers, unreadable ones, and FUSE are refused; runsc's own directory may not be sticky" {
  p="$(mkproj rmore)"
  mkdir "$RD/gvisor-bin/sub"; printf 'x\n' > "$RD/gvisor-bin/sub/h"; owns 0 "$RD/gvisor-bin/sub"; owns 1000 "$RD/gvisor-bin/sub/h"
  TEST_RUNTIME=runsc run _launch "$p"; refused_with "gVisor's helper '$RD/gvisor-bin/sub/h' is not root's alone"
  owns 0 "$RD/gvisor-bin/sub/h"; chmod 0777 "$RD/gvisor-bin/sub/h"; chmod 0111 "$RD/gvisor-bin/sub"
  TEST_RUNTIME=runsc run _launch "$p"; chmod 0755 "$RD/gvisor-bin/sub"; refused_with "can't be read whole"
  rm -rf "$RD/gvisor-bin/sub"
  chmod 1777 "$RD/gvisor-bin"
  TEST_RUNTIME=runsc run _launch "$p"; chmod 0755 "$RD/gvisor-bin"; refused_with "gVisor's helper '$RD/gvisor-bin' is not root's alone"
  chmod 1777 "$RD"
  TEST_RUNTIME=runsc run _launch "$p"; chmod 0755 "$RD"; refused_with "'$RD' (holding '$TEST_RUNSC') must be root's and writable by root alone"
}

# Two cases the launcher can't show without tripping the proxy socket's own check first (it shares
# / and the filesystem type): the check itself, called directly with the same stubs.
@test "the check itself: the walk reaches /, and FUSE is refused" {
  source "$BATS_TEST_DIRNAME/../lib/runsc-check.sh"
  PATH="$STUBBIN:$PATH"
  run airlock_runsc_check "$TEST_RUNSC"
  [ "$status" -eq 0 ] && [ "$output" = "$TEST_RUNSC" ] || { echo "$output"; return 1; }
  owns 1000 /
  run airlock_runsc_check "$TEST_RUNSC"
  [ "$status" -ne 0 ] && [[ "$output" == *"'/' (above '$TEST_RUNSC') must be root's"* ]] || { echo "$output"; return 1; }
  owns 0 /
  FAKE_FSTYPE=fuse.sshfs run airlock_runsc_check "$TEST_RUNSC"
  [ "$status" -ne 0 ] && [[ "$output" == *"is on a FUSE filesystem"* ]] || { echo "$output"; return 1; }
}

@test "runsc: airlock exec and airlock shell get the same flags" {
  p="$(mkproj rexec)"
  TEST_RUNTIME=runsc run _launch "$p" exec -- true
  launched || { echo "$output"; return 1; }
  before_run | grep -qx -- directfs=false || { before_run; return 1; }
  : > "$ENGINE_ARGS_FILE"
  TEST_RUNTIME=runsc run _launch "$p" shell
  launched || { echo "$output"; return 1; }
  before_run | grep -qx -- directfs=false || { before_run; return 1; }
}

@test "runsc: refused at ptrace_scope 2 or 3, with the reason; taken at 0 and 1" {
  p="$(mkproj rptr)"
  for v in 2 3; do
    FAKE_PTRACE_SCOPE=$v TEST_RUNTIME=runsc run _launch "$p"
    [ "$status" -ne 0 ] || { echo "taken at $v"; return 1; }
    [[ "$output" == *"kernel.yama.ptrace_scope is $v: gVisor runs here with directfs off, which needs 1"* ]] || { echo "$output"; return 1; }
  done
  refute launched
  for v in 0 1; do
    : > "$ENGINE_ARGS_FILE"
    FAKE_PTRACE_SCOPE=$v TEST_RUNTIME=runsc run _launch "$p"
    launched || { echo "$v: $output"; return 1; }
  done
}

@test "an unknown runtime is refused, not read as the default" {
  p="$(mkproj runk)"
  for v in crun gvisor runc RUNSC; do
    TEST_RUNTIME=$v run _launch "$p"
    [ "$status" -ne 0 ] || { echo "$v launched"; return 1; }
    [[ "$output" == *"AIRLOCK_RUNTIME='$v' is not runsc"* ]] || { echo "$output"; return 1; }
  done
  refute launched
}

@test "a project can't choose the runtime or the runsc: .airlock/config has no key for either" {
  p="$(mkproj rproj)"
  printf 'AIRLOCK_RUNTIME=runsc\nruntime = runsc\nAIRLOCK_RUNSC=/tmp/x\nrunsc = /tmp/x\n' > "$p/.airlock/config"
  run _launch "$p"
  launched || { echo "$output"; return 1; }
  [ -z "$(before_run)" ] || { before_run; return 1; }
  : > "$ENGINE_ARGS_FILE"
  TEST_RUNTIME=runsc run _launch "$p"
  launched || { echo "$output"; return 1; }
  before_run | grep -qx -- "$TEST_RUNSC" || { before_run; return 1; }
}

# What a gVisor box can do with a host directory decides how it is mounted (docs/gvisor.md): its
# account's own read-write as asked; root's that everyone may read read-only, though asked
# read-write; one it couldn't open not at all.
@test "runsc: extra mounts reach the engine by what the box can do with them: ours read-write, root's readable one read-only, a closed one not at all" {
  p="$(mkproj rmnt)"
  Q="$(readlink -f "$BATS_TEST_TMPDIR")/r/a/q"; W="$Q/box/$(id -un)"
  mkdir -p "$W/requests" "$Q/pub" "$Q/closed"; chmod 755 "$Q" "$Q/box" "$Q/pub"; chmod 750 "$Q/closed"; chmod 700 "$W" "$W/requests"
  rootdirs "$Q/pub"; owns 0 "$Q/closed"; owns 0 "$Q/box"
  # the directories above as /srv's would be: root's and closed to writers (the tmpdir's are open)
  d="$(dirname "$Q")"; while :; do printf '755 %s\n' "$d" >> "$FAKE_OWNERS.modes"; [ "$d" = / ] && break; d="$(dirname "$d")"; done
  TEST_RUNTIME=runsc AIRLOCK_EXTRA_MOUNTS="$W/requests:rw $Q/pub:rw $Q/closed:ro" run _launch "$p"
  launched || { echo "$output"; return 1; }
  has_arg "$W/requests:$W/requests:rw,nosuid,nodev" || { echo "$output"; engine_args | grep "$Q"; return 1; }
  has_arg "$Q/pub:$Q/pub:ro,nosuid,nodev" || { echo "$output"; engine_args | grep "$Q"; return 1; }
  if engine_args | grep -q -- "^$Q/closed:"; then echo "the closed directory was mounted"; return 1; fi
  [[ "$output" == *"entry '$Q/pub:rw' is mounted read-only"* ]]
  [[ "$output" == *"NOT mounting AIRLOCK_EXTRA_MOUNTS entry '$Q/closed:ro': under gVisor"* ]]
  # without gVisor: as asked, all three
  : > "$ENGINE_ARGS_FILE"
  AIRLOCK_EXTRA_MOUNTS="$W/requests:rw $Q/pub:rw $Q/closed:ro" run _launch "$p"
  has_arg "$Q/pub:$Q/pub:rw,nosuid,nodev" || { echo "$output"; return 1; }
  has_arg "$Q/closed:$Q/closed:ro,nosuid,nodev" || { echo "$output"; return 1; }
}
