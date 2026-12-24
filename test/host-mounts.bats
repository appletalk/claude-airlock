#!/usr/bin/env bats
# Host-configured extra mounts (AIRLOCK_EXTRA_MOUNTS) and a host managed-settings drop-in
# (AIRLOCK_MANAGED_SETTINGS): set by the operator's config or the launching process, never by
# the box-writable .airlock/config.

load helper

setup() {
  setup_airlock_env
  HB=",nosuid,nodev"; [ "$ENGINE" != docker ] || HB=""   # podman adds them to host binds; docker -v takes neither
  T="$(readlink -f "$BATS_TEST_TMPDIR")"
  # stat stub: owners and modes from files ("value path" lines), the real stat otherwise; every
  # directory above the tmpdir is reported root's and closed, as /srv would be.
  FO="$T/owners" FM="$T/modes" FG="$T/groups"; : > "$FO"; : > "$FM"; : > "$FG"
  cat > "$STUBBIN/stat" <<STUB
#!/usr/bin/env bash
look() { awk -v p="\$2" '{ q = \$0; sub(/^[^ ]+ /, "", q) } q == p { v = \$1 } END { print v }' "\$1"; }
if [ "\$1" = -c ] && [ "\$2" = %u ]; then v="\$(look "$FO" "\$3")"; [ -n "\$v" ] && { echo "\$v"; exit 0; }; fi
if [ "\$1" = -c ] && [ "\$2" = %a ]; then v="\$(look "$FM" "\$3")"; [ -n "\$v" ] && { echo "\$v"; exit 0; }; fi
# %u:%g: a faked owner with its own group, or with the group named in $FG; ours otherwise
if [ "\$1" = -c ] && [ "\$2" = %u:%g ]; then
    v="\$(look "$FO" "\$3")" g="\$(look "$FG" "\$3")"
    if [ -n "\$v\$g" ]; then
        [ "\${v:-\$(id -u)}" = "\$(id -u)" ] && [ -z "\$g" ] && g="\$(id -g)"
        echo "\${v:-\$(id -u)}:\${g:-\$v}"; exit 0
    fi
fi
exec /usr/bin/stat "\$@"
STUB
  chmod +x "$STUBBIN/stat"
  local d; d="$(dirname "$T")"
  while :; do printf '0 %s\n' "$d" >> "$FO"; printf '755 %s\n' "$d" >> "$FM"; [ "$d" = / ] && break; d="$(dirname "$d")"; done
  # a queue: <tmp>/srv/q root's 0755; requests/ root's, group-writable and sticky (3770);
  # answers/ root's 2750
  Q="$T/srv/q"; mkdir -p "$Q/requests" "$Q/answers"; chmod 755 "$T" "$T/srv" "$Q"
  printf '0 %s\n' "$T" "$T/srv" "$Q" "$Q/requests" "$Q/answers" >> "$FO"
  printf '3770 %s\n' "$Q/requests" >> "$FM"; printf '2750 %s\n' "$Q/answers" >> "$FM"
  mkdir -p "$AIRLOCK_HOME/.config/claude-airlock"; CFG="$AIRLOCK_HOME/.config/claude-airlock/config"
}

@test "extra mounts from the config: each at its own path, ro or rw as named; a group-writable dir is fine" {
  p="$(mkproj em)"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro"\n' "$Q/requests" "$Q/answers" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/requests:$Q/requests:rw$HB"
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro$HB"
}

@test "extra mounts from the launching process add to the config's" {
  p="$(mkproj emenv)"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro"\n' "$Q/answers" > "$CFG"
  AIRLOCK_EXTRA_MOUNTS="$Q/requests:rw" _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/requests:$Q/requests:rw$HB"
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro$HB"
}

@test "the box-writable .airlock/config can't add an extra mount or managed settings" {
  p="$(mkproj emproj)"
  mkdir -p "$p/.airlock"
  printf 'AIRLOCK_EXTRA_MOUNTS=%s:rw\nextra_mounts = %s:rw\nAIRLOCK_MANAGED_SETTINGS=/x\nAIRLOCK_AUTO_MODE_ENVIRONMENT=/y\n' "$Q/requests" "$Q/requests" > "$p/.airlock/config"
  run _launch "$p"
  if engine_args | grep -q -- "$Q/requests:"; then echo "mounted from .airlock/config"; return 1; fi
  [[ "$output" != *"AIRLOCK_MANAGED_SETTINGS '/x'"* ]]
  [[ "$output" != *"AIRLOCK_AUTO_MODE_ENVIRONMENT '/y'"* ]]
}

@test "extra mounts refused: no mode, world-writable, not root's or ours, a parent not root's, a system dir, a symlink, the workspace" {
  p="$(mkproj emref)"
  refused() {  # refused <entry> <message part>
    printf 'AIRLOCK_EXTRA_MOUNTS="%s"\n' "$1" > "$CFG"
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [[ "$output" == *"$2"* ]] || { echo "no '$2' for $1: $output"; return 1; }
    if engine_args | grep -q -- "^${1%:*}:"; then echo "mounted anyway: $1"; return 1; fi
  }
  refused "$Q/requests" "needs :ro or :rw"
  refused "$Q/requests:rx" "needs :ro or :rw"
  printf '3777 %s\n' "$Q/requests" >> "$FM"; refused "$Q/requests:rw" "world-writable"; sed -i '$d' "$FM"
  printf '4242 %s\n' "$Q/answers" >> "$FO"; refused "$Q/answers:ro" "must be root's or yours"; sed -i '$d' "$FO"
  printf '4242 %s\n' "$Q" >> "$FO"; refused "$Q/answers:ro" "must be root's, or, right above it and outside your home, yours and closed to everyone else (0700), so the directory's owner cannot swap it"; sed -i '$d' "$FO"
  printf '775 %s\n' "$Q" >> "$FM"; refused "$Q/answers:ro" "group/world-writable"; sed -i '$d' "$FM"
  refused "/etc:ro" "system directory"
  ln -s "$Q/answers" "$T/link"; refused "$T/link:ro" "is not its real path"
  mkdir -p "$p/sub"; refused "$p/sub:rw" "inside the workspace"
  refused "$T/nope:ro" "does not exist"
}

