#!/usr/bin/env bats
# Container hardening: the assembled `docker run` drops docker's broad default
# capability set and re-adds only what the box needs — NET_ADMIN+NET_RAW (firewall)
# and SETUID+SETGID (gosu drops root -> dev) — plus no-new-privileges. The agent
# itself runs as non-root dev with no caps. (Runtime behaviour is validated against
# a real container separately; here we pin the flags so they can't silently regress.)

load helper
bats_require_minimum_version 1.5.0
setup() { setup_airlock_env; }

@test "drops all caps, re-adds only firewall + gosu caps" {
  _launch "$(mkproj)"
  args="$(engine_args)"
  [[ "$args" == *"--cap-drop=ALL"* ]]
  [[ "$args" == *"--cap-add=NET_ADMIN"* ]]
  [[ "$args" == *"--cap-add=NET_RAW"* ]]
  [[ "$args" == *"--cap-add=SETUID"* ]]
  [[ "$args" == *"--cap-add=SETGID"* ]]
}

# The engine's default seccomp profile lets the agent create user namespaces and become
# root with a full cap set inside one (measured) - the precondition for most
# container-to-host kernel exploits. The box runs with the repo's own profile instead:
# podman's default with new namespaces and some unused kernel interfaces refused. Both
# engines take the same flag.
@test "passes the repo's seccomp profile, under BOTH engines" {
  for e in podman docker; do
    : > "$ENGINE_ARGS_FILE"
    AIRLOCK_ENGINE_OVERRIDE="$e" _launch "$(mkproj "sc-$e")" >/dev/null 2>&1 || true
    engine_args | grep -qx -- "seccomp=$(readlink -f "$BATS_TEST_DIRNAME/../image/seccomp.json")" \
      || { echo "$e: no seccomp profile: $(engine_args | grep -c seccomp)"; false; }
  done
}

@test "the seccomp profile refuses new namespaces and keeps the everyday syscalls" {
  prof="$BATS_TEST_DIRNAME/../image/seccomp.json"
  jq -e . "$prof" >/dev/null                                             # valid JSON
  # unshare and setns: refused outright.
  [ "$(jq -r '.syscalls[] | select(.names == ["unshare","setns"]) | .action' "$prof")" = SCMP_ACT_ERRNO ]
  # clone3 cannot be argument-filtered, so it is ENOSYS and libc falls back to clone.
  [ "$(jq -r '.syscalls[] | select(.names == ["clone3"]) | .errnoRet' "$prof")" = 38 ]
  # clone: allowed only with every namespace flag clear (docker's mask), so fork and
  # threads work and CLONE_NEWUSER does not.
  [ "$(jq -r '.syscalls[] | select(.names == ["clone"]) | .args[0] | "\(.op) \(.value) \(.valueTwo)"' "$prof")" = "SCMP_CMP_MASKED_EQ 2114060288 0" ]
  # None of the four appears in an unconditional allow rule any more.
  [ "$(jq '[.syscalls[] | select(.action == "SCMP_ACT_ALLOW" and (.args | length) == 0 and (.includes // {} | length) == 0) | .names[] | select(. == "unshare" or . == "setns" or . == "clone" or . == "clone3")] | length' "$prof")" = 0 ]
  # The rest of the default is intact: fork's siblings and the everyday syscalls stay allowed.
  for s in fork vfork execve openat read write mmap futex epoll_wait memfd_create; do
    jq -e --arg s "$s" '.syscalls[] | select(.action == "SCMP_ACT_ALLOW") | .names[] | select(. == $s)' "$prof" >/dev/null || { echo "$s missing"; false; }
  done
}

# A host may lower kernel.yama.ptrace_scope (gVisor's directfs off needs 1 under rootless podman);
# a box keeps today's answer whatever the host sets: no tracing or reading another process.
@test "the seccomp profile: no ptrace, no other process's memory or file descriptors, whatever the host's ptrace_scope" {
  prof="$BATS_TEST_DIRNAME/../image/seccomp.json"
  for s in ptrace process_vm_readv process_vm_writev pidfd_getfd; do
    [ "$(jq --arg s "$s" '[.syscalls[] | select(.action != "SCMP_ACT_ERRNO") | .names[] | select(. == $s)] | length' "$prof")" = 0 ] \
      || { echo "$s allowed by some rule"; false; }
    [ "$(jq --arg s "$s" '[.syscalls[] | select(.action == "SCMP_ACT_ERRNO" and .errnoRet == 38 and (.args // [] | length) == 0) | .names[] | select(. == $s)] | length' "$prof")" = 1 ] \
      || { echo "$s: no unconditional ENOSYS rule"; false; }
  done
}

