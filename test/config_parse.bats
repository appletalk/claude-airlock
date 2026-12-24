#!/usr/bin/env bats
# Safe-parse of the BOX-WRITABLE .airlock/config. These are the security-critical
# rejections: a compromised session must not be able to escape the share base,
# shadow-mount host paths, or point the sandbox at an arbitrary image. Each test
# does a full (stubbed) launch and asserts on the assembled `docker run` argv.

load helper
setup() { setup_airlock_env; }

@test "share with .. is rejected (never mounted)" {
  p="$(mkproj)"; write_config "$p" "share = ../escape"
  run _launch "$p"
  [ "$status" -eq 0 ]
  [[ "$(engine_args)" != *"escape"* ]]
}

@test "absolute share path is rejected" {
  p="$(mkproj)"; write_config "$p" "share = /etc"
  _launch "$p"
  [[ "$(engine_args)" != *":/etc:ro"* ]]
}

@test "approved relative share mounts read-only at its real path" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/sib"
  write_config "$p" "share = sib"
  sd="$(state_dir "$p")"; mkdir -p "$sd"; printf 'sib\n' > "$sd/approved-shares"
  _launch "$p"
  [[ "$(engine_args)" == *"$SHARE_BASE/sib:$SHARE_BASE/sib:ro"* ]]
}

@test "artifact_dirs rejects absolute and .. entries, keeps the safe one" {
  p="$(mkproj)"; write_config "$p" "artifact_dirs = /abs ../up safe"
  _launch "$p"
  args="$(engine_args)"
  [[ "$args" == *"/safe:rw"* ]]     # safe relative dir shadow-mounted
  [[ "$args" != *"/abs:"* ]]        # absolute rejected
  [[ "$args" != *"up:rw"* ]]        # parent-escape rejected
}

@test "image must be a claude-airlock:* tag (arbitrary image rejected)" {
  p="$(mkproj)"; write_config "$p" "image = evil/backdoor:latest"
  _launch "$p"
  args="$(engine_args)"
  [[ "$args" != *"evil/backdoor"* ]]
  [[ "$args" == *"claude-airlock:"* ]]   # fell back to the default tag
}

@test "an image override is used only once the operator approved it" {
  p="$(mkproj)"; write_config "$p" "image = claude-airlock:playwright"
  run _launch "$p"                                 # no terminal: nobody approves
  [ "$status" -eq 0 ]
  [[ "$output" == *"not yet approved"* ]]
  [[ "$(engine_args)" != *"claude-airlock:playwright"* ]]
  mkdir -p "$(state_dir "$p")"; echo claude-airlock:playwright > "$(state_dir "$p")/approved-images"
  run _launch "$p"
  [[ "$output" != *"not yet approved"* ]]
  [[ "$(engine_args)" == *"claude-airlock:playwright"* ]]
}

@test "approving one image approves no other" {
  p="$(mkproj)"; write_config "$p" "image = claude-airlock:old"
  mkdir -p "$(state_dir "$p")"; echo claude-airlock:older > "$(state_dir "$p")/approved-images"
  run _launch "$p"
  [[ "$(engine_args)" != *"claude-airlock:old"* ]]
}

@test "a config that is a symlink, or in a symlinked .airlock, refuses the launch" {
  p="$(mkproj)"; printf 'artifact_dirs = elsewhere\n' > "$AIRLOCK_HOME/hostfile"
  ln -s "$AIRLOCK_HOME/hostfile" "$p/.airlock/config"
  run _launch "$p"; [ "$status" -eq 1 ]; [[ "$output" == *"symlink"* ]]
  [ -z "$(invoked_engine)" ]
  rm "$p/.airlock/config"; rmdir "$p/.airlock"
  mkdir "$AIRLOCK_HOME/d"; mv "$AIRLOCK_HOME/hostfile" "$AIRLOCK_HOME/d/config"; ln -s "$AIRLOCK_HOME/d" "$p/.airlock"
  run _launch "$p"; [ "$status" -eq 1 ]; [ -z "$(invoked_engine)" ]
}

# Auth mode is HOST-gated. A box that could set persist_login in its own (box-writable)
# config could suppress the injected token and stand up an interactive login prompt of
# its own — phishing the operator for an account credential from inside the sandbox.
# The parser ignores unknown keys, so this is really a regression guard: it fails the day
# someone adds persist_login to the key switch without thinking about who writes the file.
@test "persist_login cannot be enabled from the box-writable .airlock/config" {
  p="$(mkproj)"; write_config "$p" "persist_login = 1"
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
  _launch "$p"
  [ "$(cat "$ENGINE_ARGS_FILE.hasvar" 2>/dev/null)" = "yes" ]   # token still injected
}

@test "share_rw with .. is rejected" {
  p="$(mkproj)"; write_config "$p" "share_rw = ../escape"
  run _launch "$p"
  [ "$status" -eq 0 ]
  [[ "$(engine_args)" != *"escape"* ]]
}