@test "an extra mount swapped for a link while a secret prompt waited: the launch stops" {
  p="$(mkproj emswap)"
  mkdir -p "$AIRLOCK_HOME/.ssh"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro"\n' "$Q/answers" > "$CFG"
  _launch "$p" secret set TOKEN pass:x/y >/dev/null
  printf '#!/usr/bin/env bash\nmv "%s" "%s.away" && ln -s "%s" "%s"\necho secret\n' "$Q/answers" "$Q/answers" "$AIRLOCK_HOME/.ssh" "$Q/answers" > "$STUBBIN/pass"
  chmod +x "$STUBBIN/pass"
  run _launch "$p"
  [ "$status" -ne 0 ]
  [[ "$output" == *"extra mount $Q/answers changed after it was checked"* ]] || { echo "$output"; return 1; }
  ! engine_args | grep -q '^ENGINE_INVOKED=' || false
}

# The drop-in lives in the session's own directory, gone when the launcher exits: the stub
# engine keeps a copy of what it was given.
keep_dropin() {
  KEEP="$T/kept"
  mv "$STUBBIN/$ENGINE" "$STUBBIN/$ENGINE.real"
  cat > "$STUBBIN/$ENGINE" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *:/etc/claude-code/managed-settings.d:ro) rm -rf "$KEEP"; cp -r "\${a%%:*}" "$KEEP" ;; esac; done
exec "$STUBBIN/$ENGINE.real" "\$@"
STUB
  chmod +x "$STUBBIN/$ENGINE"
}
dropin() { engine_args | sed -n 's#^\(.*\):/etc/claude-code/managed-settings.d:ro$#\1#p' | tail -1; }

@test "managed settings: a root-owned JSON object is copied in as the box's managed-settings drop-in" {
  keep_dropin
  p="$(mkproj ms)"
  f="$T/ms.json"; printf '{"permissions":{"deny":["SendMessage","ListAgents"]}}\n' > "$f"
  printf '0 %s\n' "$f" >> "$FO"; printf '644 %s\n' "$f" >> "$FM"
  printf 'AIRLOCK_MANAGED_SETTINGS=%s\n' "$f" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  sd="$(dropin)"
  case "$sd" in "$(state_dir "$p")"/box-config.*/managed-settings.d) ;; *) echo "not host-only: $sd"; return 1 ;; esac
  cmp -s "$f" "$KEEP/50-host.json"
}

@test "managed settings refused (the launch stops): missing, not root's, writable by others, not a JSON object" {
  p="$(mkproj msref)"
  f="$T/ms.json"; printf '{"a":1}\n' > "$f"
  stops() {  # stops <message part>
    printf 'AIRLOCK_MANAGED_SETTINGS=%s\n' "${MS:-$f}" > "$CFG"
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [[ "$output" == *"$1"* ]] || { echo "no '$1': $output"; return 1; }
    if engine_args | grep -q '^ENGINE_INVOKED='; then echo "launched anyway"; return 1; fi
  }
  MS="$T/none.json" stops "does not exist"
  printf '644 %s\n' "$f" >> "$FM"; stops "must be a file root owns"                  # ours, not root's
  printf '0 %s\n' "$f" >> "$FO"; printf '664 %s\n' "$f" >> "$FM"; stops "must be a file root owns"
  printf '644 %s\n' "$f" >> "$FM"; printf '[1,2]\n' > "$f"; stops "not a JSON object"
  printf 'not json\n' > "$f"; stops "not a JSON object"
  printf '{"a":1} {}\n' > "$f"; stops "not a JSON object"                            # two documents
  printf '{"a":1}\n' > "$f"; mkdir "$T/open"; cp "$f" "$T/open/ms.json"
  printf '0 %s\n' "$T/open" "$T/open/ms.json" >> "$FO"; printf '777 %s\n' "$T/open" >> "$FM"; printf '644 %s\n' "$T/open/ms.json" >> "$FM"
  MS="$T/open/ms.json" stops "in a tree of such directories"                         # a parent others can write
}

# The agents' own drop-in and a site's facts for auto mode: one file, nothing of either lost.
@test "auto mode environment: the site's list is added to the drop-in, or makes one; relaunching doesn't repeat it" {
  keep_dropin
  p="$(mkproj ame)"; sd="$T/kept"
  f="$T/ms.json"; cp "$BATS_TEST_DIRNAME/../agents/share/managed-settings-agent.json" "$f"
  e="$T/env.json"; printf '["$defaults","**Site**: it'"'"'s \\"here\\" $(id)"]\n' > "$e"
  printf '0 %s\n' "$f" "$e" >> "$FO"; printf '644 %s\n' "$f" "$e" >> "$FM"
  printf 'AIRLOCK_MANAGED_SETTINGS=%s\nAIRLOCK_AUTO_MODE_ENVIRONMENT=%s\n' "$f" "$e" > "$CFG"
  for _ in 1 2; do
    : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
    engine_args | grep -q '^ENGINE_INVOKED='
    jq -e --slurpfile a "$f" '. == ($a[0] | .autoMode.environment += ["**Site**: it'"'"'s \"here\" $(id)"])' "$sd/50-host.json"
  done
  [ "$(jq -r '[.autoMode.environment[] | select(. == "$defaults")] | length' "$sd/50-host.json")" = 1 ]
  printf 'AIRLOCK_AUTO_MODE_ENVIRONMENT=%s\n' "$e" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  jq -e 'keys == ["autoMode"] and (.autoMode.environment | length == 2 and .[0] == "$defaults")' "$sd/50-host.json"
}

@test "auto mode environment refused (the launch stops): missing, not root's, writable by others, not a list of one-line strings" {
  p="$(mkproj ameref)"
  e="$T/env.json"; printf '["a"]\n' > "$e"
  stops() {  # stops <message part>
    printf 'AIRLOCK_AUTO_MODE_ENVIRONMENT=%s\n%s\n' "${AE:-$e}" "${MORE:-}" > "$CFG"
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [ "$status" -ne 0 ]
    [[ "$output" == *"AIRLOCK_AUTO_MODE_ENVIRONMENT"*"$1"* ]] || { echo "no '$1': $output"; return 1; }
    if engine_args | grep -q '^ENGINE_INVOKED='; then echo "launched anyway"; return 1; fi
  }
  AE="$T/none.json" stops "does not exist"
  printf '644 %s\n' "$e" >> "$FM"; stops "must be a file root owns"
  ln -sf "$e" "$T/env-link.json"; AE="$T/env-link.json" stops "must be a file root owns"   # the target's owner counts
  printf '0 %s\n' "$e" >> "$FO"; printf '664 %s\n' "$e" >> "$FM"; stops "must be a file root owns"
  printf '644 %s\n' "$e" >> "$FM"
  for bad in '{"a":1}' '"a"' '[]' '[1]' '["a",null]' '["  "]' '["a\nb"]' '["a"] ["b"]' 'not json' ''; do
    printf '%s\n' "$bad" > "$e"; stops "not a JSON list" || { echo "with: $bad"; return 1; }
  done
  # managed settings whose own autoMode.environment is no list: stopped, not launched without it
  printf '["a"]\n' > "$e"; f="$T/ms.json"; printf '{"autoMode":{"environment":false}}\n' > "$f"
  printf '0 %s\n' "$f" >> "$FO"; printf '644 %s\n' "$f" >> "$FM"
  MORE="AIRLOCK_MANAGED_SETTINGS=$f" stops "could not be added"
}

