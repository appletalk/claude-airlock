#!/usr/bin/env bats
# The proxy's interception CA in the proxy posture: airlock-envoy publishes <listener>.ca.crt
# next to the socket when that listener intercepts the Anthropic tunnel. The launcher mounts it
# read-only into the box and points NODE_EXTRA_CA_CERTS at it, so the box's Claude Code trusts
# the proxy for those hosts. What matters most: it decides what the box's Claude trusts, so a
# file that is not root's, not in a root-only directory, or not PEM certificates only is not
# used, and the launch goes on without it; and without a published CA nothing changes.
#
# Same socket fixtures as box-clients.bats: a `stat` stub reports owners from $FAKE_OWNERS.

load helper
setup() {
  setup_airlock_env
  SVC=777
  export FAKE_OWNERS="$BATS_TEST_TMPDIR/owners"
  export FAKE_FSTYPE=tmpfs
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
  chmod +x "$STUBBIN/stat"
  SD="$BATS_TEST_TMPDIR/svc"
  mkdir -p "$SD"; chmod 755 "$SD"
  rootdirs "$SD"
  S="$SD/work.sock"
  C="$SD/work.ca.crt"
  svcsock "$S"
  P="$(mkproj pca)"
  _launch "$P" egress proxy "$S" >/dev/null
  # The env-file and the mounted CA exist only while the launcher runs: the stub engine copies
  # them when it is asked to run.
  SNAP="$BATS_TEST_TMPDIR/snap"
  for e in podman docker; do
    mv "$STUBBIN/$e" "$STUBBIN/$e.orig"
    cat > "$STUBBIN/$e" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = run ]; then
  rm -rf "$SNAP"; mkdir -p "$SNAP"
  prev=""
  for a in "\$@"; do
    [ "\$prev" = --env-file ] && cp "\$a" "$SNAP/env"
    case "\$a" in *:/etc/airlock-box/proxy-ca.crt:ro) cp "\${a%%:*}" "$SNAP/ca" ;; esac
    prev="\$a"
  done
fi
exec "$STUBBIN/$e.orig" "\$@"
EOF
    chmod +x "$STUBBIN/$e"
  done
}