@test "approved share_rw mounts read-write at its real path" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/wsib"
  write_config "$p" "share_rw = wsib"
  sd="$(state_dir "$p")"; mkdir -p "$sd"; printf 'wsib\n' > "$sd/approved-shares-rw"
  _launch "$p"
  [[ "$(engine_args)" == *"$SHARE_BASE/wsib:$SHARE_BASE/wsib:rw"* ]]
}

@test "a read approval does NOT grant write (share_rw needs its own store)" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/wsib2"
  write_config "$p" "share_rw = wsib2"
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'wsib2\n' > "$sd/approved-shares"          # approved read-only only
  _launch "$p"                                       # rw unapproved; stdin=/dev/null -> prompt EOF -> skipped
  [[ "$(engine_args)" != *"wsib2:$SHARE_BASE/wsib2:rw"* ]]
  [[ "$(engine_args)" != *"/wsib2:ro"* ]]            # and not silently mounted ro either
}

@test "launch heals a path stuck in both ro and rw stores (rw config wins)" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/dup"
  write_config "$p" "share_rw = dup"
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'dup\n' > "$sd/approved-shares"             # stale ro entry
  printf 'dup\n' > "$sd/approved-shares-rw"          # already approved rw
  _launch "$p"
  run cat "$sd/approved-shares"
  [[ "$output" != *"dup"* ]]                          # ro copy dropped
  [[ "$(engine_args)" == *"$SHARE_BASE/dup:$SHARE_BASE/dup:rw"* ]]   # mounted rw
  [[ "$(engine_args)" != *"$SHARE_BASE/dup:$SHARE_BASE/dup:ro"* ]]   # not also ro
}

@test "rw->ro downgrade is silent (privilege reduction) and migrates the store" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/dg"
  write_config "$p" "share = dg"                     # config now asks for read-only
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'dg\n' > "$sd/approved-shares-rw"           # was approved read-write
  run _launch "$p"                                    # stdin=/dev/null: must NOT need a prompt
  [ "$status" -eq 0 ]
  [[ "$output" == *"downgraded to read-only"* ]]
  [[ "$(engine_args)" == *"$SHARE_BASE/dg:$SHARE_BASE/dg:ro"* ]]     # mounted ro
  [[ "$(engine_args)" != *"$SHARE_BASE/dg:$SHARE_BASE/dg:rw"* ]]
  grep -qxF dg "$sd/approved-shares"                 # migrated into ro store
  [ ! -s "$sd/approved-shares-rw" ] || ! grep -qxF dg "$sd/approved-shares-rw"  # cleared from rw
}

@test "ro->rw upgrade still needs approval (more access)" {
  p="$(mkproj)"; mkdir -p "$SHARE_BASE/ug"
  write_config "$p" "share_rw = ug"                  # config now asks for read-write
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'ug\n' > "$sd/approved-shares"              # only approved read-only
  _launch "$p"                                        # stdin=/dev/null: write prompt gets EOF -> skipped
  [[ "$(engine_args)" != *"$SHARE_BASE/ug:$SHARE_BASE/ug:rw"* ]]     # not silently upgraded
}

# --- egress entry parsing -----------------------------------------------------
# A grant that is silently dropped is the worst outcome here: the box comes up
# looking configured while having no access to the endpoint. Each of these was a
# real bug -- the comma list, the IP:port shape, and the silent skip.

@test "egress accepts a comma-separated list (both entries reach the box)" {
  p="$(mkproj)"; write_config "$p" "egress = a.example.com, b.example.com"
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf 'a.example.com\nb.example.com\n' > "$sd/approved-egress"
  _launch "$p"
  args="$(engine_args)"
  [[ "$args" == *"a.example.com"* ]]
  [[ "$args" == *"b.example.com"* ]]
}

@test "egress accepts an IP:port datasource grant" {
  p="$(mkproj)"; write_config "$p" "egress = 192.0.2.115:8428"
  sd="$(state_dir "$p")"; mkdir -p "$sd"
  printf '192.0.2.115:8428\n' > "$sd/approved-egress"
  _launch "$p"
  [[ "$(engine_args)" == *"192.0.2.115:8428"* ]]
}

@test "a malformed egress entry aborts the launch rather than being skipped" {
  p="$(mkproj)"; write_config "$p" "egress = 192.0.2.115::8428"
  run _launch "$p"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a valid"* ]]
}

# --- host-address grants (review F7) -------------------------------------------------
# The box-writable config used to be able to ask for the HOST: `egress = 169.254.1.2:22`
# reached the approval prompt as a bare IP, and a reflexive "y" opened host sshd to the
# box. Loopback, pasta's 169.254.0.0/16, slirp4netns' 10.0.2.0/24 and any address on a
# host interface are refused outright - before the approval lookup, so an earlier
# approval does not survive either, and never prompted.

@test "an egress entry for the host or the engine's host mapping aborts, unprompted" {
  for e in 169.254.1.2:22 169.254.1.2 127.0.0.1:8080 10.0.2.2:80 ::1 0:0:0:0:0:0:0:1 0::0:1 localhost a.localhost ::ffff:0:7f00:1 ::ffff:7f00:1 ::ffff:a00:202 ::7f00:1; do
    p="$(mkproj "host-$RANDOM")"; write_config "$p" "egress = $e"
    : > "$ENGINE_ARGS_FILE"
    run _launch "$p"
    [ "$status" -ne 0 ] || { echo "accepted $e"; false; }
    [[ "$output" == *"THIS HOST"* ]] || { echo "no host message for $e: $output"; false; }
    [[ "$output" != *"Allow the sandbox"* ]]            # never reaches the prompt
    [ -z "$(invoked_engine)" ]
  done
}