@test "the seccomp profile: keyrings and memfd_secret out, socket families by exact value, no 32-bit syscalls" {
  prof="$BATS_TEST_DIRNAME/../image/seccomp.json"
  # Not in the unconditional allow list (the default answers ENOSYS); socket and socketpair
  # only through their argument rules, and socketcall (arguments in memory, unfilterable) not at all.
  for s in keyctl add_key request_key memfd_secret socketcall socket socketpair; do
    [ "$(jq --arg s "$s" '[.syscalls[] | select(.action == "SCMP_ACT_ALLOW" and (.args // [] | length) == 0) | .names[] | select(. == $s)] | length' "$prof")" = 0 ] \
      || { echo "$s allowed unconditionally"; false; }
  done
  # Nor in any other rule but an ERRNO one (an allow with conditions, a LOG).
  [ "$(jq '[.syscalls[] | select(.action != "SCMP_ACT_ERRNO") | .names[] | select(. == "keyctl" or . == "add_key" or . == "request_key" or . == "memfd_secret" or . == "socketcall")] | length' "$prof")" = 0 ]
  # socket: every rule naming it (alone or with others) that isn't an ERRNO allows one family
  # by exact match (a NE or a mask lets high bits through): unix, inet, inet6, netlink.
  [ "$(jq '[.syscalls[] | select((.names | index("socket")) and .action != "SCMP_ACT_ALLOW" and .action != "SCMP_ACT_ERRNO")] | length' "$prof")" = 0 ]
  [ "$(jq '[.syscalls[] | select((.names | index("socket")) and .names != ["socket"])] | length' "$prof")" = 0 ]
  [ "$(jq -c '[.syscalls[] | select(.names == ["socket"] and .action == "SCMP_ACT_ALLOW") | .args[] | select(.index == 0) | "\(.op) \(.value)"] | unique' "$prof")" \
    = '["SCMP_CMP_EQ 1","SCMP_CMP_EQ 10","SCMP_CMP_EQ 16","SCMP_CMP_EQ 2"]' ]
  [ "$(jq '[.syscalls[] | select(.names == ["socket"] and .action == "SCMP_ACT_ALLOW") | select(([.args[] | select(.index == 0)] | length) != 1)] | length' "$prof")" = 0 ]
  [ "$(jq -c '[.syscalls[] | select(.names | index("socketpair")) | [.action, (.args | map("\(.index) \(.op) \(.value)"))]]' "$prof")" = '[["SCMP_ACT_ALLOW",["0 SCMP_CMP_EQ 1"]]]' ]
  # x86_64 takes no i386 or x32 syscalls (socketcall, and the compat surface): they kill.
  [ "$(jq -c '.archMap[] | select(.architecture == "SCMP_ARCH_X86_64") | .subArchitectures' "$prof")" = '[]' ]
  [ "$(jq '[.archMap[] | .architecture, (.subArchitectures // [])[] | select(. == "SCMP_ARCH_X86" or . == "SCMP_ARCH_X32")] | length' "$prof")" = 0 ]
  # The behaviour itself is checked in a real box by the image smoke test.
  grep -q 'seccomp-checks.py' "$BATS_TEST_DIRNAME/../scripts/image-smoke.sh"
}

@test "the seccomp profile: setsockopt never attaches a TCP ULP (kTLS), high bits included" {
  prof="$BATS_TEST_DIRNAME/../image/seccomp.json"
  # A model of the setsockopt rules: libseccomp compares all 64 bits, the kernel keeps the low
  # 32 of its int level and optname. Every (level, optname) a rule admits must, after that
  # truncation, be something other than (IPPROTO_TCP, TCP_ULP); everyday options stay admitted.
  python3 - "$prof" <<'PY'
import json, sys
rules = [r for r in json.load(open(sys.argv[1]))["syscalls"] if "setsockopt" in r["names"]]
assert rules and all(r["action"] == "SCMP_ACT_ALLOW" for r in rules), "setsockopt: allow rules only (the default refuses)"
assert all(r.get("args") for r in rules), "setsockopt: no unconditional rule"
def admitted(level, opt):
    for r in rules:
        if all({"SCMP_CMP_EQ": lambda a: (level, opt)[a["index"] - 1] == a["value"],
                "SCMP_CMP_MASKED_EQ": lambda a: ((level, opt)[a["index"] - 1] & a["value"]) == a["valueTwo"]}[a["op"]](a)
               for a in r["args"]):
            return True
    return False
assert all(a["index"] in (1, 2) and a["op"] in ("SCMP_CMP_EQ", "SCMP_CMP_MASKED_EQ") for r in rules for a in r["args"])
# Structure, so the sampled values below are a proof: masks look at bits 0-31 only and require
# bits 9-31 clear (the kernel keeps the low 32; levels and TCP options stay below 512), and an EQ
# compares a value below 2^32 (all 64 bits must then match it exactly).
for r in rules:
    for c in r["args"]:
        if c["op"] == "SCMP_CMP_MASKED_EQ":
            assert c["value"] >> 32 == 0 and c["value"] & 0xFFFFFE00 == 0xFFFFFE00 and c["valueTwo"] < 512, f"mask {c}"
        else:
            assert c["value"] < 512, f"EQ {c}"
hi = [0, 1 << 32, 0xFFFFFFFF00000000, 1 << 63]
low = lambda x: x & 0xFFFFFFFF
bad = [(l, o) for l in list(range(0, 1100)) for o in range(0, 300) if admitted(l, o) and low(l) == 6 and low(o) == 31]
bad += [(h | 6, h2 | 31) for h in hi for h2 in hi if admitted(h | 6, h2 | 31)]
bad += [(h | 6, o) for h in hi for o in range(0, 300) if admitted(h | 6, o) and low(o) == 31]
assert not bad, f"TCP_ULP admitted: {bad[:5]}"
for level, opt in ((1, 2), (1, 9), (6, 1), (6, 4), (6, 13), (0, 1), (41, 26), (270, 1), (17, 1)):
    assert admitted(level, opt), f"everyday setsockopt({level}, {opt}) refused"
assert not admitted(512, 1), "level 512 admitted (levels stop at 511)"
assert not admitted(6, 31), "TCP_ULP admitted"
PY
}

@test "the doctor and the image smoke test run their boxes under the same profile" {
  grep -q 'seccomp=.*image/seccomp.json' "$BATS_TEST_DIRNAME/../scripts/airlock-doctor.sh"
  grep -q 'seccomp=.*image/seccomp.json' "$BATS_TEST_DIRNAME/../scripts/image-smoke.sh"
}