@test "AIRLOCK_SETTINGS: a root-owned JSON object reaches the session through --settings, instead of the account's own file" {
  p="$(mkproj hs)"
  # the per-session copy lives only while the box runs: the stub engine snapshots it
  SNAP="$T/snap"
  for e in podman docker; do
    mv "$STUBBIN/$e" "$STUBBIN/$e.orig"
    printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *:/etc/airlock-box/settings.json:ro) cp "${a%%%%:*}" %q ;; esac; done\nexec %q "$@"\n' \
      "$SNAP" "$STUBBIN/$e.orig" > "$STUBBIN/$e"
    chmod +x "$STUBBIN/$e"
  done
  claude_argv() { engine_args | sed -n '/^claude$/,$p' | sed '1d'; }
  echo '{"theme":"light"}' > "$AIRLOCK_HOME/.config/claude-airlock/settings.json"
  f="$T/settings.json"; printf '{"autoCompactWindow":1000000}\n' > "$f"
  printf '0 %s\n' "$f" >> "$FO"; printf '644 %s\n' "$f" >> "$FM"
  printf 'AIRLOCK_SETTINGS=%s\n' "$f" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(claude_argv | grep -A1 -x -- --settings | tail -1)" = /etc/airlock-box/settings.json ] || { engine_args; false; }
  [ "$(jq -c . "$SNAP")" = '{"autoCompactWindow":1000000}' ]
  # from the environment too (a host-side script), with the config silent
  : > "$CFG"; : > "$ENGINE_ARGS_FILE"; rm -f "$SNAP"
  AIRLOCK_SETTINGS="$f" _launch "$p" >/dev/null 2>&1 || true
  [ "$(jq -c . "$SNAP")" = '{"autoCompactWindow":1000000}' ]
  # both set: the config's value wins
  g="$T/other.json"; printf '{"theme":"dark"}\n' > "$g"; printf '0 %s\n' "$g" >> "$FO"; printf '644 %s\n' "$g" >> "$FM"
  printf 'AIRLOCK_SETTINGS=%s\n' "$g" > "$CFG"; : > "$ENGINE_ARGS_FILE"; rm -f "$SNAP"
  AIRLOCK_SETTINGS="$f" _launch "$p" >/dev/null 2>&1 || true
  [ "$(jq -c . "$SNAP")" = '{"theme":"dark"}' ]
  : > "$CFG"
  # unset: the account's own file, as before
  : > "$ENGINE_ARGS_FILE"; rm -f "$SNAP"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(jq -c . "$SNAP")" = '{"theme":"light"}' ]
}

@test "AIRLOCK_SETTINGS refused (the launch stops): missing, not root's, writable by others, too big, not a JSON object; never from .airlock/config" {
  p="$(mkproj hsref)"
  f="$T/hs.json"; printf '{"a":1}\n' > "$f"
  stops() {  # stops <message part>
    printf 'AIRLOCK_SETTINGS=%s\n' "${HS:-$f}" > "$CFG"
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [[ "$output" == *"$1"* ]] || { echo "no '$1': $output"; return 1; }
    if engine_args | grep -q '^ENGINE_INVOKED='; then echo "launched anyway"; return 1; fi
  }
  where="must be a file root owns, in a tree only root may write"
  HS="$T/none.json" stops "does not exist"
  printf '644 %s\n' "$f" >> "$FM"; stops "$where"                                            # ours
  printf '0 %s\n' "$f" >> "$FO"; printf '664 %s\n' "$f" >> "$FM"; stops "$where"            # group-writable
  printf '644 %s\n' "$f" >> "$FM"
  # root's file in a directory someone else may write, or someone else owns, or through a link
  mkdir -p "$T/open" "$T/theirs"; printf '{"a":1}\n' | tee "$T/open/s.json" > "$T/theirs/s.json"
  printf '0 %s\n' "$T/open" "$T/open/s.json" "$T/theirs/s.json" >> "$FO"; printf '4242 %s\n' "$T/theirs" >> "$FO"
  printf '777 %s\n' "$T/open" >> "$FM"; printf '644 %s\n' "$T/open/s.json" "$T/theirs/s.json" >> "$FM"; printf '755 %s\n' "$T/theirs" >> "$FM"
  HS="$T/open/s.json" stops "$where"
  HS="$T/theirs/s.json" stops "$where"
  ln -s "$f" "$T/link.json"; HS="$T/link.json" stops "$where"
  { printf '{"a":"'; head -c 1048576 /dev/zero | tr '\0' x; printf '"}\n'; } > "$f"; stops "over 1 MiB"
  printf '[1,2]\n' > "$f"; stops "not a JSON object"
  printf 'not json\n' > "$f"; stops "not a JSON object"
  printf '1 {}\n' > "$f"; stops "not a JSON object"
  printf '{} {}\n' > "$f"; stops "not a JSON object"
  # a directory, not a file (root's, closed)
  mkdir -p "$T/dir"; printf '0 %s\n' "$T/dir" >> "$FO"; HS="$T/dir" stops "$where"
  # / itself writable by others, or not root's
  printf '{"a":1}\n' > "$f"
  printf '777 /\n' >> "$FM"; stops "$where"
  printf '755 /\n' >> "$FM"; printf '4242 /\n' >> "$FO"; stops "$where"
  printf '0 /\n' >> "$FO"
  # the box-writable project config can't name one
  : > "$CFG"; mkdir -p "$p/.airlock"; printf 'AIRLOCK_SETTINGS=%s\n' "$T/none.json" > "$p/.airlock/config"
  run _launch "$p"
  [[ "$output" != *"AIRLOCK_SETTINGS"* ]] || { echo "$output"; false; }
}