@test "an address on a host interface is refused even if it was approved earlier" {
  own="$(ip -o -4 addr show 2>/dev/null | awk '!/ lo /{print $4}' | cut -d/ -f1 | head -1)"
  [ -n "$own" ] || skip "no non-loopback IPv4 address on this host"
  p="$(mkproj hostif)"; write_config "$p" "egress = $own:22"
  sd="$(state_dir "$p")"; mkdir -p "$sd"; printf '%s:22\n' "$own" > "$sd/approved-egress"
  run _launch "$p"
  [ "$status" -ne 0 ]
  [[ "$output" == *"THIS HOST"* ]]
  [ -z "$(invoked_engine)" ]
}

@test "numbers some tools read as another address are no address" {
  for e in 010.0.2.2 10.0.02.2:80 192.0.2.010 127.1 2130706433 0x7f.0.0.1 0x7f000001 example.0x1 1::2::3 1:2; do
    p="$(mkproj "oct-$RANDOM")"; write_config "$p" "egress = $e"
    run _launch "$p"
    [ "$status" -ne 0 ] || { echo "accepted $e"; false; }
    [[ "$output" == *"is not a valid"* ]]
  done
  p="$(mkproj zero)"; write_config "$p" "egress = 192.0.2.0"
  run _launch "$p"; [[ "$output" == *"Allow the sandbox to reach 192.0.2.0"* ]]
}

@test "a non-host IP:port grant still prompts as before" {
  p="$(mkproj notost)"; write_config "$p" "egress = 192.0.2.10:8428"
  run _launch "$p"
  [[ "$output" == *"Allow the sandbox to reach 192.0.2.10:8428"* ]]
}

# --- no globbing of config values (review F11) ---------------------------------------
# The lists are split unquoted, and an unquoted expansion also globs against the cwd,
# which is the workspace. `artifact_dirs = *` used to shadow every top-level entry of the
# project with an empty store, and `share = *` produced one approval prompt per name that
# also existed under the share base - a box picking, from a file it can write, what the
# next launch mounts and what the operator is asked.

@test "artifact_dirs = * is not glob-expanded and never becomes a directory" {
  p="$(mkproj glob)"; mkdir -p "$p/zzz-dir" "$p/aaa"
  write_config "$p" "artifact_dirs = * ok-dir"
  run _launch "$p"
  [[ "$output" == *"ignoring artifact_dirs entry '*'"* ]]
  ! engine_args | grep -q -- "zzz-dir:rw" || false
  ! engine_args | grep -q -- "/aaa:rw" || false
  [ ! -e "$p/*" ]                                        # no literal '*' directory either
  engine_args | grep -q -- "/ok-dir:rw"                  # the sane entry still works
}

@test "share = * is not glob-expanded: no prompt per matching name" {
  p="$(mkproj shglob)"; mkdir -p "$SHARE_BASE/repo-a" "$SHARE_BASE/repo-b" "$p/repo-a" "$p/repo-b"
  write_config "$p" "share = *"
  run _launch "$p"
  [[ "$output" != *"Share "* ]]
  [[ "$output" == *"ignoring share entry '*'"* ]]
}

@test "config entries with shell characters are ignored, plain nested paths still work" {
  p="$(mkproj chars)"
  write_config "$p" 'artifact_dirs = frontend/node_modules $(touch pwned) a;b'
  run _launch "$p"
  [ ! -e "$p/pwned" ]
  engine_args | grep -q -- "/frontend/node_modules:rw"
  ! engine_args | grep -q -- "a;b" || false
}

@test "escape sequences in the config never reach the terminal" {
  esc=$'\e[2J\e[8m'
  for l in "artifact_dirs = a${esc}b" "share = a${esc}b" "share_rw = a${esc}b" "egress = a${esc}b"; do
    p="$(mkproj)"; write_config "$p" "$l"
    run _launch "$p"
    [[ "$output" == *"config"* ]] || { echo "no message for: $l" | cat -v; return 1; }
    [[ "$output" != *$'\e'* ]] || { echo "raw escape from: $l" | cat -v; return 1; }
  done
}

@test "a config that is there but can't be read refuses the launch, with a reason" {
  p="$(mkproj)"; write_config "$p" "egress = example.com"
  chmod 000 "$p/.airlock"; run _launch "$p"; chmod 755 "$p/.airlock"
  [ "$status" -eq 1 ]; [[ "$output" == *"can't read"* ]]; [ -z "$(invoked_engine)" ]
  chmod 000 "$p/.airlock/config"; run _launch "$p"; chmod 644 "$p/.airlock/config"
  [ "$status" -eq 1 ]; [[ "$output" == *"can't read"* ]]; [ -z "$(invoked_engine)" ]
}