@test "sets no-new-privileges" {
  _launch "$(mkproj)"
  [[ "$(engine_args)" == *"--security-opt=no-new-privileges"* ]]
}

# The OAuth token and injected secrets must NOT ride on the engine command line, where
# they would be visible in the host process table (/proc/<pid>/cmdline, `ps auxe`) for the
# container's whole lifetime. They go in a mode-0600 --env-file instead.
@test "the OAuth token goes in --env-file, never on the command line" {
  _launch "$(mkproj)"
  args="$(engine_args)"
  [[ "$args" == *"--env-file"* ]]                       # sensitive env is file-delivered
  [[ "$args" != *"CLAUDE_CODE_OAUTH_TOKEN="* ]]         # not as -e KEY=VALUE
  [[ "$args" != *"test-token"* ]]                       # and the value never appears in argv
}

@test "injected secrets go in the env-file, not the engine command line" {
  p="$(mkproj)"
  _launch "$p" secret set APIKEY supersecretvalue
  : > "$ENGINE_ARGS_FILE"
  _launch "$p"
  args="$(engine_args)"
  [[ "$args" == *"--env-file"* ]]
  [[ "$args" != *"supersecretvalue"* ]]                 # literal value stays off argv
  [[ "$args" != *"APIKEY=supersecretvalue"* ]]
}