@test "a workspace holding the account's airlock state (\$HOME or above) is refused: it would hand the box its managed settings" {
  f="$T/ms.json"; printf '{"a":1}\n' > "$f"; printf '0 %s\n' "$f" >> "$FO"; printf '644 %s\n' "$f" >> "$FM"
  printf 'AIRLOCK_MANAGED_SETTINGS=%s\n' "$f" > "$CFG"
  run _launch "$AIRLOCK_HOME"
  [ "$status" -ne 0 ]; [[ "$output" == *"this account's airlock state"* ]] || { echo "$output"; return 1; }
  if engine_args | grep -q '^ENGINE_INVOKED='; then echo "launched"; return 1; fi
}

@test "the state refusal holds through symlinks, from /, and from inside the state or install dirs" {
  refused() {  # refused <dir> [logical pwd]
    : > "$ENGINE_ARGS_FILE"; TEST_LOGICAL_PWD="${2:-}" run _launch "$1"
    [ "$status" -ne 0 ] && [[ "$output" == *"this account's airlock state"* ]] || { echo "$1: $output"; return 1; }
    if engine_args | grep -q '^ENGINE_INVOKED='; then echo "$1: launched"; return 1; fi
  }
  mkdir -p "$AIRLOCK_HOME/.config/claude-airlock/state" "$AIRLOCK_HOME/.local/share/claude-airlock/versions"
  ln -s "$AIRLOCK_HOME" "$T/homelink"
  refused "$T/homelink" "$T/homelink"                                   # a symlink to $HOME
  refused /
  refused "$AIRLOCK_HOME/.config/claude-airlock/state"
  refused "$AIRLOCK_HOME/.local/share/claude-airlock/versions"
  # the config dir symlinked out of $HOME: $HOME itself is still refused
  mv "$AIRLOCK_HOME/.config/claude-airlock" "$T/cfg-elsewhere"; ln -s "$T/cfg-elsewhere" "$AIRLOCK_HOME/.config/claude-airlock"
  refused "$AIRLOCK_HOME"
  refused "$T/cfg-elsewhere/state"
  refused / //                                                         # "//" resolves to /
  mkdir -p "$AIRLOCK_HOME/.local/bin"; refused "$AIRLOCK_HOME/.local/bin"
  # an installed launcher's own root (<root>/versions/<rev>), wherever the root is
  mkdir -p "$T/iroot/versions/r1" "$T/iroot/work"
  tar -C "$BATS_TEST_DIRNAME/.." --exclude=.git --exclude=.tooling -cf - . | tar -x -C "$T/iroot/versions/r1"
  ( AIRLOCK="$T/iroot/versions/r1/bin/claude-airlock"; refused "$T/iroot/work" )
  # an AIRLOCK_CONFIG the account owns: refused only when the workspace holds the file
  mkdir -p "$T/cfgs/proj"; printf '' > "$T/cfgs/airlock.conf"
  TEST_AIRLOCK_CONFIG="$T/cfgs/airlock.conf" refused "$T/cfgs"
  : > "$ENGINE_ARGS_FILE"; TEST_AIRLOCK_CONFIG="$T/cfgs/airlock.conf" _launch "$T/cfgs/proj" >/dev/null 2>&1 || true
  engine_args | grep -q '^ENGINE_INVOKED='
  # a project folder still launches
  p="$(mkproj fine)"; : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -q '^ENGINE_INVOKED='
}

@test "extra mounts: entries on later lines of a multi-line value are kept" {
  p="$(mkproj emlines)"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro\n%s:ro"\n' "$Q/requests" "$Q/answers" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/requests:$Q/requests:ro$HB"
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro$HB"
}

