# Shared bats helpers for the claude-airlock launcher.
#
# Every test runs the REAL launcher in a hermetic environment: an isolated $HOME (so real
# ~/.config state is never touched), a stubbed container engine that records its argv
# instead of running a container, and a stubbed `pass`. Host-side subcommands
# (egress/secret/share) exit before the engine ever runs; a full launch hits the stub,
# letting us assert on the assembled `<engine> run` arguments.
#
# BOTH engines are stubbed, and the suite runs under whichever $ENGINE names (default
# podman, the launcher's default). CI runs the whole suite twice — once per engine — so
# the Docker path cannot rot just because nobody uses it day to day.

AIRLOCK="${AIRLOCK:-$BATS_TEST_DIRNAME/../bin/claude-airlock}"

# Engine under test. Overridable so CI can matrix the same suite across both.
ENGINE="${ENGINE:-podman}"

setup_airlock_env() {
  export AIRLOCK_HOME="$BATS_TEST_TMPDIR/home"
  export STUBBIN="$BATS_TEST_TMPDIR/bin"
  export SHARE_BASE="$BATS_TEST_TMPDIR/base"
  export ENGINE_ARGS_FILE="$BATS_TEST_TMPDIR/engine-args"
  # Every full launch creates AND rmdirs $AIRLOCK_TMP_BASE/<slug>. Left at the default
  # that is the REAL /tmp/airlock-<user>, so the suite would churn a live session's
  # scratch base. Point the whole suite at the bats tmpdir; it is not
  # scratch-lifetime.bats's private concern.
  export AIRLOCK_TMP_BASE="$BATS_TEST_TMPDIR/airlock-tmp"
  mkdir -p "$AIRLOCK_HOME" "$STUBBIN" "$SHARE_BASE" "$AIRLOCK_TMP_BASE"

  # Seed ~/.claude.json so the launcher's jq theme-read doesn't trip `set -e`.
  printf '{"theme":"dark"}\n' > "$AIRLOCK_HOME/.claude.json"

  # Stub both engines: append each argv token (one per line) to ENGINE_ARGS_FILE. Both
  # exist on PATH so a test can assert WHICH engine the launcher chose, not merely that
  # some engine ran — the launcher's `command -v` check must find the one it selected.
  for _e in docker podman; do
    cat > "$STUBBIN/$_e" <<EOF
#!/usr/bin/env bash
# lib/host-dns.sh's probe (version | remote? | the pasta podman runs). Answered, not
# recorded: it is a query, not part of any box's argv.
if [ "\${1:-}" = info ] && [[ "\$*" == *Host.Pasta.Executable* ]]; then
  [ -z "\${ENGINE_ARGS_FILE:-}" ] || : > "\$ENGINE_ARGS_FILE.probed"
  [ -z "\${STUB_PODMAN_INFO_FAIL:-}" ] || exit 125
  echo "\${STUB_PODMAN_VERSION:-6.1.3}|\${STUB_PODMAN_REMOTE:-false}|\${STUB_PASTA_EXE-$STUBBIN/pasta}|\${STUB_PODMAN_PASTA_VER-pasta 2026_10_02.stub}"
  echo "Copyright Red Hat"
  exit 0
fi
# The launcher's image check (installed? proxy posture label? own init?): answered, not
# recorded, as the engine prints the two labels: "<egress-proxy>|<init>". STUB_IMAGE_EGRESS_PROXY
# and STUB_IMAGE_INIT are the label values (defaults 1 and dumb-init, an image that has both;
# empty for one that predates them); STUB_IMAGE_MISSING=1 is an image this account does not have.
if [ "\${1:-}" = image ] && [ "\${2:-}" = inspect ] && [[ "\$*" == *org.claude-airlock.egress-proxy* ]]; then
  [ -z "\${STUB_IMAGE_MISSING:-}" ] || exit 125
  echo "\${STUB_IMAGE_EGRESS_PROXY-1}|\${STUB_IMAGE_INIT-dumb-init}"
  exit 0
fi
# The launcher's box-name check (is the name taken?): answered, not recorded. STUB_TAKEN_NAMES
# lists names that exist (comma separated); any other is not found.
if [ "\${1:-}" = container ] && [ "\${2:-}" = inspect ]; then
  case ",\${STUB_TAKEN_NAMES:-}," in *",\${*: -1},"*) exit 0 ;; esac
  exit 1