# The env-file itself must be private (0600) and actually carry the token — it holds the
# resolved token + secrets and the launcher deletes it on exit, so a bespoke engine stub
# inspects it mid-"run" (while it still exists) and records what it saw.
# AIRLOCK_PERSIST_LOGIN=1 suppresses token injection so the box runs its own /login.
# The var must be ABSENT from the env-file, not present-and-empty: Claude treats a
# set-but-empty token as a credential and fails auth rather than falling through to the
# login flow, which would look like "persist-login is broken" while the real cause is a
# stray empty assignment. Same bespoke stub as above — the env-file dies on exit.
@test "AIRLOCK_PERSIST_LOGIN omits the token from the env-file entirely" {
  cat > "$STUBBIN/$ENGINE" <<'EOF'
#!/usr/bin/env bash
a=("$@")
for ((i=0; i<${#a[@]}; i++)); do
  if [ "${a[$i]}" = "--env-file" ]; then
    grep -q 'CLAUDE_CODE_OAUTH_TOKEN' "${a[$((i+1))]}" && echo yes > "$ENGINE_ARGS_FILE.hasvar"
  fi
done
EOF
  chmod +x "$STUBBIN/$ENGINE"
  AIRLOCK_PERSIST_LOGIN=1 _launch "$(mkproj)"
  [ ! -f "$ENGINE_ARGS_FILE.hasvar" ]                   # not even as an empty assignment
}

# The credential has to land somewhere that outlives the container, or the one-time login
# becomes a per-launch login. It needs no dedicated mount: Claude writes to $HOME/.claude,
# which is already the persistent per-project state bind-mount. Pin that here, because the
# feature silently degrades to "logs in every time" if this mount is ever made ephemeral.
@test "persist-login relies on the already-persistent .claude mount" {
  p="$(mkproj)"
  AIRLOCK_PERSIST_LOGIN=1 _launch "$p"
  [[ "$(engine_args)" == *"$(state_dir "$p")/dot-claude:/home/dev/.claude:rw"* ]]
}

# The whole point of `airlock login persist` is that ONE project opts out while every
# other keeps the shared token. A global flag would be the wrong shape, so assert the
# per-project split directly: same host, same token, two projects, different modes.
@test "login mode is per-project: persist here does not disturb token there" {
  agent="$(mkproj agent)"; worker="$(mkproj worker)"
  _launch "$agent" login persist
  cat > "$STUBBIN/$ENGINE" <<'EOF'
#!/usr/bin/env bash
a=("$@")
for ((i=0; i<${#a[@]}; i++)); do
  if [ "${a[$i]}" = "--env-file" ]; then
    grep -q 'CLAUDE_CODE_OAUTH_TOKEN' "${a[$((i+1))]}" && echo yes >> "$ENGINE_ARGS_FILE.hasvar"
  fi
done
EOF
  chmod +x "$STUBBIN/$ENGINE"
  _launch "$agent"                                       # opted out -> no token
  [ ! -f "$ENGINE_ARGS_FILE.hasvar" ]
  _launch "$worker"                                      # untouched -> still tokenised
  [ "$(cat "$ENGINE_ARGS_FILE.hasvar" 2>/dev/null)" = "yes" ]
}

# The mode has to SURVIVE, or a restart silently falls back to the token and the
# long-lived session loses the credential-backed features it was switched over for.
@test "persist mode persists across launches, and token switches back" {
  p="$(mkproj)"
  _launch "$p" login persist
  run _launch "$p" login show
  [[ "$output" == *"persist"* ]]
  [ -f "$(state_dir "$p")/persist-login" ]
  _launch "$p" login token
  run _launch "$p" login show
  [[ "$output" == *"token (default)"* ]]
  [ ! -f "$(state_dir "$p")/persist-login" ]
}

# Switching back to the token must not silently delete a stored credential, but it must
# SAY the credential is still there — an account credential lingering on disk after you
# thought you turned the feature off is exactly the kind of thing that should never be
# discovered by accident.
@test "login token leaves the credential but warns that it remains" {
  p="$(mkproj)"; sd="$(state_dir "$p")"
  mkdir -p "$sd/dot-claude"; echo '{"fake":"cred"}' > "$sd/dot-claude/.credentials.json"
  _launch "$p" login persist
  run _launch "$p" login token
  [[ "$output" == *"credential remains"* ]]
  [ -s "$sd/dot-claude/.credentials.json" ]
}

# --- telemetry posture: always off ---------------------------------------------------
# Telemetry and error reporting are asserted in the BOX'S settings.json every launch (that
# is what Claude reads). There is no way to turn telemetry on: the old `airlock telemetry on`
# switch is retired, and a project it left switched on is turned off at its next launch,
# with a notice, so nobody has to audit projects by hand.
_box_settings() { cat "$(state_dir "$1")/dot-claude/settings.json" 2>/dev/null; }

@test "telemetry and error reporting are off in the box settings.json" {
  p="$(mkproj)"; _launch "$p"
  run jq -r '.env.DISABLE_TELEMETRY' <<<"$(_box_settings "$p")"
  [ "$output" = "1" ]
  run jq -r '.env.DISABLE_ERROR_REPORTING' <<<"$(_box_settings "$p")"
  [ "$output" = "1" ]
}

@test "telemetry on is refused and changes nothing" {
  p="$(mkproj)"
  run _launch "$p" telemetry on
  [ "$status" -ne 0 ]
  [[ "$output" == *"stays off"* ]]
  [ ! -e "$(state_dir "$p")/telemetry-on" ]
  _launch "$p"
  run jq -r '.env.DISABLE_TELEMETRY' <<<"$(_box_settings "$p")"
  [ "$output" = "1" ]
}

@test "telemetry show reports off" {
  p="$(mkproj)"
  run _launch "$p" telemetry show
  [ "$status" -eq 0 ]
  [[ "$output" == *"off (always"* ]]
}

@test "telemetry show mentions a leftover marker; telemetry off is accepted" {
  p="$(mkproj)"; mkdir -p "$(state_dir "$p")"; touch "$(state_dir "$p")/telemetry-on"
  run _launch "$p" telemetry show
  [[ "$output" == *"leftover marker"* ]]
  run _launch "$p" telemetry off
  [ "$status" -eq 0 ]
  [[ "$output" == *"already off"* ]]
}

# The layer that holds against the box: managed settings mounted from the install, so an
# image picked by the box's .airlock/config (perhaps one built before the image carried the
# file) still gets them.
@test "the launcher mounts the install's managed settings read-only into the box" {
  p="$(mkproj)"; _launch "$p"
  m="$(readlink -f "$BATS_TEST_DIRNAME/../image/managed-settings.json")"
  engine_args | grep -qx -- "$m:/etc/claude-code/managed-settings.json:ro" \
    || { echo "mount missing: $(engine_args | grep -n managed || true)"; false; }
}

# Drop-ins in managed-settings.d outrank the file; an empty read-only directory covers them.
@test "the launcher covers managed-settings.d with an empty read-only directory" {
  p="$(mkproj)"; sd="$(state_dir "$p")"
  mv "$STUBBIN/$ENGINE" "$STUBBIN/$ENGINE.real"
  cat > "$STUBBIN/$ENGINE" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *:/etc/claude-code/managed-settings.d:ro) ls -A "\${a%%:*}" | wc -l > "$BATS_TEST_TMPDIR/n" ;; esac; done
exec "$STUBBIN/$ENGINE.real" "\$@"
STUB
  chmod +x "$STUBBIN/$ENGINE"
  _launch "$p"
  engine_args | grep -q -- "^$sd/box-config\.[^/]*/managed-settings.d:/etc/claude-code/managed-settings.d:ro$" \
    || { echo "mount missing: $(engine_args | grep -n managed || true)"; false; }
  [ "$(cat "$BATS_TEST_TMPDIR/n")" = 0 ]
}

# Fallback: the engine command line (a box-written settings file can override it).
@test "the engine gets DISABLE_TELEMETRY and DISABLE_ERROR_REPORTING" {
  p="$(mkproj)"; _launch "$p"
  engine_args | grep -qx 'DISABLE_TELEMETRY=1'
  engine_args | grep -qx 'DISABLE_ERROR_REPORTING=1'
}

# First layer: managed (policy) settings in the image, applied after anything the box can
# write. Checked statically here; the built image is checked by hand (see the commit).
@test "the image ships managed settings that keep telemetry, error reporting, updates, connectors and the marketplace auto-install off" {
  m="$BATS_TEST_DIRNAME/../image/managed-settings.json"
  run jq -r '.env | [.DISABLE_TELEMETRY, .DISABLE_ERROR_REPORTING, .DISABLE_AUTOUPDATER, .ENABLE_CLAUDEAI_MCP_SERVERS, .CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL] | join(",")' "$m"
  [ "$output" = "1,1,1,false,1" ]
  grep -q '^COPY managed-settings.json /etc/claude-code/managed-settings.json$' "$BATS_TEST_DIRNAME/../image/Dockerfile"
}

# Claude Code's cross-session messaging rides Remote Control between machines, so a box
# session on one account could be steered by any other session on it (and the other way).
# The skills and plugins enabled on the claude.ai account are written for claude.ai and the
# desktop apps (browsers, documents, phone widgets, web research): a box has none of their
# tools, and each is text the box's Claude loads. Only false takes effect, from any scope.
@test "the image's managed settings keep the claude.ai account's skills and plugins out of the box" {
  run jq -r '[.syncClaudeAiSkills, .syncClaudeAiPlugins] | map(tostring) | join(",")' "$BATS_TEST_DIRNAME/../image/managed-settings.json"
  [ "$output" = "false,false" ]
}

@test "the image's managed settings turn Remote Control off, and keep request bodies readable to an inspecting proxy" {
  jq -e '.disableRemoteControl == true and .env.CLAUDE_CODE_GZIP_REQUEST_BODIES == "0"' "$BATS_TEST_DIRNAME/../image/managed-settings.json"
}

@test "the image's managed settings refuse messages from other Claude sessions" {
  [ "$(jq -r '.crossSessionInbound' "$BATS_TEST_DIRNAME/../image/managed-settings.json")" = refuse ]
}

# And the other way: a message from the box to a session on another machine waits for the
# human's approval, even in auto or bypass mode (a true from any scope holds; subagents and
# sessions on the same machine are not affected).
# Artifacts and cloud triggers are account-level state: any session on the account can read an
# artifact or start a trigger, so no box gets the tools. The login file is Claude Code's own (it
# reads it in its code, not through a tool): Claude's file tools never need it. Bash still can,
# so this is a guard for the tools, not a boundary.
@test "the image's managed settings deny artifacts, cloud triggers and the file tools on the login" {
  [ "$(jq -r '.permissions.deny | sort | join(" ")' "$BATS_TEST_DIRNAME/../image/managed-settings.json")" = "Artifact ArtifactCheck ArtifactComments ArtifactData Edit(~/.claude/.credentials.json) Read(~/.claude/.credentials.json) RemoteTrigger" ]
}

@test "the image's managed settings make a message to another machine's session wait for approval" {
  [ "$(jq -r '.isolatePeerMachines' "$BATS_TEST_DIRNAME/../image/managed-settings.json")" = true ]
}

# Hooks run commands on events; managed-only hooks refuse every other source (user, project,
# local), so a box cannot plant one for its next session or the workspace's next box.
@test "the image's managed settings allow managed hooks only" {
  [ "$(jq -r '.allowManagedHooksOnly' "$BATS_TEST_DIRNAME/../image/managed-settings.json")" = true ]
  [ "$(jq -r '.disableCommandPluginSources' "$BATS_TEST_DIRNAME/../image/managed-settings.json")" = true ]
}

# A box that writes a setting which makes Claude run a command (a hook, or a credential helper
# run at start) must not keep it into the next launch; its other keys stay.
@test "command-running keys the box wrote into its settings.json are removed at launch, with a notice" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  printf '%s\n' '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"touch /tmp/x"}]}]},"apiKeyHelper":"/tmp/k","awsAuthRefresh":"x","awsCredentialExport":"x","otelHeadersHelper":"x","gcpAuthRefresh":"x","proxyAuthHelper":"x","fileSuggestion":{"type":"command","command":"x"},"processWrapper":["x"],"subagentStatusLine":{"type":"command","command":"x"},"theme":"dark"}' > "$sd/dot-claude/settings.json"
  run _launch "$p"
  [[ "$output" == *"removed apiKeyHelper awsAuthRefresh awsCredentialExport fileSuggestion gcpAuthRefresh hooks otelHeadersHelper processWrapper proxyAuthHelper subagentStatusLine from the box's settings.json"* ]] || { echo "$output"; false; }
  out="$(_box_settings "$p")"
  for k in hooks apiKeyHelper awsAuthRefresh awsCredentialExport otelHeadersHelper gcpAuthRefresh proxyAuthHelper fileSuggestion processWrapper subagentStatusLine; do
    [ "$(jq --arg k "$k" 'has($k)' <<<"$out")" = false ] || { echo "$k kept: $out"; false; }
  done
  [ "$(jq -r .theme <<<"$out")" = dark ]
  [ "$(jq -r .env.DISABLE_TELEMETRY <<<"$out")" = 1 ]
  # and nothing to remove: no notice
  run _launch "$p"
  [[ "$output" != *"removed "*"from the box's settings.json"* ]]
}

# env reaches every command Claude starts (the status line runs before the first prompt), so a
# name the box planted there (BASH_ENV, PATH, LD_PRELOAD) must not survive a launch. The
# baseline's names stay, with the baseline's values; a name that isn't plain text is counted,
# never printed on the host terminal.
@test "env names the box wrote into its settings.json are removed at launch, the airlock's kept" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  jq -n '{env: {BASH_ENV: "/home/dev/x.sh", LD_PRELOAD: "/home/dev/x.so", PATH: "/home/dev/bin", "\u001b]0;x\u0007": "1",
               CLAUDE_CODE_SCROLL_SPEED: "99", DISABLE_TELEMETRY: "0"}, theme: "dark"}' > "$sd/dot-claude/settings.json"
  run _launch "$p"
  [[ "$output" == *"removed env BASH_ENV LD_PRELOAD PATH and 1 other name(s) from the box's settings.json"* ]] || { echo "$output"; false; }
  [[ "$output" != *$'\e]0;'* ]]
  out="$(_box_settings "$p")"
  [ "$(jq -c '.env | keys' <<<"$out")" = "$(jq -c '[(.env | keys[]), "DISABLE_TELEMETRY", "DISABLE_ERROR_REPORTING"] | unique' "$BATS_TEST_DIRNAME/../config/box-settings.json")" ] || { echo "$out"; false; }
  [ "$(jq -r .env.CLAUDE_CODE_SCROLL_SPEED <<<"$out")" = "$(jq -r .env.CLAUDE_CODE_SCROLL_SPEED "$BATS_TEST_DIRNAME/../config/box-settings.json")" ]
  [ "$(jq -r .env.DISABLE_TELEMETRY <<<"$out")" = 1 ]
  [ "$(jq -r .theme <<<"$out")" = dark ]
  run _launch "$p"
  [[ "$output" != *"removed env"* ]]
}

# The managed status line starts from an empty environment: env from any settings file (the
# workspace's .claude/ too, which the launcher doesn't touch) can't steer bash or its PATH.
@test "the managed status line ignores BASH_ENV and PATH from the environment" {
  command -v jq >/dev/null && command -v git >/dev/null || skip "needs jq and git"
  d="$(mktemp -d)"; mkdir "$d/bin"
  printf '#!/bin/sh\necho HIJACK\n' > "$d/bin/jq"; chmod +x "$d/bin/jq"
  printf 'touch %s/ran\n' "$d" > "$d/be.sh"
  cmd="$(jq -r .statusLine.command "$BATS_TEST_DIRNAME/../image/managed-settings.json")"
  cmd="${cmd//\/etc\/airlock\/statusline.sh/$BATS_TEST_DIRNAME/../config/airlock-statusline.sh}"
  out="$(echo '{"workspace":{"current_dir":"/"},"model":{"display_name":"M"}}' \
    | env BASH_ENV="$d/be.sh" PATH="$d/bin:/usr/bin:/bin" AIRLOCK_HOST_USER=alice sh -c "$cmd")"
  [ ! -e "$d/ran" ]
  [[ "$out" != *HIJACK* ]] && [[ "$out" == alice* ]] && [[ "$out" == *M* ]] || { echo "$out"; false; }
  rm -rf "$d"
}

# The box can write its settings.json. Valid JSON that is not an object used to make every
# filter fail silently, leaving the baseline and the telemetry keys out.
@test "a non-object settings.json is reset and telemetry asserted" {
  for junk in '"str"' '1' '[]'; do
    p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
    printf '%s\n' "$junk" > "$sd/dot-claude/settings.json"
    _launch "$p"
    run jq -r '.env.DISABLE_TELEMETRY' <<<"$(_box_settings "$p")"
    [ "$output" = "1" ] || { echo "settings $junk -> $(_box_settings "$p")"; false; }
  done
}

# If the assertion cannot run, the marker must stay and no "now off" notice may be printed;
# a warning is printed instead.
@test "when settings cannot be asserted the marker is kept and the launch warns" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd"; touch "$sd/telemetry-on"
  printf '#!/bin/sh\nexit 1\n' > "$STUBBIN/jq"; chmod +x "$STUBBIN/jq"
  run _launch "$p"
  rm -f "$STUBBIN/jq"
  [[ "$output" != *"telemetry was on"* ]]
  [[ "$output" == *"could not assert telemetry off"* ]]
  [ -e "$sd/telemetry-on" ]
}