@test "extra mounts: read-write needs a root-owned dir (ours is read-only only); named twice, mounted once, ro wins; env-only mounted once; no globbing" {
  p="$(mkproj emmore)"
  mkdir -p "$Q/mine"; printf '%s %s\n' "$(id -u)" "$Q/mine" >> "$FO"; printf '755 %s\n' "$Q/mine" >> "$FM"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw"\n' "$Q/mine" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; run _launch "$p"
  [[ "$output" == *"read-write needs a directory root owns, or one of yours inside a directory of yours that is closed to everyone else"* ]]
  if engine_args | grep -q -- "^$Q/mine:"; then return 1; fi
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro"\n' "$Q/mine" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/mine:$Q/mine:ro$HB"
  # twice (config rw + env ro): one mount, read-only
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw"\n' "$Q/requests" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; AIRLOCK_EXTRA_MOUNTS="$Q/requests:ro" _launch "$p" >/dev/null 2>&1 || true
  [ "$(engine_args | grep -c -- "^$Q/requests:")" = 1 ]; engine_args | grep -qx -- "$Q/requests:$Q/requests:ro$HB"
  # environment only (nothing in the config): once
  : > "$CFG"; : > "$ENGINE_ARGS_FILE"; AIRLOCK_EXTRA_MOUNTS="$Q/answers:ro" _launch "$p" >/dev/null 2>&1 || true
  [ "$(engine_args | grep -c -- "^$Q/answers:")" = 1 ]
  # a glob is a literal path, never expanded into what's there
  mkdir -p "$Q/x"; printf '0 %s\n' "$Q/x" >> "$FO"; printf '755 %s\n' "$Q/x" >> "$FM"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s/*:ro"\n' "$Q" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
  if engine_args | grep -q -- "^$Q/x:"; then echo "glob expanded"; return 1; fi
}

@test "an extra mount swapped for another real directory (not a link) while a prompt waited: the inode pin stops the launch" {
  p="$(mkproj emswap2)"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro"\n' "$Q/answers" > "$CFG"
  _launch "$p" secret set TOKEN pass:x/y >/dev/null
  printf '#!/usr/bin/env bash\nmv "%s" "%s.away" && mkdir "%s"\necho secret\n' "$Q/answers" "$Q/answers" "$Q/answers" > "$STUBBIN/pass"
  chmod +x "$STUBBIN/pass"
  run _launch "$p"
  [ "$status" -ne 0 ]; [[ "$output" == *"extra mount $Q/answers changed after it was checked"* ]] || { echo "$output"; return 1; }
}

# Web research in the box CLAUDE.md: the queue's rule first, how to ask last, only with the queue
# mounted as the agents apply sets it up and both files root's.
webq() {  # a queue lib/ holding both rendered files, root's
  mkdir -p "$Q/lib"; printf '0 %s\n' "$Q/lib" >> "$FO"; printf '755 %s\n' "$Q/lib" >> "$FM"
  printf '# RULE-TOP\n' > "$Q/lib/web-research-rule.md"; printf '\n## HOW-TO-ASK\n' > "$Q/lib/web-research.md"
  printf '0 %s\n' "$Q/lib/web-research-rule.md" "$Q/lib/web-research.md" >> "$FO"
}
# and this account's own requests/ and answers/ in the queue's box/<account>, which is the
# account's too and closed to everyone else (0700), under root's box/
webbox() {
  B="$Q/box/$(id -un)"; mkdir -p "$B/requests" "$B/answers"
  printf '0 %s\n' "$Q/box" >> "$FO"; printf '755 %s\n' "$Q/box" >> "$FM"
  printf '%s %s\n' "$(id -u)" "$B" "$(id -u)" "$B/requests" "$(id -u)" "$B/answers" >> "$FO"
  printf '700 %s\n' "$B" "$B/requests" "$B/answers" >> "$FM"
}
webmounts() { webbox; printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:ro"\n' "$B/requests" "$B/answers" "$Q/lib" > "$CFG"; }
box_md() { cat "$(state_dir "$1")/dot-claude/CLAUDE.md"; }
seed_md() { cat "$BATS_TEST_DIRNAME/../config/box-CLAUDE.md"; }

@test "box CLAUDE.md with web research: the rule above the seeded conventions, how to ask after them" {
  p="$(mkproj webmd)"; webq; webmounts
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(printf '# RULE-TOP\n\n'; seed_md; printf '\n## HOW-TO-ASK')" ]
}

@test "box CLAUDE.md without the whole queue, or files not root's, missing, a link or too big: the seeded file" {
  p="$(mkproj webno)"; webq
  plain() {
    : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
    engine_args | grep -q '^ENGINE_INVOKED=' || { echo "no launch: $1"; return 1; }
    [ "$(box_md "$p")" = "$(seed_md)" ] || { echo "not plain: $1"; return 1; }
  }
  : > "$CFG"; plain "no mounts"
  webbox
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro %s:ro"\n' "$B/answers" "$Q/lib" > "$CFG"; plain "no requests"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro"\n' "$B/requests" "$Q/lib" > "$CFG"; plain "no answers"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro"\n' "$B/requests" "$B/answers" > "$CFG"; plain "no lib"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:rw"\n' "$B/requests" "$B/answers" "$Q/lib" > "$CFG"; plain "lib rw"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro %s:ro %s:ro"\n' "$B/requests" "$B/answers" "$Q/lib" > "$CFG"; plain "requests ro"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:rw %s:ro"\n' "$B/requests" "$B/answers" "$Q/lib" > "$CFG"; plain "answers rw"
  # the queue's own requests/ and answers/ (what a box mounted before), or another account's box dirs
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:ro"\n' "$Q/requests" "$Q/answers" "$Q/lib" > "$CFG"; plain "the queue itself"
  mkdir -p "$Q/box/other/requests" "$Q/box/other/answers"
  printf '0 %s\n' "$Q/box/other" "$Q/box/other/requests" "$Q/box/other/answers" >> "$FO"; printf '755 %s\n' "$Q/box/other" >> "$FM"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:ro"\n' "$Q/box/other/requests" "$Q/box/other/answers" "$Q/lib" > "$CFG"; plain "another account's"
  # ro wins: the config's rw requests, read-only from the launching process
  webmounts; AIRLOCK_EXTRA_MOUNTS="$B/requests:ro" _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(seed_md)" ] || { echo "not plain: requests ro from the environment"; return 1; }
  webmounts
  printf '%s %s\n' "$(id -u)" "$Q/lib/web-research.md" >> "$FO"; plain "how-to not root's"; sed -i '$d' "$FO"
  printf '%s %s\n' "$(id -u)" "$Q/lib/web-research-rule.md" >> "$FO"; plain "rule not root's"; sed -i '$d' "$FO"
  printf '664 %s\n' "$Q/lib/web-research-rule.md" >> "$FM"; plain "rule group-writable"; sed -i '$d' "$FM"
  printf '646 %s\n' "$Q/lib/web-research.md" >> "$FM"; plain "how-to world-writable"; sed -i '$d' "$FM"
  chmod 200 "$Q/lib/web-research.md"; plain "how-to unreadable"; chmod 644 "$Q/lib/web-research.md"
  mv "$Q/lib/web-research.md" "$Q/lib/w.away"; mkdir "$Q/lib/web-research.md"; printf '0 %s\n' "$Q/lib/web-research.md" >> "$FO"
  plain "how-to a directory"; rmdir "$Q/lib/web-research.md"; sed -i '$d' "$FO"; mv "$Q/lib/w.away" "$Q/lib/web-research.md"
  mv "$Q/lib/web-research.md" "$Q/lib/w.away"; plain "how-to missing"
  ln -s w.away "$Q/lib/web-research.md"; plain "how-to a link"; rm "$Q/lib/web-research.md"; mv "$Q/lib/w.away" "$Q/lib/web-research.md"
  head -c 16385 /dev/zero > "$Q/lib/web-research-rule.md"; plain "rule too big"
}

@test "box CLAUDE.md: web research one launch, not the next: the parts do not linger" {
  p="$(mkproj weblinger)"; webq; webmounts
  _launch "$p" >/dev/null 2>&1 || true
  grep -q 'RULE-TOP' <<< "$(box_md "$p")"
  : > "$CFG"; _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(seed_md)" ]
}

# The box CLAUDE.md's base (AIRLOCK_BOX_CLAUDE_MD) and the account's additions
# (AIRLOCK_BOX_CLAUDE_EXTRA, else ~/.config/claude-airlock/box-CLAUDE.md).
mdfile() {  # mdfile <path> <text> [owner] [mode]
  mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"
  printf '%s %s\n' "${3:-0}" "$1" >> "$FO"; printf '%s %s\n' "${4:-644}" "$1" >> "$FM"
}

@test "box CLAUDE.md layers: base none, a base file, the default additions, named additions, in order" {
  p="$(mkproj layers)"
  printf 'AIRLOCK_BOX_CLAUDE_MD=none\n' > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "" ]
  mdfile "$Q/base.md" "BASE-TEXT"
  printf 'AIRLOCK_BOX_CLAUDE_MD=%s\n' "$Q/base.md" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "BASE-TEXT" ]
  [ "$(stat -c %a "$(state_dir "$p")/dot-claude/CLAUDE.md")" = 644 ]
  # the account's own file, found by default, after the toolkit's base
  : > "$CFG"; mdfile "$AIRLOCK_HOME/.config/claude-airlock/box-CLAUDE.md" "MINE" "$(id -u)" 600
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(seed_md; printf '\nMINE')" ]
  # a named one (root's) wins over the default; with web research it sits before the how-to
  mdfile "$Q/extra.md" "NAMED"; webq; webbox
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:ro"\nAIRLOCK_BOX_CLAUDE_EXTRA=%s\n' "$B/requests" "$B/answers" "$Q/lib" "$Q/extra.md" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(printf '# RULE-TOP\n\n'; seed_md; printf '\nNAMED\n\n## HOW-TO-ASK')" ]
  # another file of the account's own in its config dir, named
  mdfile "$AIRLOCK_HOME/.config/claude-airlock/work.md" "WORK" "$(id -u)" 600
  printf 'AIRLOCK_BOX_CLAUDE_EXTRA=%s\n' "$AIRLOCK_HOME/.config/claude-airlock/work.md" > "$CFG"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(seed_md; printf '\nWORK')" ]
}

@test "box CLAUDE.md layers refused (the launch stops): missing, unsafe file, outside the two trusted places, through a link" {
  p="$(mkproj layref)"
  launched_any() { engine_args | grep -q '^ENGINE_INVOKED='; }
  stops() {  # stops <var> <path> <message part>
    printf '%s=%s\n' "$1" "$2" > "$CFG"
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [ "$status" -ne 0 ] && ! launched_any || { echo "launched with $1=$2: $output"; return 1; }
    [[ "$output" == *"$3"* ]] || { echo "no '$3' for $1=$2: $output"; return 1; }
    if grep -q SECRET "$(state_dir "$p")/dot-claude/CLAUDE.md" 2>/dev/null; then echo "secret copied: $1=$2"; return 1; fi
  }
  where="root's in a tree only root may write"
  stops AIRLOCK_BOX_CLAUDE_MD "$Q/nope.md" "does not exist"
  stops AIRLOCK_BOX_CLAUDE_EXTRA "$Q/nope.md" "does not exist"
  mdfile "$Q/other.md" x 4242; stops AIRLOCK_BOX_CLAUDE_EXTRA "$Q/other.md" "$where"
  mdfile "$Q/gw.md" x 0 664; stops AIRLOCK_BOX_CLAUDE_MD "$Q/gw.md" "no one else may write"
  mdfile "$Q/big.md" x; head -c 65537 /dev/zero > "$Q/big.md"; stops AIRLOCK_BOX_CLAUDE_EXTRA "$Q/big.md" "at most 64 KiB"
  mkdir -p "$Q/d"; printf '0 %s\n' "$Q/d" >> "$FO"; stops AIRLOCK_BOX_CLAUDE_MD "$Q/d" "readable regular file"
  # root's file under a directory someone else may write
  mkdir -p "$T/open"; printf '0 %s\n' "$T/open" >> "$FO"; printf '775 %s\n' "$T/open" >> "$FM"
  mdfile "$T/open/f.md" x; stops AIRLOCK_BOX_CLAUDE_MD "$T/open/f.md" "$where"
  # root's file under a directory of another account's (not writable by others)
  mkdir -p "$T/theirs"; printf '4242 %s\n' "$T/theirs" >> "$FO"; printf '755 %s\n' "$T/theirs" >> "$FM"
  mdfile "$T/theirs/f.md" x; stops AIRLOCK_BOX_CLAUDE_MD "$T/theirs/f.md" "$where"
  # root's file in a root-owned directory under a directory of the account's: the whole chain counts
  mkdir -p "$p/../mine/rootdir"; m="$(readlink -f "$p/../mine")"
  printf '%s %s\n' "$(id -u)" "$m" >> "$FO"; printf '755 %s\n' "$m" >> "$FM"
  printf '0 %s\n' "$m/rootdir" >> "$FO"; printf '755 %s\n' "$m/rootdir" >> "$FM"
  mdfile "$m/rootdir/f.md" x; stops AIRLOCK_BOX_CLAUDE_MD "$m/rootdir/f.md" "$where"
  # a box-writable directory turned into a link to the config dir: the configured name is not in it
  mdfile "$AIRLOCK_HOME/.config/claude-airlock/token" "SECRET-TOKEN" "$(id -u)" 600
  ln -s "$AIRLOCK_HOME/.config/claude-airlock" "$p/sub"
  stops AIRLOCK_BOX_CLAUDE_EXTRA "$p/sub/token" "$where"
  # root's file this account can't read
  mdfile "$Q/closed.md" x; chmod 000 "$Q/closed.md"; stops AIRLOCK_BOX_CLAUDE_EXTRA "$Q/closed.md" "readable regular file"
  # the account's files anywhere but its config dir: the workspace, the box state, $AIRLOCK_TMP
  mdfile "$p/notes.md" x "$(id -u)" 600; stops AIRLOCK_BOX_CLAUDE_EXTRA "$p/notes.md" "$where"
  sd="$(state_dir "$p")"; mdfile "$sd/dot-claude/mine.md" x "$(id -u)" 600; stops AIRLOCK_BOX_CLAUDE_EXTRA "$sd/dot-claude/mine.md" "$where"
  mkdir -p "$AIRLOCK_HOME/.config/claude-airlock/sub"; mdfile "$AIRLOCK_HOME/.config/claude-airlock/sub/x.md" x "$(id -u)" 600
  stops AIRLOCK_BOX_CLAUDE_EXTRA "$AIRLOCK_HOME/.config/claude-airlock/sub/x.md" "$where"
  # a box-writable name turned into a link to a secret of the account's: never copied in
  mkdir -p "$AIRLOCK_HOME/.ssh"; printf 'SECRET-KEY\n' > "$AIRLOCK_HOME/.ssh/id_test"; chmod 600 "$AIRLOCK_HOME/.ssh/id_test"
  printf '%s %s\n' "$(id -u)" "$AIRLOCK_HOME/.ssh/id_test" >> "$FO"
  rm -f "$p/notes.md"; ln -s "$AIRLOCK_HOME/.ssh/id_test" "$p/notes.md"
  stops AIRLOCK_BOX_CLAUDE_EXTRA "$p/notes.md" "$where"
  # ...even to a root's file, and a link into the config dir from outside it
  ln -sf "$Q/base.md" "$p/notes.md" 2>/dev/null; mdfile "$Q/base.md" "BASE"; stops AIRLOCK_BOX_CLAUDE_MD "$p/notes.md" "$where"
  ln -s "$AIRLOCK_HOME/.config/claude-airlock/work.md" "$p/w.md"; mdfile "$AIRLOCK_HOME/.config/claude-airlock/work.md" x "$(id -u)" 600
  ln -s "$AIRLOCK_HOME/.config/claude-airlock/work.md" "$AIRLOCK_HOME/.config/claude-airlock/link.md"
  stops AIRLOCK_BOX_CLAUDE_EXTRA "$AIRLOCK_HOME/.config/claude-airlock/link.md" "$where"
  # a bad default file stops the launch too (a directory there, or another owner's file)
  : > "$CFG"; mkdir -p "$AIRLOCK_HOME/.config/claude-airlock/box-CLAUDE.md"
  : > "$ENGINE_ARGS_FILE"; run _launch "$p"; [ "$status" -ne 0 ] && ! launched_any
  [[ "$output" == *"readable regular file"* ]]
  rmdir "$AIRLOCK_HOME/.config/claude-airlock/box-CLAUDE.md"; mdfile "$AIRLOCK_HOME/.config/claude-airlock/box-CLAUDE.md" x 4242
  : > "$ENGINE_ARGS_FILE"; run _launch "$p"; [ "$status" -ne 0 ] && ! launched_any
  [[ "$output" == *"$where"* ]]
}

@test "box CLAUDE.md: the default additions are found through a symlinked HOME" {
  p="$(mkproj layhome)"
  mdfile "$AIRLOCK_HOME/.config/claude-airlock/box-CLAUDE.md" "MINE" "$(id -u)" 600
  ln -s "$AIRLOCK_HOME" "$T/homelink"
  real="$AIRLOCK_HOME"; export AIRLOCK_HOME="$T/homelink"
  : > "$ENGINE_ARGS_FILE"; _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -q '^ENGINE_INVOKED='
  grep -qx MINE "$real/.config/claude-airlock/state/$(_slug "$p")/dot-claude/CLAUDE.md"
}

@test "box CLAUDE.md: a box's own edits to it are replaced at the next launch" {
  p="$(mkproj layedit)"
  _launch "$p" >/dev/null 2>&1 || true
  printf 'PLANTED\n' >> "$(state_dir "$p")/dot-claude/CLAUDE.md"
  _launch "$p" >/dev/null 2>&1 || true
  [ "$(box_md "$p")" = "$(seed_md)" ]
}

# A host directory from outside /home can sit on a mount without nosuid,nodev; podman adds
# both, docker's -v takes neither (it would refuse the run), so docker gets the plain mode.
@test "extra mounts: nosuid,nodev under podman, the plain mode under docker" {
  p="$(mkproj emopts)"
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro"\n' "$Q/requests" "$Q/answers" > "$CFG"
  AIRLOCK_ENGINE_OVERRIDE=podman _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro,nosuid,nodev"
  AIRLOCK_ENGINE_OVERRIDE=docker _launch "$p" >/dev/null 2>&1 || true
  engine_args | grep -qx -- "$Q/requests:$Q/requests:rw"
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro"
}

# A directory of the account's own may be mounted read-write when the directory right above it
# is the account's too and closed to everyone else (0700): the box can chmod the directory it
# mounts open, and only the one above (which it doesn't have) then keeps others out. The agents'
# own queue directories are set up so. A root-owned directory above doesn't do, whatever its
# mode: who is in its group, and its ACL, are not the launcher's to know.
@test "extra mounts: read-write for a directory of ours inside a directory of ours closed to everyone else; not under one that is open, root's or another account's" {
  p="$(mkproj emown)"; webbox
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro"\n' "$B/requests" "$B/answers" > "$CFG"
  run _launch "$p"
  engine_args | grep -qx -- "$B/requests:$B/requests:rw$HB" || { echo "$output"; return 1; }
  engine_args | grep -qx -- "$B/answers:$B/answers:ro$HB"
  refused() {  # refused <what>: requests not mounted, with the rw reason or the walk's
    : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    [[ "$output" == *"NOT mounting AIRLOCK_EXTRA_MOUNTS entry '$B/requests:rw'"* ]] || { echo "$1: $output"; return 1; }
    if engine_args | grep -q -- "^$B/requests:"; then echo "$1: mounted"; return 1; fi
  }
  setmode() { sed -i "\\| $B\$|d" "$FM"; printf '%s %s\n' "$1" "$B" >> "$FM"; }
  setowner() { sed -i "\\| $B\$|d" "$FO"; printf '%s %s\n' "$1" "$B" >> "$FO"; }
  # the directory above ours, but open to its group or to others in any way
  for m in 750 710 701 705 755 2700; do
    setmode "$m"
    if [ "$m" = 2700 ]; then : > "$ENGINE_ARGS_FILE"; run _launch "$p"; engine_args | grep -qx -- "$B/requests:$B/requests:rw$HB" || { echo "2700: $output"; return 1; }
    else refused "ours $m"; fi
  done
  # root's, however closed (its group and ACL are unknown), or another account's
  setowner 0
  for m in 700 750 755; do setmode "$m"; refused "root's $m"; done
  [[ "$output" == *"read-write needs a directory root owns, or one of yours inside a directory of yours that is closed to everyone else"* ]] || { echo "$output"; return 1; }
  setowner 4242; setmode 700; refused "another account's"
  # read-only too needs the walk to hold: above a mounted directory only root's, or ours and closed
  if engine_args | grep -q -- "^$B/answers:"; then echo "answers mounted under another account's directory"; return 1; fi
  setowner "$(id -u)"; setmode 750; : > "$ENGINE_ARGS_FILE"; run _launch "$p"
  if engine_args | grep -q -- "^$B/answers:"; then echo "answers mounted under a group-readable directory of ours"; return 1; fi
  [[ "$output" == *"must be root's, or, right above it and outside your home, yours and closed to everyone else"* ]] || { echo "$output"; return 1; }
  # and only right above: a directory of ours further up is refused as before
  setmode 700; printf '%s %s\n' "$(id -u)" "$Q/box" >> "$FO"; printf '700 %s\n' "$Q/box" >> "$FM"
  : > "$ENGINE_ARGS_FILE"; run _launch "$p"
  if engine_args | grep -q -- "^$B/"; then echo "mounted under two directories of ours"; return 1; fi
}

# Under gVisor a box reaches a host directory only if its account owns it (owner and group) or
# everyone may read and enter it: a group or ACL grant to the account doesn't reach the box. Such
# a mount is left out, with the reason, instead of handing the box a directory it can't open.
@test "under gVisor: someone else's directory is mounted only if everyone may read and enter it; ours and root's readable lib are" {
  p="$(mkproj emrunsc)"; webq; webbox
  said() { [[ "$output" == *"NOT mounting AIRLOCK_EXTRA_MOUNTS entry '$1': under gVisor (AIRLOCK_RUNTIME=runsc) a box reaches only directories that are yours"* ]]; }
  printf 'AIRLOCK_RUNTIME=runsc\nAIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:rw %s:ro %s:ro"\n' "$Q/requests" "$Q/answers" "$B/requests" "$B/answers" "$Q/lib" > "$CFG"
  run _launch "$p"
  said "$Q/requests:rw" || { echo "$output"; return 1; }       # root's 3770: a group grant
  said "$Q/answers:ro" || { echo "$output"; return 1; }        # root's 2750
  if said "$B/requests:rw" || said "$B/answers:ro" || said "$Q/lib:ro"; then echo "$output"; return 1; fi
  # ours by owner but with another group: the box's root isn't privileged over it either
  printf '4242 %s\n' "$B/answers" >> "$FG"; run _launch "$p"
  said "$B/answers:ro" || { echo "group: $output"; return 1; }
  : > "$FG"
  # everyone must be able to read AND enter: 0754 (r only) and 0751 (x only) are not enough
  for m in 754 751 750; do
    printf '%s %s\n' "$m" "$Q/lib" >> "$FM"; run _launch "$p"; sed -i '$d' "$FM"
    said "$Q/lib:ro" || { echo "lib $m: $output"; return 1; }
  done
  # a root-owned directory everyone may read, asked for read-write: read-only, and said
  mkdir -p "$Q/pub"; printf '0 %s\n' "$Q/pub" >> "$FO"; printf '755 %s\n' "$Q/pub" >> "$FM"
  printf 'AIRLOCK_RUNTIME=runsc\nAIRLOCK_EXTRA_MOUNTS="%s:rw"\n' "$Q/pub" > "$CFG"; run _launch "$p"
  [[ "$output" == *"entry '$Q/pub:rw' is mounted read-only: under gVisor"* ]] || { echo "$output"; return 1; }
  # the paste dir by the same rule: another account's group-readable drop dir is left out, ours is not named
  mkdir -p "$Q/drop"; printf '4242 %s\n' "$Q/drop" >> "$FO"; printf '2750 %s\n' "$Q/drop" >> "$FM"
  printf 'AIRLOCK_RUNTIME=runsc\nAIRLOCK_PASTE_DIR=%s\n' "$Q/drop" > "$CFG"; run _launch "$p"
  [[ "$output" == *"NOT mounting AIRLOCK_PASTE_DIR: under gVisor (AIRLOCK_RUNTIME=runsc) a box reaches only directories that are yours"* ]] || { echo "$output"; return 1; }
  mkdir -p "$B/pastes"; printf '%s %s\n' "$(id -u)" "$B/pastes" >> "$FO"; printf '700 %s\n' "$B/pastes" >> "$FM"
  printf 'AIRLOCK_RUNTIME=runsc\nAIRLOCK_PASTE_DIR=%s\n' "$B/pastes" > "$CFG"; run _launch "$p"
  [[ "$output" != *"NOT mounting AIRLOCK_PASTE_DIR"* ]] || { echo "$output"; return 1; }
  # the same configs without gVisor: all of them mount, read-write as asked
  printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw %s:ro %s:rw"\nAIRLOCK_PASTE_DIR=%s\n' "$Q/requests" "$Q/answers" "$Q/pub" "$Q/drop" > "$CFG"
  : > "$ENGINE_ARGS_FILE"; run _launch "$p"
  [[ "$output" != *"under gVisor"* ]] || { echo "$output"; return 1; }
  engine_args | grep -qx -- "$Q/answers:$Q/answers:ro$HB"
  engine_args | grep -qx -- "$Q/requests:$Q/requests:rw$HB"
  engine_args | grep -qx -- "$Q/pub:$Q/pub:rw$HB"
  engine_args | grep -qx -- "$Q/drop:$Q/drop:ro$HB"
}

# The directory above may be the account's own only outside its home: the home tree is where
# boxes get their workspaces and shares, so a box could hold that directory and swap what is in it.
@test "extra mounts and the paste dir: a directory of ours right above is never accepted inside our home, closed or not" {
  p="$(mkproj emhome)"
  h="$(readlink -f "$AIRLOCK_HOME")"; chmod 700 "$h"; mkdir -p "$h/bin" "$h/own/drop"; chmod 700 "$h/bin" "$h/own" "$h/own/drop"
  for d in "$h/bin" "$h/own/drop"; do
    printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw"\n' "$d" > "$CFG"; : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    if engine_args | grep -q -- "^$d:"; then echo "$d mounted"; return 1; fi
    [[ "$output" == *"NOT mounting AIRLOCK_EXTRA_MOUNTS entry '$d:rw'"* ]] || { echo "$output"; return 1; }
    printf 'AIRLOCK_EXTRA_MOUNTS="%s:ro"\n' "$d" > "$CFG"; : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    if engine_args | grep -q -- "^$d:"; then echo "$d mounted read-only"; return 1; fi
    printf 'AIRLOCK_PASTE_DIR=%s\n' "$d" > "$CFG"; : > "$ENGINE_ARGS_FILE"; run _launch "$p"
    if engine_args | grep -q -- "^$d:"; then echo "$d mounted as the paste dir"; return 1; fi
    [[ "$output" == *"NOT mounting AIRLOCK_PASTE_DIR"* ]] || { echo "$output"; return 1; }
  done
  # the same shape outside the home is what the exception is for
  webbox; printf 'AIRLOCK_EXTRA_MOUNTS="%s:rw"\n' "$B/requests" > "$CFG"; : > "$ENGINE_ARGS_FILE"; run _launch "$p"
  engine_args | grep -qx -- "$B/requests:$B/requests:rw$HB" || { echo "$output"; return 1; }
}