mksock() { python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"; }
owns() { printf '%s %s\n' "$1" "$2" >> "$FAKE_OWNERS"; }
rootdirs() { local d="$1"; while :; do owns 0 "$d"; [ "$d" = / ] && break; d="$(dirname "$d")"; done; }
svcsock() { mksock "$1"; owns "$SVC" "$1"; }
launched() { engine_args | grep -q '^ENGINE_INVOKED='; }
arg_matches() { engine_args | grep -q -- "$1"; }
# A CA as airlock-envoy publishes it: root's, 0644, PEM.
PEM='-----BEGIN CERTIFICATE-----
MIIB4zCCAWigAwIBAgIUAbCdEf0123456789abcdefABCDEwCgYIKoZIzj0EAwMw
KDEmMCQGA1UEAwwdYWlybG9jay1lbnZveSBpbnRlcmNlcHRpb24gQ0EwHhcNMDAw
-----END CERTIFICATE-----'
ca() { printf '%s\n' "${1-$PEM}" > "$C"; chmod 644 "$C"; owns 0 "$C"; }
trusted() {
  launched || { echo "engine not invoked"; return 1; }
  arg_matches "^$C:/etc/airlock-box/proxy-ca.crt:ro\$" && arg_matches '^NODE_EXTRA_CA_CERTS=/etc/airlock-box/proxy-ca.crt$'
}
not_trusted() {
  launched || { echo "engine not invoked"; return 1; }
  refute arg_matches 'proxy-ca.crt'
  refute arg_matches 'NODE_EXTRA_CA_CERTS'
}
box_md() { cat "$(state_dir "$P")/dot-claude/CLAUDE.md"; }

@test "no CA beside the socket: the box trusts nothing extra, its CLAUDE.md says nothing of it" {
  _launch "$P" >/dev/null 2>&1 || true
  not_trusted
  refute grep -q 'Anthropic traffic is inspected' <<< "$(box_md)"
}

@test "a CA as airlock-envoy publishes it: mounted read-only, NODE_EXTRA_CA_CERTS names it, the box told" {
  ca
  _launch "$P" >/dev/null 2>&1 || true
  trusted
  [ "$(cat "$SNAP/ca")" = "$PEM" ]
  grep -q 'Anthropic traffic is inspected' <<< "$(box_md)"
  grep -q 'airlock-envoy:' <<< "$(box_md)"
  # what the CA can do, so the box's Claude doesn't overstate it ("any HTTPS site")
  grep -q "vouch only for Anthropic's two API hosts" <<< "$(box_md)"
  grep -q 'cannot impersonate any' <<< "$(box_md)"
}

@test "a CA with two certificates (a rotation's overlap, a chain): used" {
  ca "$PEM
$PEM"
  _launch "$P" >/dev/null 2>&1 || true
  trusted
}

@test "a CA not root's: not used, said so, the launch goes on" {
  ca; owns "$SVC" "$C"
  run _launch "$P"
  [[ "$output" == *"ignoring $C"*"root's"* ]]
  not_trusted
}

@test "a CA group- or world-writable: not used" {
  ca; chmod 664 "$C"
  run _launch "$P"
  [[ "$output" == *"ignoring $C"* ]]
  not_trusted
}

@test "the socket's directory not root's: the launch is refused, so nothing is trusted" {
  ca; owns "$SVC" "$SD"
  run _launch "$P"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be owned by root"* ]]
  refute launched
}

@test "a symlink named like the CA: not used" {
  printf '%s\n' "$PEM" > "$BATS_TEST_TMPDIR/real.crt"; owns 0 "$BATS_TEST_TMPDIR/real.crt"
  ln -s "$BATS_TEST_TMPDIR/real.crt" "$C"; owns 0 "$C"
  run _launch "$P"
  [[ "$output" == *"ignoring $C: not a regular file"* ]]
  not_trusted
}

@test "not PEM certificates only (a key, other text, an unclosed block, nothing): not used" {
  for body in "-----BEGIN PRIVATE KEY-----
MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDAA
-----END PRIVATE KEY-----" "$PEM
not base64 here" "-----BEGIN CERTIFICATE-----
MIIB4zCCAWigAwIBAgIU" "" "# a comment
$PEM" "-----BEGIN CERTIFICATE-----
-----BEGIN CERTIFICATE-----
MIIB
-----END CERTIFICATE-----" "-----BEGIN CERTIFICATE-----
not base64!
-----END CERTIFICATE-----" "-----BEGIN CERTIFICATE-----
MIIB
-----BEGIN PRIVATE KEY-----
MIIB
-----END CERTIFICATE-----" "-----BEGIN CERTIFICATE-----
-----END CERTIFICATE-----" "-----BEGIN CERTIFICATE-----
====
-----END CERTIFICATE-----" "$PEM
" "$(printf '%s\r' "$PEM")"; do
    ca "$body"
    : > "$ENGINE_ARGS_FILE"
    run _launch "$P"
    [[ "$output" == *"ignoring $C: not PEM certificates only"* ]] || { echo "accepted: $body"; return 1; }
    not_trusted
  done
}

@test "a NUL inside a base64 line (read would drop it): not used" {
  ca; printf -- '-----BEGIN CERTIFICATE-----\nMIIB\0MIIB\n-----END CERTIFICATE-----\n' > "$C"
  run _launch "$P"
  [[ "$output" == *"ignoring $C: not PEM certificates only"* ]]
  not_trusted
}

@test "egress show: the CA's directory not root's is said, though the launch already refuses" {
  ca; owns "$SVC" "$SD"
  run _launch "$P" egress show
  [[ "$output" == *"launches are REFUSED"* ]]
  [[ "$output" == *"interception CA: not used (ignoring $C: it and its directory must be root's"* ]]
}

@test "egress show: a usable CA behind a refused socket is not called trusted" {
  ca; rm -f "$S"
  run _launch "$P" egress show
  [[ "$output" == *"launches are REFUSED"* ]]
  [[ "$output" == *"interception CA: $C (unused while launches are refused)"* ]]
  refute grep -q 'trusts it' <<< "$output"
}

@test "a CA over 64 KiB: not used" {
  ca "$(for _ in $(seq 400); do printf '%s\n' "$PEM"; done)"
  run _launch "$P"
  [[ "$output" == *"over 64 KiB"* ]]
  not_trusted
}

@test "with a CA, a project secret can't name another NODE_EXTRA_CA_CERTS; without one it can" {
  _launch "$P" secret set NODE_EXTRA_CA_CERTS /etc/ssl/certs/corp.pem >/dev/null
  ca
  run _launch "$P"
  [[ "$output" == *"ignoring secret NODE_EXTRA_CA_CERTS: the proxy's interception CA sets it"* ]]
  trusted
  refute grep -q '^NODE_EXTRA_CA_CERTS=' "$SNAP/env"
  rm -f "$C"
  : > "$ENGINE_ARGS_FILE"
  run _launch "$P"
  not_trusted
  grep -qx 'NODE_EXTRA_CA_CERTS=/etc/ssl/certs/corp.pem' "$SNAP/env"
}

@test "egress show: the CA when it is used, why not when it isn't" {
  run _launch "$P" egress show
  refute grep -q 'interception CA' <<< "$output"
  ca
  run _launch "$P" egress show
  [[ "$output" == *"interception CA: $C (the box's Claude Code trusts it"* ]]
  owns "$SVC" "$C"
  run _launch "$P" egress show
  [[ "$output" == *"interception CA: not used (ignoring $C"* ]]
}

@test "a project without the proxy posture: no CA, whatever is beside a socket" {
  ca
  q="$(mkproj other)"
  _launch "$q" egress dev >/dev/null 2>&1 || true
  : > "$ENGINE_ARGS_FILE"
  _launch "$q" >/dev/null 2>&1 || true
  launched
  refute arg_matches 'proxy-ca.crt'
  refute arg_matches 'NODE_EXTRA_CA_CERTS'
}

# Interception required (AIRLOCK_REQUIRE_INTERCEPT, config or environment): fail closed.
@test "interception required, no CA beside the socket: not launched, said why" {
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P"
  [ "$status" -ne 0 ]
  [[ "$output" == *"interception is required here"* && "$output" == *"publishes no usable interception CA"* ]]
  refute launched
}

@test "interception required, a CA not root's: not launched" {
  ca; owns 1000 "$C"
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P"
  [ "$status" -ne 0 ]; refute launched
}

@test "interception required, the CA published: launched and trusted" {
  ca
  AIRLOCK_REQUIRE_INTERCEPT=1 _launch "$P" >/dev/null 2>&1 || true
  trusted
}

@test "interception required from the config: the environment can't turn it off" {
  export TEST_AIRLOCK_CONFIG="$BATS_TEST_TMPDIR/config"
  printf 'AIRLOCK_REQUIRE_INTERCEPT=1\n' > "$TEST_AIRLOCK_CONFIG"
  AIRLOCK_REQUIRE_INTERCEPT=0 run _launch "$P"
  [ "$status" -ne 0 ]; refute launched
}

@test "interception required, a posture that is not a proxy: not launched" {
  _launch "$P" egress minimal >/dev/null
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a proxy that can inspect"* ]]
  refute launched
}

@test "interception required, a value not 0 or 1: read as required" {
  AIRLOCK_REQUIRE_INTERCEPT=yes run _launch "$P"
  [ "$status" -ne 0 ]; refute launched
  [[ "$output" == *"read as 1 (required)"* ]]
}

@test "egress show: interception required, met or not" {
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P" egress show
  [[ "$output" == *"interception required (AIRLOCK_REQUIRE_INTERCEPT) and no usable CA: launches are refused"* ]]
  ca
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P" egress show
  [[ "$output" == *"interception required (AIRLOCK_REQUIRE_INTERCEPT): met"* ]]
}

@test "interception required from the environment, config 0: still required" {
  export TEST_AIRLOCK_CONFIG="$BATS_TEST_TMPDIR/config"
  printf 'AIRLOCK_REQUIRE_INTERCEPT=0\n' > "$TEST_AIRLOCK_CONFIG"
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P"
  [ "$status" -ne 0 ]; refute launched
}

@test "interception required, a CA not root's: the refusal says why" {
  ca; owns 1000 "$C"
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be root's"* ]]
}

@test "egress show and posture changes say interception is required outside proxy mode" {
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P" egress minimal
  [[ "$output" == *"launches are refused outside proxy mode"* ]]
  AIRLOCK_REQUIRE_INTERCEPT=1 run _launch "$P" egress show
  [[ "$output" == *"the posture is not a proxy: launches are refused"* ]]
}


# Recording required for a project (AIRLOCK_REQUIRE_RECORD): only a listener whose manifest,
# root's, says so.
clients() { printf '# airlock-envoy: hosts\n%b' "${1:-}" > "$SD/work.clients"; chmod 644 "$SD/work.clients"; owns 0 "$SD/work.clients"; }
rec() { : > "$ENGINE_ARGS_FILE"; printf 'AIRLOCK_REQUIRE_RECORD=%q\n' "$1" > "$BATS_TEST_TMPDIR/config"; TEST_AIRLOCK_CONFIG="$BATS_TEST_TMPDIR/config" run _launch "$P"; }
@test "recording required: a listener that doesn't record, or no manifest, refuses; one that does launches" {
  rec "$P"; [ "$status" -ne 0 ]; refute launched; [[ "$output" == *"doesn't record"* ]]
  clients 'git.example.org 443 git yes\n'; rec "$P"; [ "$status" -ne 0 ]; refute launched
  clients '#record: on\n # record: on\n# record: on.\n'; rec "$P"; [ "$status" -ne 0 ]; refute launched
  clients '# record: on\ngit.example.org 443 git yes\n'; rec "$P"; launched
  chmod 666 "$SD/work.clients"; rec "$P"; [ "$status" -ne 0 ]; refute launched          # anyone could have said so
  chmod 644 "$SD/work.clients"; owns 1000 "$SD/work.clients"; rec "$P"; [ "$status" -ne 0 ]; refute launched
}

@test "recording required for which projects: this one, one above it, all; not a neighbour; a relative path reads as all" {
  for v in "$P" "$P/" "$(dirname "$P")" "/nowhere:$P" / all relative; do rec "$v"; [ "$status" -ne 0 ] || { echo "launched: $v"; return 1; }; done
  # a path that isn't there may be a typo or another separator: never quietly unrecorded
  for v in /nowhere "/nowhere $P" "$P,/nowhere" "$P " "$P"$'\n'/tmp "$P/below"; do
    [ "$v" != "$P/below" ] || mkdir -p "$P/below"
    rec "$v"; [ "$status" -ne 0 ] || { echo "launched: $v"; return 1; }
  done
  mkdir -p "$P-other"
  for v in "" "$P-other" "$P-other:" ":$P-other"; do rec "$v"; launched || { echo "refused: $v: $output"; return 1; }; done
}

@test "recording required: a list written as a bash array counts in full" {
  mkdir -p "$P-other"; printf 'AIRLOCK_REQUIRE_RECORD=(%q %q)\n' "$P-other" "$P" > "$BATS_TEST_TMPDIR/config"
  : > "$ENGINE_ARGS_FILE"; TEST_AIRLOCK_CONFIG="$BATS_TEST_TMPDIR/config" run _launch "$P"
  [ "$status" -ne 0 ]; refute launched
}

@test "airlock egress show says whether recording is required, and met" {
  show() { printf 'AIRLOCK_REQUIRE_RECORD=%q\n' "$1" > "$BATS_TEST_TMPDIR/config"; TEST_AIRLOCK_CONFIG="$BATS_TEST_TMPDIR/config" run _launch "$P" egress show; }
  show "$P"; [[ "$output" == *"recording required (AIRLOCK_REQUIRE_RECORD) and the listener doesn't record: launches are refused"* ]]
  clients '# record: on\n'; show "$P"; [[ "$output" == *"recording required (AIRLOCK_REQUIRE_RECORD): met"* ]]
  show ""; [[ "$output" != *"recording required"* ]]
}

@test "recording required: a posture that isn't a proxy, or another granted socket beside it, refuses" {
  clients '# record: on\n'
  mkdir -p "$(state_dir "$P")"; printf '%s\n' "$SD/other.sock" > "$(state_dir "$P")/sockets"
  rec "$P"; [ "$status" -ne 0 ]; refute launched; [[ "$output" == *"other sockets"* ]]
  rm "$(state_dir "$P")/sockets"; _launch "$P" egress minimal >/dev/null
  rec "$P"; [ "$status" -ne 0 ]; refute launched; [[ "$output" == *"not a proxy that records"* ]]
}