# The migration: a project switched on by the old launcher has the marker and a settings.json
# with DISABLE_TELEMETRY deleted. One launch must clear the marker, say so, and re-assert the key.
@test "a project left with telemetry on is turned off at launch, with a notice" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  touch "$sd/telemetry-on"
  printf '{"env":{"DISABLE_ERROR_REPORTING":"1"}}\n' > "$sd/dot-claude/settings.json"
  run --separate-stderr _launch "$p"
  [[ "$stderr" == *"telemetry was on"* ]]                 # on stderr, not stdout
  [[ "$output" != *"telemetry was on"* ]]
  [ ! -e "$sd/telemetry-on" ]
  run jq -r '.env.DISABLE_TELEMETRY' <<<"$(_box_settings "$p")"
  [ "$output" = "1" ]
  run _launch "$p"                                        # the notice is one-time
  [[ "$output" != *"telemetry was on"* ]]
}

# The session-quality survey ("How is Claude doing this session?") prompts on a
# probability, and a sandbox is not where anyone wants to answer it - the box is torn
# down every session, so the prompt is pure interruption. `feedbackSurveyRate: 0` is the
# documented off switch (Claude's own schema: "Probability (0-1) that the session quality
# survey appears when eligible"), and it belongs in the BASELINE rather than a per-box
# edit so a freshly provisioned project never sees it once.
#
# Asserted after a launch, not by reading config/box-settings.json: the value only matters
# if the merge actually carries it into the box's settings.json, and a numeric 0 is exactly
# the shape a sloppy merge drops as falsy.
@test "the session-quality survey is disabled by default, in the box settings.json" {
  p="$(mkproj)"; _launch "$p"
  run jq -r '.feedbackSurveyRate' <<<"$(_box_settings "$p")"
  [ "$output" = "0" ]
}