fi
printf '%s\n' "\$@" >> "\${ENGINE_ARGS_FILE:-/dev/null}"
printf '%s\n' "ENGINE_INVOKED=$_e" >> "\${ENGINE_ARGS_FILE:-/dev/null}"
# Snapshot the session pidfiles that exist WHILE this session is live. Cleanup unlinks
# its own on the way out, so the engine call is the only point a test can observe that
# a session registered itself at all. \$PPID here IS the launcher's \$\$, so a test can
# demand that pid specifically rather than accepting any file that happens to be around.
printf 'LAUNCHER=%s\n' "\$PPID" >> "\${ENGINE_ARGS_FILE:-/dev/null}.sessions"
for _f in "\$HOME"/.config/claude-airlock/state/*/sessions/*; do
  [ -e "\$_f" ] && printf 'SESSION=%s/%s\n' "\$(basename "\$(dirname "\$(dirname "\$_f")")")" "\${_f##*/}" \
    >> "\${ENGINE_ARGS_FILE:-/dev/null}.sessions"
done
# install.sh's os/base consistency check: answer only that exact query, with an os image
# whose layers start the base's (what a real build produces).
if [ "\${1:-}" = image ] && [ "\${2:-}" = inspect ] && [[ "\$*" == *'{{range .RootFS.Layers}}'* ]]; then
  case "\${*: -1}" in
    claude-airlock:os-*)   echo "sha256:os " ;;
    claude-airlock:base-*) echo "sha256:os sha256:claude " ;;
  esac
fi
# STUB_RUN_EXIT: the status a box's command exits with (a run only).
[ "\${1:-}" != run ] || exit "\${STUB_RUN_EXIT:-0}"
exit 0
EOF
    chmod +x "$STUBBIN/$_e"
  done

  # Stub pasta, the one the podman stub's probe names: lib/host-dns.sh reads its --help
  # to see whether it has --map-guest-addr, so the host's own pasta must not decide the
  # argv. STUB_PASTA_OLD=1 is the pre-2024-08 pasta that lacks it (Ubuntu 24.04's);
  # STUB_PASTA_STDERR=1 prints the help to stderr and exits 1. Each run is logged. The
# podman stub reports this pasta's version line unless STUB_PODMAN_PASTA_VER says other.
  cat > "$STUBBIN/pasta" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${ENGINE_ARGS_FILE:-/dev/null}.pasta"
help="  --no-map-gw		Don't map gateway address to host"
[ -n "${STUB_PASTA_OLD:-}" ] || help="$help
  --map-guest-addr ADDR	Translate ADDR to refer to host"
[ "${1:-}" = --version ] && { printf 'pasta 2026_10_02.stub\nCopyright Red Hat\n'; exit 0; }
if [ -n "${STUB_PASTA_STDERR:-}" ]; then echo "$help" >&2; exit 1; fi
echo "$help"
exit 0
EOF
  chmod +x "$STUBBIN/pasta"

  # Stub pass: return a deterministic fake secret for any `pass show PATH`.
  cat > "$STUBBIN/pass" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = show ] && echo "stub-secret-for-${2:-}"
exit 0
EOF
  chmod +x "$STUBBIN/pass"
}

# Path-slug a project dir the same way the launcher does.
_slug() { printf '%s' "$1" | sed 's#[^a-zA-Z0-9]#-#g; s#^-*##'; }

# Host-side state dir for a project (under the isolated HOME).
state_dir() { printf '%s' "$AIRLOCK_HOME/.config/claude-airlock/state/$(_slug "$1")"; }

