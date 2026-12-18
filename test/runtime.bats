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
if [ "$1" = -c ] && [ "$2" = %u ] && [ -s "${FAKE_OWNERS:-}" ]; then
  u="$(awk -v p="$3" '{ q = $0; sub(/^[^ ]+ /, "", q) } q == p { u = $1 } END { print u }' "$FAKE_OWNERS")"
  [ -n "$u" ] && { echo "$u"; exit 0; }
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
  # a runsc as update-runsc installs it: root's 0755, in a directory root's 0755
  RD="$BATS_TEST_TMPDIR/rbin"; mkdir -p "$RD"; chmod 755 "$RD"; rootdirs "$RD"
  export TEST_RUNSC="$RD/runsc"; printf '#!/bin/sh\n' > "$TEST_RUNSC"; chmod 755 "$TEST_RUNSC"; owns 0 "$TEST_RUNSC"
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

@test "runsc: refused unless runsc is a regular file only root owns and writes, in a directory only root writes" {
  p="$(mkproj rbin)"
  # missing
  TEST_RUNTIME=runsc TEST_RUNSC="$RD/nope" run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"$RD/nope is missing, or not a regular file"* ]] || { echo "$output"; return 1; }
  # someone else's
  owns 1000 "$TEST_RUNSC"
  TEST_RUNTIME=runsc run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"not a regular file that only root owns"* ]] || { echo "$output"; return 1; }
  owns 0 "$TEST_RUNSC"
  # group-writable
  chmod 775 "$TEST_RUNSC"
  TEST_RUNTIME=runsc run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"not a regular file that only root owns"* ]] || { echo "$output"; return 1; }
  chmod 755 "$TEST_RUNSC"
  # a link
  ln -s "$TEST_RUNSC" "$RD/link"; owns 0 "$RD/link"
  TEST_RUNTIME=runsc TEST_RUNSC="$RD/link" run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"not a regular file"* ]] || { echo "$output"; return 1; }
  # its directory someone else's, or writable by others
  owns 1000 "$RD"
  TEST_RUNTIME=runsc run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"in a directory only root writes"* ]] || { echo "$output"; return 1; }
  owns 0 "$RD"; chmod 777 "$RD"
  TEST_RUNTIME=runsc run _launch "$p"
  chmod 755 "$RD"
  [ "$status" -ne 0 ]; [[ "$output" == *"in a directory only root writes"* ]] || { echo "$output"; return 1; }
  refute launched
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

@test "a project can't choose the runtime: .airlock/config has no key for it" {
  p="$(mkproj rproj)"
  printf 'AIRLOCK_RUNTIME=runsc\nruntime = runsc\nAIRLOCK_RUNSC=/tmp/x\n' > "$p/.airlock/config"
  run _launch "$p"
  launched || { echo "$output"; return 1; }
  [ -z "$(before_run)" ] || { before_run; return 1; }
}