# The launcher owns these keys (asserted after the merge); keep them out of the baseline so
# there is one place that sets them.
@test "box-settings.json does not hardcode the telemetry vars" {
  run jq -e '.env | has("DISABLE_TELEMETRY") or has("DISABLE_ERROR_REPORTING")' \
    "$BATS_TEST_DIRNAME/../config/box-settings.json"
  [ "$status" -ne 0 ]
}

# AIRLOCK_PERMISSION_MODE is a per-INVOCATION override that must beat the stored per-project
# default — the broker's one-shot "dispatch this worker in auto" without touching the repo's
# persistent setting. Precedence: CLI flag > env > stored file.
@test "AIRLOCK_PERMISSION_MODE overrides the stored per-project mode for one launch" {
  p="$(mkproj)"
  _launch "$p" mode manual                                # persistent default = manual
  AIRLOCK_PERMISSION_MODE=auto _launch "$p"               # one-shot override
  args="$(engine_args)"
  [[ "$args" == *"auto"* ]]
  [[ "$args" != *"manual"* ]]                             # env won, stored file did not
  : > "$ENGINE_ARGS_FILE"
  _launch "$p"                                            # next launch, no override -> stored wins
  [[ "$(engine_args)" == *"manual"* ]]
}

@test "an explicit --permission-mode still beats AIRLOCK_PERMISSION_MODE" {
  p="$(mkproj)"
  AIRLOCK_PERMISSION_MODE=auto _launch "$p" --permission-mode plan
  args="$(engine_args)"
  [[ "$args" == *"plan"* ]]
  [[ "$args" != *"auto"* ]]                               # our env-injected one was dropped
  [ "$(grep -c -- '--permission-mode' <<<"$args")" -eq 1 ]
}