# Create a throwaway project dir; echoes its path.
mkproj() {
  local d="$BATS_TEST_TMPDIR/proj-${1:-p}"
  mkdir -p "$d/.airlock"
  printf '%s' "$d"
}

# Write a project's .airlock/config.
write_config() { mkdir -p "$1/.airlock"; printf '%s\n' "$2" > "$1/.airlock/config"; }

# Run the launcher for project $1 with the remaining args, hermetically.
# AIRLOCK_ENGINE is passed explicitly so a test can pin the engine; it defaults to
# $ENGINE, which itself defaults to the launcher's own default (podman).
# The environment every launch runs with (env -i), as an array so _launch and
# _launch_planted share one list.
_launch_env() {
  LAUNCH_ENV=(
    PATH="$STUBBIN:/usr/bin:/usr/sbin:/bin"
    HOME="$AIRLOCK_HOME"
    TERM=xterm
    AIRLOCK_ENGINE="${AIRLOCK_ENGINE_OVERRIDE:-$ENGINE}"
    AIRLOCK_IMAGE="claude-airlock:dev"
    AIRLOCK_SHARE_BASE="$SHARE_BASE"
    AIRLOCK_ROOTS=""
    CLAUDE_CODE_OAUTH_TOKEN="test-token"
    ENGINE_ARGS_FILE="$ENGINE_ARGS_FILE"
    ${AIRLOCK_PODMAN_NETWORK:+AIRLOCK_PODMAN_NETWORK="$AIRLOCK_PODMAN_NETWORK"}
    ${AIRLOCK_DNS:+AIRLOCK_DNS="$AIRLOCK_DNS"}
    ${AIRLOCK_EXTRA_MOUNTS:+AIRLOCK_EXTRA_MOUNTS="$AIRLOCK_EXTRA_MOUNTS"}
    ${AIRLOCK_MANAGED_SETTINGS:+AIRLOCK_MANAGED_SETTINGS="$AIRLOCK_MANAGED_SETTINGS"}
    ${AIRLOCK_AUTO_MODE_ENVIRONMENT:+AIRLOCK_AUTO_MODE_ENVIRONMENT="$AIRLOCK_AUTO_MODE_ENVIRONMENT"}
    ${AIRLOCK_SETTINGS:+AIRLOCK_SETTINGS="$AIRLOCK_SETTINGS"}
    ${AIRLOCK_HOST_RESOLV_FILES:+AIRLOCK_HOST_RESOLV_FILES="$AIRLOCK_HOST_RESOLV_FILES"}
    ${STUB_PASTA_OLD:+STUB_PASTA_OLD="$STUB_PASTA_OLD"}
    ${STUB_PASTA_STDERR:+STUB_PASTA_STDERR="$STUB_PASTA_STDERR"}
    ${STUB_PASTA_EXE+STUB_PASTA_EXE="$STUB_PASTA_EXE"}
    ${STUB_PODMAN_VERSION:+STUB_PODMAN_VERSION="$STUB_PODMAN_VERSION"}
    ${STUB_PODMAN_REMOTE:+STUB_PODMAN_REMOTE="$STUB_PODMAN_REMOTE"}
    ${STUB_PODMAN_INFO_FAIL:+STUB_PODMAN_INFO_FAIL="$STUB_PODMAN_INFO_FAIL"}
    ${STUB_PODMAN_PASTA_VER+STUB_PODMAN_PASTA_VER="$STUB_PODMAN_PASTA_VER"}
    ${AIRLOCK_TMP_BASE:+AIRLOCK_TMP_BASE="$AIRLOCK_TMP_BASE"}
    ${AIRLOCK_SHARE_MEMORY:+AIRLOCK_SHARE_MEMORY="$AIRLOCK_SHARE_MEMORY"}
    ${AIRLOCK_SHARE_HISTORY:+AIRLOCK_SHARE_HISTORY="$AIRLOCK_SHARE_HISTORY"}
    ${AIRLOCK_GIT_RO:+AIRLOCK_GIT_RO="$AIRLOCK_GIT_RO"}
    ${TEST_LOGICAL_PWD:+PWD="$TEST_LOGICAL_PWD"}
    ${AIRLOCK_PERSIST_LOGIN:+AIRLOCK_PERSIST_LOGIN="$AIRLOCK_PERSIST_LOGIN"}
    ${AIRLOCK_PERMISSION_MODE:+AIRLOCK_PERMISSION_MODE="$AIRLOCK_PERMISSION_MODE"}
    ${AIRLOCK_TZ:+AIRLOCK_TZ="$AIRLOCK_TZ"}
    ${TEST_TZ:+TZ="$TEST_TZ"}
    ${TEST_XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$TEST_XDG_RUNTIME_DIR"}
    ${TEST_SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$TEST_SSH_AUTH_SOCK"}
    ${TEST_COLORTERM:+COLORTERM="$TEST_COLORTERM"}
    ${FAKE_OWNERS:+FAKE_OWNERS="$FAKE_OWNERS"}
    ${FAKE_FSTYPE:+FAKE_FSTYPE="$FAKE_FSTYPE"}
    ${STUB_IMAGE_EGRESS_PROXY+STUB_IMAGE_EGRESS_PROXY="$STUB_IMAGE_EGRESS_PROXY"}
    ${STUB_IMAGE_INIT+STUB_IMAGE_INIT="$STUB_IMAGE_INIT"}
    ${STUB_IMAGE_MISSING:+STUB_IMAGE_MISSING="$STUB_IMAGE_MISSING"}
    ${STUB_RUN_EXIT:+STUB_RUN_EXIT="$STUB_RUN_EXIT"}
    ${STUB_TAKEN_NAMES:+STUB_TAKEN_NAMES="$STUB_TAKEN_NAMES"}
    ${TEST_AIRLOCK_CONFIG:+AIRLOCK_CONFIG="$TEST_AIRLOCK_CONFIG"}
    ${AIRLOCK_REQUIRE_INTERCEPT:+AIRLOCK_REQUIRE_INTERCEPT="$AIRLOCK_REQUIRE_INTERCEPT"}
    ${TEST_EGRESS_MODE:+AIRLOCK_EGRESS_MODE="$TEST_EGRESS_MODE"}
    ${TEST_EGRESS_PROXY:+AIRLOCK_EGRESS_PROXY="$TEST_EGRESS_PROXY"}
    ${TEST_EXTRA_EGRESS:+AIRLOCK_EXTRA_EGRESS="$TEST_EXTRA_EGRESS"}
    ${TEST_RUNTIME:+AIRLOCK_RUNTIME="$TEST_RUNTIME"}
    ${TEST_RUNSC:+AIRLOCK_RUNSC="$TEST_RUNSC"}
    ${TEST_MEMORY:+AIRLOCK_MEMORY="$TEST_MEMORY"}
    ${FAKE_PTRACE_SCOPE:+FAKE_PTRACE_SCOPE="$FAKE_PTRACE_SCOPE"}
  )
}

_launch() {
  local proj="$1"; shift
  cd "$proj" || return 1
  _launch_env
  env -i "${LAUNCH_ENV[@]}" bash "$AIRLOCK" "$@" </dev/null
}

# The same launch, run as a process whose PID is known before the launcher starts: a
# subshell calls $1 with its own PID ($BASHPID), then execs the launcher, which keeps that
# PID (exec env -> exec bash). Lets a test plant what a box would plant at the names the
# launcher's `$$` produces.
_launch_planted() {
  local fn="$1" proj="$2"; shift 2
  ( cd "$proj" || exit 1
    _launch_env
    "$fn" "$BASHPID"
    exec env -i "${LAUNCH_ENV[@]}" bash "$AIRLOCK" "$@" </dev/null )
}

# Run the launcher with NO AIRLOCK_ENGINE set at all, to exercise the built-in default.
_launch_default_engine() {
  local proj="$1"; shift
  cd "$proj" || return 1
  env -i \
    PATH="$STUBBIN:/usr/bin:/usr/sbin:/bin" \
    HOME="$AIRLOCK_HOME" \
    TERM=xterm \
    AIRLOCK_IMAGE="claude-airlock:dev" \
    AIRLOCK_SHARE_BASE="$SHARE_BASE" \
    AIRLOCK_ROOTS="" \
    CLAUDE_CODE_OAUTH_TOKEN="test-token" \
    ENGINE_ARGS_FILE="$ENGINE_ARGS_FILE" \
    AIRLOCK_TMP_BASE="$AIRLOCK_TMP_BASE" \
    bash "$AIRLOCK" "$@" </dev/null
}

# Just the "active groups" value from `egress show` for project $1.
active_groups() { _launch "$1" egress show | sed -n 's/^  active groups: //p'; }

# A pid that existed and has exited, for "a session that died" fixtures. NOT
# `sleep N & kill $!`: a signal that lands between fork and exec hits a subshell that has
# bats' traps and survives it, the child then becomes `sleep N`, and the `wait` blocks
# for N seconds (seen under a parallel run). A job that just exits has no such window.
dead_pid() { local p; : & p=$!; wait "$p" 2>/dev/null || true; printf '%s' "$p"; }

# The recorded engine argv (one token per line) from the last full launch.
engine_args() { cat "$ENGINE_ARGS_FILE" 2>/dev/null; }

# Which engine binary the launcher actually invoked.
invoked_engine() { sed -n 's/^ENGINE_INVOKED=//p' "$ENGINE_ARGS_FILE" 2>/dev/null | tail -1; }

# Session pidfiles ("<slug>/<pid>") that existed at the moment the last launch reached
# the engine, i.e. who had registered as holding that project's mounts.
live_sessions() { sed -n 's/^SESSION=//p' "$ENGINE_ARGS_FILE.sessions" 2>/dev/null; }

# The launcher's own pid for the last launch, so a test can assert that THIS session
# registered rather than accepting any pidfile that happened to be present.
launcher_pid() { sed -n 's/^LAUNCHER=//p' "$ENGINE_ARGS_FILE.sessions" 2>/dev/null | tail -1; }

# Did the last launch register ITSELF, under project $1's slug?
launcher_registered() {
  local pid; pid="$(launcher_pid)"
  [ -n "$pid" ] || return 1
  live_sessions | grep -qx "$(_slug "$1")/$pid"
}

# Negative assertion. A bare `! cmd` never trips errexit, so in the middle of a bats test
# it asserts nothing (only a test's last command counts). Use `refute cmd ...` instead.
refute() {
  if "$@"; then
    echo "refute: expected failure, but this succeeded: $*" >&2
    return 1
  fi
}

# install.sh compares the vendored Claude Code installer with https://claude.ai/install.sh
# on every run. This curl stub serves $1 as that URL and fails every other one, so a test
# that runs the installer never reaches the network. Pass image/claude-install.sh to play
# an upstream that matches (no drift, no "drift unknown" warning).
_stub_upstream_installer() {
  printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *claude.ai/install.sh) cat "%s"; exit 0 ;; esac; done\nexit 22\n' "$1" > "$STUBBIN/curl"
  chmod +x "$STUBBIN/curl"
}

# A terminal that never types, for tests that need the launcher blocked at a prompt (it asks
# only a terminal): sets TTY_STUB to a pty's path. A background process holds its master
# open until whoever opened the other end has closed it (3 s grace, 60 s at most).
tty_stub() {
  local fd
  exec {fd}< <(exec 3>&-; python3 -I -c '
import os, select, time
m, s = os.openpty()
print(os.ttyname(s), flush=True)
os.close(s)
t = time.time()
while time.time() - t < 60:
    time.sleep(0.2)
    try:
        if select.select([m], [], [], 0)[0]:
            os.read(m, 1024)
    except OSError:
        if time.time() - t > 3:
            break
')
  read -r TTY_STUB <&"$fd"
  exec {fd}<&-
}