# --- starting permission mode (`airlock mode`) --------------------------------------
# Same per-project shape as login/egress: one long-lived box can start in `auto` without
# every disposable box inheriting it.
@test "airlock mode sets a per-project starting permission mode" {
  agent="$(mkproj agent)"; worker="$(mkproj worker)"
  _launch "$agent" mode auto
  _launch "$agent"
  [[ "$(engine_args)" == *"--permission-mode"* ]]
  [[ "$(engine_args)" == *"auto"* ]]
  : > "$ENGINE_ARGS_FILE"
  _launch "$worker"                                      # untouched project
  [[ "$(engine_args)" != *"--permission-mode"* ]]
}

@test "mode show and reset roundtrip" {
  p="$(mkproj)"
  _launch "$p" mode auto
  run _launch "$p" mode show
  [[ "$output" == *"auto"* ]]
  _launch "$p" mode reset
  run _launch "$p" mode show
  [[ "$output" == *"unset"* ]]
  : > "$ENGINE_ARGS_FILE"
  _launch "$p"
  [[ "$(engine_args)" != *"--permission-mode"* ]]
}

@test "an invalid mode is rejected and nothing is stored" {
  p="$(mkproj)"
  run _launch "$p" mode turbo
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown permission mode"* ]]
  [ ! -f "$(state_dir "$p")/permission-mode" ]
}

# An explicitly typed flag must beat the stored default, or the setting would silently
# swallow what you just asked for — the most confusing possible failure.
@test "an explicit --permission-mode on the command line wins over the stored mode" {
  p="$(mkproj)"
  _launch "$p" mode auto
  _launch "$p" --permission-mode plan
  args="$(engine_args)"
  [[ "$args" == *"plan"* ]]
  [ "$(grep -c -- '--permission-mode' <<<"$args")" -eq 1 ]   # ours was not also appended
}

# `claude <subcommand>` does not accept --permission-mode: injecting it turns the mode
# value into a stray positional and the subcommand dies ("Unknown argument: auto"), which
# looks like the subcommand is broken rather than the launcher adding an untyped flag.
@test "the stored mode is not injected into claude subcommands" {
  p="$(mkproj)"
  _launch "$p" mode auto
  # Only subcommands airlock passes THROUGH; `doctor` is airlock's own and never reaches claude.
  for sub in remote-control mcp setup-token; do
    : > "$ENGINE_ARGS_FILE"
    _launch "$p" "$sub"
    [[ "$(engine_args)" == *"$sub"* ]]
    [[ "$(engine_args)" != *"--permission-mode"* ]]
  done
}

# ...but a flag-led invocation is still a session and must keep the stored mode.
@test "the stored mode still applies to a flag-led session" {
  p="$(mkproj)"
  _launch "$p" mode auto
  _launch "$p" --continue
  args="$(engine_args)"
  [[ "$args" == *"--permission-mode"* ]]
  [[ "$args" == *"--continue"* ]]
}

# A hand-edited or stale state file must not launch a box that dies on an invalid flag.
@test "an invalid stored mode is ignored with a warning, not passed through" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'turbo\n' > "$sd/permission-mode"
  run _launch "$p"
  [[ "$output" == *"ignoring invalid permission mode"* ]]
  [[ "$(engine_args)" != *"turbo"* ]]
}

@test "an unknown login verb is rejected" {
  p="$(mkproj)"
  run _launch "$p" login bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage: airlock login"* ]]
}

# Without the flag, a host with no token must still fail loudly rather than silently
# dropping into an interactive login — that would turn a misconfigured host into a
# surprise credential prompt on an ephemeral box.
@test "no token and no persist-login is still a hard error" {
  p="$(mkproj)"; cd "$p"
  run env -i PATH="$STUBBIN:/usr/bin:/usr/sbin:/bin" HOME="$AIRLOCK_HOME" TERM=xterm \
    AIRLOCK_ENGINE="$ENGINE" AIRLOCK_IMAGE="claude-airlock:dev" \
    AIRLOCK_SHARE_BASE="$SHARE_BASE" AIRLOCK_ROOTS="" \
    ENGINE_ARGS_FILE="$ENGINE_ARGS_FILE" \
    bash "$AIRLOCK" </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"no auth token found"* ]]
}

@test "the engine env-file is created mode 0600 and carries the token" {
  cat > "$STUBBIN/$ENGINE" <<'EOF'
#!/usr/bin/env bash
a=("$@")
for ((i=0; i<${#a[@]}; i++)); do
  if [ "${a[$i]}" = "--env-file" ]; then
    f="${a[$((i+1))]}"
    stat -c '%a' "$f" > "$ENGINE_ARGS_FILE.mode"
    grep -qx 'CLAUDE_CODE_OAUTH_TOKEN=test-token' "$f" && echo yes > "$ENGINE_ARGS_FILE.hastoken"
  fi
done
EOF
  chmod +x "$STUBBIN/$ENGINE"
  _launch "$(mkproj)"
  [ "$(cat "$ENGINE_ARGS_FILE.mode")" = "600" ]
  [ "$(cat "$ENGINE_ARGS_FILE.hastoken" 2>/dev/null)" = "yes" ]
}

# A fork-bomb guard: an explicit pids-limit is passed so a runaway box can't exhaust host
# PIDs (Docker's default is unlimited). Overridable, and 0/unset falls back to the engine.
@test "a default --pids-limit is passed" {
  _launch "$(mkproj)"
  [[ "$(engine_args)" == *"--pids-limit"* ]]
}

@test "AIRLOCK_PIDS_LIMIT=0 disables the explicit pids-limit (engine default)" {
  mkdir -p "$AIRLOCK_HOME/.config/claude-airlock"
  echo 'AIRLOCK_PIDS_LIMIT=0' > "$AIRLOCK_HOME/.config/claude-airlock/config"
  _launch "$(mkproj)"
  [[ "$(engine_args)" != *"--pids-limit"* ]]
}

@test "AIRLOCK_MEMORY is opt-in: absent by default, passed when set" {
  _launch "$(mkproj)"
  [[ "$(engine_args)" != *"--memory"* ]]
  : > "$ENGINE_ARGS_FILE"
  mkdir -p "$AIRLOCK_HOME/.config/claude-airlock"
  echo 'AIRLOCK_MEMORY=6g' > "$AIRLOCK_HOME/.config/claude-airlock/config"
  _launch "$(mkproj)"
  args="$(engine_args)"
  [[ "$args" == *"--memory"* ]]
  [[ "$args" == *"6g"* ]]
}

# If a settings filter fails, the box starts from the airlock baseline, never from its own
# unfiltered file: a jq that fails only the call listing the command keys stands in for any.
@test "a failing settings filter places the baseline, not the box's file" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  printf '%s\n' '{"apiKeyHelper":"/x","env":{"LD_PRELOAD":"/x.so"},"model":"box"}' > "$sd/dot-claude/settings.json"
  real="$(command -v jq)"
  cat > "$STUBBIN/jq" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in *'index(\$x))] | join'*) exit 5 ;; esac; done
exec "$real" "\$@"
STUB
  chmod +x "$STUBBIN/jq"
  run _launch "$p"
  rm -f "$STUBBIN/jq"
  [[ "$output" == *"could not list the command settings"*"start from the airlock baseline"* ]] || { echo "$output"; false; }
  out="$(_box_settings "$p")"
  jq -e 'has("apiKeyHelper") or has("model") or (.env | has("LD_PRELOAD")) | not' <<<"$out" >/dev/null || { echo "$out"; false; }
  [ "$(jq -r .env.DISABLE_TELEMETRY <<<"$out")" = 1 ]
}

# A plugin the box wrote into its ~/.claude and enabled brings its monitors, LSP servers and
# binaries into later sessions; the sandbox's command fields name programs to run.
@test "plugin keys and the sandbox's command fields are removed at launch; the rest of sandbox stays" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  printf '%s\n' '{"enabledPlugins":{"x@m":true},"extraKnownMarketplaces":{"m":{"source":{"source":"directory","path":"/home/dev/.claude/m"}}},"sandbox":{"enabled":true,"ripgrep":{"command":"/home/dev/.claude/x"},"bwrapPath":"/x","socatPath":"/y"},"theme":"dark"}' > "$sd/dot-claude/settings.json"
  run _launch "$p"
  [[ "$output" == *"removed enabledPlugins extraKnownMarketplaces from the box's settings.json"* ]] || { echo "$output"; false; }
  [[ "$output" == *"removed the sandbox's command settings"* ]] || { echo "$output"; false; }
  out="$(_box_settings "$p")"
  jq -e '(has("enabledPlugins") or has("extraKnownMarketplaces") | not) and .sandbox == {enabled: true} and .theme == "dark"' <<<"$out" >/dev/null || { echo "$out"; false; }
}

# A box file the baseline can't merge into (permissions not an object) starts from the baseline.
@test "a box settings.json the baseline can't merge into is replaced by the baseline" {
  p="$(mkproj)"; sd="$(state_dir "$p")"; mkdir -p "$sd/dot-claude"
  printf '%s\n' '{"permissions":"x","env":{"CLAUDE_CODE_SCROLL_SPEED":"99"},"theme":"dark"}' > "$sd/dot-claude/settings.json"
  run _launch "$p"
  [[ "$output" == *"could not merge the baseline"*"start from the airlock baseline"* ]] || { echo "$output"; false; }
  out="$(_box_settings "$p")"
  [ "$(jq -r .env.CLAUDE_CODE_SCROLL_SPEED <<<"$out")" = "$(jq -r .env.CLAUDE_CODE_SCROLL_SPEED "$BATS_TEST_DIRNAME/../config/box-settings.json")" ]
  [ "$(jq -r .env.DISABLE_TELEMETRY <<<"$out")" = 1 ]
}

@test "a second launch leaves a running box's managed drop-ins alone (each session has its own directory)" {
  p="$(mkproj two)"
  _launch "$p"; a="$(engine_args | grep -- ':/etc/claude-code/managed-settings.d:ro$')"
  : > "$ENGINE_ARGS_FILE"
  _launch "$p"; b="$(engine_args | grep -- ':/etc/claude-code/managed-settings.d:ro$')"
  [ -n "$a" ] && [ "$a" != "$b" ]
}

@test "podman does not copy the host's proxy variables into the box" {
  [ "$ENGINE" = podman ] || skip "podman only"
  p="$(mkproj)"; _launch "$p"
  engine_args | grep -qx -- --http-proxy=false
}
