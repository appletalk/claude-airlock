#!/usr/bin/env bats
# Box clients in the proxy posture: the proxy's client manifest (<listener>.clients next to its
# socket, written by airlock-envoy) names the hosts the box reaches by plain HTTP. The launcher
# points the box's git (url.insteadOf in the box's own gitconfig) and gh (a box-only config
# that talks over the socket, a placeholder token) at them. What matters most: the manifest
# ends up in git config, so a file that is not root's, or has any line out of form, is not
# used at all, and the launch goes on without it.
#
# Same socket fixtures as egress-proxy.bats: a `stat` stub reports owners from $FAKE_OWNERS
# (and modes from $FAKE_OWNERS.modes).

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
if [ "$1" = -c ] && [ "$2" = %a ] && [ -s "${FAKE_OWNERS:-}.modes" ]; then
  m="$(awk -v p="$3" '{ q = $0; sub(/^[^ ]+ /, "", q) } q == p { m = $1 } END { print m }' "$FAKE_OWNERS.modes")"
  [ -n "$m" ] && { echo "$m"; exit 0; }
fi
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
  M="$SD/work.clients"
  svcsock "$S"
  P="$(mkproj bc)"
  _launch "$P" egress proxy "$S" >/dev/null
  # The box config lives as long as its session, which the stub engine ends at once: the
  # stub snapshots each mounted box config (and where it was) before the launcher cleans up.
  SNAP="$BATS_TEST_TMPDIR/snap"
  for e in podman docker; do
    mv "$STUBBIN/$e" "$STUBBIN/$e.orig"
    cat > "$STUBBIN/$e" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = run ]; then
  rm -rf "$SNAP"; mkdir -p "$SNAP"
  for a in "\$@"; do
    case "\$a" in
      *:/home/dev/.gitconfig:rw) cp "\${a%%:*}" "$SNAP/gitconfig"; echo "\${a%%:*}" > "$SNAP/gitconfig.src" ;;
      *:/etc/airlock-box/gh:ro) cp -r "\${a%%:*}" "$SNAP/gh"; echo "\${a%%:*}" > "$SNAP/gh.src" ;;
      *:/etc/airlock-box/kube:ro) cp -r "\${a%%:*}" "$SNAP/kube"; echo "\${a%%:*}" > "$SNAP/kube.src" ;;
    esac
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
has_arg() { engine_args | grep -qx -- "$1"; }
arg_matches() { engine_args | grep -q -- "$1"; }
gitcfg() { cat "$SNAP/gitconfig" 2>/dev/null; }
# A manifest as airlock-envoy writes it: root's, 0644. Body as printf %b.
manifest() {
  printf '# airlock-envoy: the plain-HTTP hosts of listener work\n%b' "$1" > "$M"
  chmod 644 "$M"; owns 0 "$M"
}
host_config() { mkdir -p "$AIRLOCK_HOME/.config/claude-airlock"; printf '%s\n' "$1" > "$AIRLOCK_HOME/.config/claude-airlock/config"; }
# What the box's git makes of a remote URL, with only the box gitconfig in play.
box_url() {
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$SNAP/gitconfig" HOME=/nonexistent \
    git -C / ls-remote --get-url "$1"
}
no_clients() {
  launched                                       || { echo "engine not invoked"; return 1; }
  refute grep -q '^\[url' <<< "$(gitcfg)"
  refute grep -qi -e core -e sshcommand <<< "$(gitcfg)"
  refute arg_matches '^GH_TOKEN='
  refute arg_matches '^GH_CONFIG_DIR='
  refute arg_matches 'airlock-box/gh'
  refute arg_matches '^GITEA_'
  refute arg_matches 'airlock-box/kube'
  refute arg_matches '^KUBECONFIG='
}

@test "no manifest: the box's git and gh are left alone" {
  _launch "$P" >/dev/null 2>&1 || true
  no_clients
}

@test "a manifest: git remotes of its git hosts become http:// in the box gitconfig, others untouched" {
  manifest 'git.example.org 443 git yes\nmetrics.example.org 443 victoria-metrics no\ngithub.com 443 git-read no\nany.example.org 8443 any yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  launched
  arg_matches '/box-config\.[0-9]*\.[0-9]*/gitconfig:/home/dev/.gitconfig:rw$'
  [ "$(box_url git@git.example.org:o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url ssh://git.example.org/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url git+ssh://git@git.example.org/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url https://git.example.org:443/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url ssh://git@git.example.org/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url https://git.example.org/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url git@github.com:cli/cli.git)" = http://github.com/cli/cli.git ]
  [ "$(box_url https://any.example.org/x)" = http://any.example.org/x ]
  # Not a git host (victoria-metrics), and a host not in the manifest: as they were.
  [ "$(box_url https://metrics.example.org/x)" = https://metrics.example.org/x ]
  [ "$(box_url git@gitlab.com:o/r.git)" = git@gitlab.com:o/r.git ]
  # An ssh port the host config doesn't name: not rewritten.
  [ "$(box_url ssh://git@git.example.org:2222/o/r.git)" = ssh://git@git.example.org:2222/o/r.git ]
  # ...but :22, scp form with no user, and git:// are.
  [ "$(box_url ssh://git@git.example.org:22/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url git.example.org:o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url git://git.example.org/o/r.git)" = http://git.example.org/o/r.git ]
  # gh is not configured without api.github.com.
  refute arg_matches '^GH_TOKEN='
}

@test "AIRLOCK_GIT_SSH_PORTS: remotes on those ssh ports are rewritten too; a bad entry is named and skipped" {
  host_config 'AIRLOCK_GIT_SSH_PORTS="2222 x 0 65536"'
  manifest 'git.example.org 443 git yes\n'
  run _launch "$P"
  [[ "$output" == *"ignoring AIRLOCK_GIT_SSH_PORTS entry 'x'"* ]]
  [[ "$output" == *"entry '0'"* && "$output" == *"entry '65536'"* ]]
  [ "$(box_url ssh://git@git.example.org:2222/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url ssh://git@git.example.org:22/o/r.git)" = http://git.example.org/o/r.git ]   # :22 always
}

@test "the git identity stays alongside the rewrites" {
  host_config 'AIRLOCK_GIT_NAME="Box User"
AIRLOCK_GIT_EMAIL=box@example.org'
  manifest 'git.example.org 443 git yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$SNAP/gitconfig" git config --global user.email)" = box@example.org ]
  [ "$(box_url git@git.example.org:o/r)" = http://git.example.org/o/r ]
}

@test "api.github.com in the manifest: a read-only box gh config over the socket, and a placeholder token" {
  manifest 'api.github.com 443 github-api yes\n'
  run _launch "$P"
  launched
  arg_matches '/box-config\.[0-9]*\.[0-9]*/gh:/etc/airlock-box/gh:ro$'
  has_arg GH_CONFIG_DIR=/etc/airlock-box/gh
  has_arg GH_TOKEN=airlock-proxy-adds-the-credential
  grep -qx "http_unix_socket: '$S'" "$SNAP/gh/config.yml"
  grep -qx 'git_protocol: https' "$SNAP/gh/config.yml"
  [[ "$output" != *"no credential for api.github.com"* ]]
  [[ "$output" != *"look like a GitHub token"* ]]       # Claude's own token is not one
  [[ "$output" != *"rules on this proxy"* ]]            # github-api: no notice
  has_arg GH_TELEMETRY=0
  has_arg GH_NO_UPDATE_NOTIFIER=1
  # gh itself reads it that way.
  if command -v gh >/dev/null; then
    [ "$(GH_CONFIG_DIR="$SNAP/gh" gh config get http_unix_socket)" = "$S" ]
  fi
}

@test "api.github.com without a credential: gh is not set up (GitHub would refuse the placeholder), and said" {
  manifest 'api.github.com 443 github-api no\ngithub.com 443 git-read no\n'
  run _launch "$P"
  launched
  [[ "$output" == *"no credential for api.github.com, so gh is not set up"* ]]
  refute arg_matches '^GH_TOKEN='
  refute arg_matches 'airlock-box/gh'
  [ "$(box_url git@github.com:cli/cli.git)" = http://github.com/cli/cli.git ]   # git still is
}

@test "other GitHub token secrets in the box are named too" {
  manifest 'api.github.com 443 github-api yes\n'
  _launch "$P" secret set GITHUB_TOKEN real-token-value >/dev/null
  run _launch "$P"
  has_arg GH_TOKEN=airlock-proxy-adds-the-credential
  [[ "$output" == *"secret(s) GITHUB_TOKEN look like a GitHub token"* ]]
}

@test "each session has its own box config, gone when it ends; a dead session's is swept; the old shared file goes" {
  manifest 'git.example.org 443 git yes\napi.github.com 443 github-api yes\n'
  sd="$(state_dir "$P")"
  mkdir -p "$sd/box-config.999999.1" "$sd/box-config.1.1"; : > "$sd/gitconfig"
  _launch "$P" >/dev/null 2>&1 || true
  src="$(cat "$SNAP/gitconfig.src")"
  [[ "$src" == "$sd"/box-config.*/gitconfig ]]
  [ "$(dirname "$(cat "$SNAP/gh.src")")" = "$(dirname "$src")" ]
  [ ! -e "$(dirname "$src")" ]                       # removed at the session's end
  [ ! -e "$sd/box-config.999999.1" ] && [ ! -e "$sd/box-config.1.1" ] && [ ! -e "$sd/gitconfig" ]
  # The next launch writes a fresh one at another path: a running box keeps what it got.
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(cat "$SNAP/gitconfig.src")" != "$src" ]
}

@test "a GH_TOKEN secret is not overridden by the placeholder, and the launch says it is needless" {
  manifest 'api.github.com 443 github-api yes\n'
  _launch "$P" secret set GH_TOKEN real-token-value >/dev/null
  run _launch "$P"
  launched
  refute arg_matches '^GH_TOKEN='
  [[ "$output" == *"secret(s) GH_TOKEN look like a GitHub token"* ]]
}

@test "a malformed manifest is not used at all, and the box still launches" {
  local bad
  for bad in \
    'git.example.org 443 git yes\n[core]\n\tsshCommand = touch /tmp/pwned\n' \
    'git.example.org 443 git yes\n[url "http://evil.example/"]\n' \
    'Git.example.org 443 git yes\n' \
    'git.example.org 443 git yes extra\n' \
    'git.example.org 443 git yes\r\n' \
    'git.example.org\t443 git yes\n' \
    ' git.example.org 443 git yes\n' \
    'git.example.org" 443 git yes\n' \
    'git.example.org/x 443 git yes\n' \
    '-x.example.org 443 git yes\n' \
    'x..example.org 443 git yes\n' \
    'localhost 443 git yes\n' \
    '10.0.0.256 6443 kubernetes-read yes\n' \
    '010.0.0.1 6443 kubernetes-read yes\n' \
    '10.0.1 6443 kubernetes-read yes\n' \
    '10.0.0.1.5 6443 kubernetes-read yes\n' \
    'git.example.org 0443 git yes\n' \
    'git.example.org 443 git maybe\n' \
    'git.example.org 443 Git yes\n' \
    'ok.example.org 443 git yes\ngit.example.org 443\n'; do
    manifest "$bad"
    : > "$ENGINE_ARGS_FILE"
    run _launch "$P"
    [[ "$output" == *"ignoring $M: line"*"box clients not set up for the proxy"* ]] || { echo "not refused: $bad"; echo "$output"; return 1; }
    no_clients || { echo "used: $bad"; return 1; }
    refute grep -q -e ok.example.org -e evil <<< "$(gitcfg)"
  done
}

@test "a manifest that is not root's, is group- or world-writable, is a symlink, or is too big: not used" {
  manifest 'git.example.org 443 git yes\n'
  sed -i "\\# $M\$#d" "$FAKE_OWNERS"; owns 1000 "$M"
  run _launch "$P"
  [[ "$output" == *"ignoring $M: it and its directory must be root's"* ]]; no_clients

  : > "$ENGINE_ARGS_FILE"
  manifest 'git.example.org 443 git yes\n'; chmod 664 "$M"
  run _launch "$P"
  [[ "$output" == *"ignoring $M: it and its directory must be root's"* ]]; no_clients

  : > "$ENGINE_ARGS_FILE"
  manifest 'git.example.org 443 git yes\n'; chmod 646 "$M"
  run _launch "$P"
  [[ "$output" == *"ignoring $M"* ]]; no_clients

  : > "$ENGINE_ARGS_FILE"
  rm -f "$M"; printf 'git.example.org 443 git yes\n' > "$SD/real"; ln -s "$SD/real" "$M"
  run _launch "$P"
  [[ "$output" == *"ignoring $M: not a regular file"* ]]; no_clients

  : > "$ENGINE_ARGS_FILE"
  rm -f "$M"; manifest "$(printf '# %.0s' $(seq 40000))\ngit.example.org 443 git yes\n"
  run _launch "$P"
  [[ "$output" == *"ignoring $M: over 64 KiB"* ]]; no_clients
}

@test "not in the proxy posture: a manifest next to some socket is never read" {
  manifest 'git.example.org 443 git yes\napi.github.com 443 github-api yes\n'
  _launch "$P" egress minimal >/dev/null
  _launch "$P" >/dev/null 2>&1 || true
  no_clients
}

@test "a launch with hosts, then one without: the rewrites and gh config do not linger" {
  manifest 'git.example.org 443 git yes\napi.github.com 443 github-api yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  grep -q '^\[url' <<< "$(gitcfg)"
  manifest ''
  : > "$ENGINE_ARGS_FILE"
  _launch "$P" >/dev/null 2>&1 || true
  no_clients
  refute arg_matches ':/home/dev/.gitconfig:rw$'
}

@test "egress show lists the proxy's plain-HTTP hosts" {
  manifest 'git.example.org 443 git yes\nmetrics.example.org 443 victoria-metrics no\n'
  run _launch "$P" egress show
  [[ "$output" == *"plain HTTP through the proxy"* ]]
  [[ "$output" == *"git.example.org (rules git, credential yes)"* ]]
  [[ "$output" == *"metrics.example.org (rules victoria-metrics, credential no)"* ]]
  [[ "$output" != *"(rules , credential )"* ]]       # no empty entry after the last host
  manifest 'Bad.example.org 443 git yes\n'
  run _launch "$P" egress show
  [[ "$output" == *"plain HTTP through the proxy: not set up (ignoring $M: line 2 is not"* ]]
}

@test "GitHub-looking secrets are named whenever the proxy holds a credential: by key or by value, never shown" {
  manifest 'github.com 443 git-read yes\n'            # git only, no gh
  _launch "$P" secret set GH_PAT pat-value-1 >/dev/null
  _launch "$P" secret set MY_KEY ghp_abcdefghij1234567890 >/dev/null
  _launch "$P" secret set GITHUB_PERSONAL_ACCESS_TOKEN pat-value-2 >/dev/null
  _launch "$P" secret set DIGITALOCEAN_TOKEN not-github >/dev/null
  run _launch "$P"
  launched
  [[ "$output" == *"look like a GitHub token"* ]]
  [[ "$output" == *GH_PAT* && "$output" == *MY_KEY* && "$output" == *GITHUB_PERSONAL_ACCESS_TOKEN* ]]
  [[ "$output" != *DIGITALOCEAN_TOKEN* ]]
  [[ "$output" != *ghp_abc* && "$output" != *pat-value* ]]
  # No credential on the proxy: nothing to say.
  manifest 'github.com 443 git-read no\n'
  run _launch "$P"
  [[ "$output" != *"look like a GitHub token"* ]]
}

@test "gh on api.github.com with the github-issues rules: set up, with a notice that PR writes get 403" {
  manifest 'api.github.com 443 github-issues yes\n'
  run _launch "$P"
  has_arg GH_TOKEN=airlock-proxy-adds-the-credential
  [[ "$output" == *"api.github.com has the github-issues rules on this proxy"* ]]
}

@test "the manifest's directory must be root's and not group/world-writable (checked on its own)" {
  # A full launch can't reach this check (the socket rule refuses the same directory first),
  # so run the function alone, with the same stat stub.
  fn="$BATS_TEST_TMPDIR/fn.sh"
  sed -n '/^_airlock_hostname_ok() {/,/^}/p; /^_airlock_client_manifest() {/,/^}/p' "$AIRLOCK" > "$fn"
  manifest 'git.example.org 443 git yes\n'
  check() { PATH="$STUBBIN:$PATH" bash -c 'source "$1"; _airlock_client_manifest "$2" && printf "%s" "$_CLIENT_HOSTS"' _ "$fn" "$S" 2>&1; }
  [ "$(check)" = "git.example.org git yes" ]
  chmod 775 "$SD"
  [[ "$(check)" == *"it and its directory must be root's"* ]]
  chmod 757 "$SD"
  [[ "$(check)" == *"it and its directory must be root's"* ]]
  chmod 755 "$SD"
  sed -i "\\# $SD\$#d" "$FAKE_OWNERS"; owns 1000 "$SD"
  [[ "$(check)" == *"it and its directory must be root's"* ]]
}

@test "a Forgejo host (forgejo rules) with a credential: gt from the environment, and its git remotes on the ssh port" {
  host_config 'AIRLOCK_GIT_SSH_PORTS=2222'
  manifest 'git.example.org 443 forgejo yes\nmetrics.example.org 443 victoria-metrics no\n'
  run _launch "$P"
  launched
  [ "$(box_url ssh://git@git.example.org:2222/o/r.git)" = http://git.example.org/o/r.git ]
  [ "$(box_url git@git.example.org:o/r.git)" = http://git.example.org/o/r.git ]
  has_arg GITEA_CLI_HOST=http://git.example.org
  has_arg GITEA_INSTANCE_SSH_HOST=git.example.org
  has_arg GITEA_TOKEN=airlock-proxy-adds-the-credential
  [[ "$output" != *"gt is set up for"* ]]
  refute arg_matches 'airlock-box/tea'               # no config file mounted any more
  refute arg_matches 'airlock-box/gh'                # no api.github.com: no gh
}

@test "two Forgejo hosts: gt gets the first, and the launch says so" {
  manifest 'a.example.org 443 forgejo yes\nb.example.org 443 forgejo yes\n'
  run _launch "$P"
  launched
  has_arg GITEA_CLI_HOST=http://a.example.org
  refute arg_matches '^GITEA_CLI_HOST=http://b.example.org'
  [[ "$output" == *"gt is set up for a.example.org only"* ]]
  [[ "$output" == *"gt in a repo on b.example.org is not supported"* ]]
}

@test "a Forgejo host without a credential: no gt environment (said), git still rewritten" {
  manifest 'git.example.org 443 forgejo no\n'
  run _launch "$P"
  launched
  [[ "$output" == *"no credential for git.example.org, so gt is not set up"* ]]
  refute arg_matches '^GITEA_'
  [ "$(box_url git@git.example.org:o/r.git)" = http://git.example.org/o/r.git ]
}

@test "a GITEA_TOKEN secret is not overridden by gt's placeholder, and the launch says it puts a real token in the box" {
  manifest 'git.example.org 443 forgejo yes\n'
  _launch "$P" secret set GITEA_TOKEN real-token-value >/dev/null
  run _launch "$P"
  launched
  has_arg GITEA_CLI_HOST=http://git.example.org
  refute arg_matches '^GITEA_TOKEN='
  [[ "$output" == *"a GITEA_TOKEN secret is set and used instead, which puts a real token in the box"* ]]
  [[ "$output" != *"real-token-value"* ]]
}

@test "a gt host secret (GITEA_CLI_HOST, GITEA_INSTANCE_URL, GITEA_INSTANCE_SSH_HOST): gt keeps it, the launcher does not point it elsewhere, and says so everywhere" {
  manifest 'a.example.org 443 forgejo yes\nb.example.org 443 forgejo yes\n'
  for k in GITEA_CLI_HOST GITEA_INSTANCE_URL GITEA_INSTANCE_SSH_HOST; do
    _launch "$P" secret set "$k" https://other.example.org >/dev/null
    run _launch "$P"
    launched
    refute arg_matches '^GITEA_CLI_HOST='
    refute arg_matches '^GITEA_INSTANCE_SSH_HOST='
    has_arg GITEA_TOKEN=airlock-proxy-adds-the-credential
    [[ "$output" == *"so gt keeps it and is not pointed at a.example.org"* ]]
    [[ "$output" != *"gt is set up for a.example.org only"* ]]       # no contradicting warning
    md="$(box_md)"
    refute grep -qF '`gt` logged in' <<< "$md"
    grep -F -- '- **`a.example.org`**' <<< "$md" | grep -qF 'a secret points gt at another instance'
    _launch "$P" secret rm "$k" >/dev/null
  done
  # An empty one is dropped by the secrets loop, so it doesn't count here either.
  printf 'GITEA_CLI_HOST=\n' >> "$(state_dir "$P")/secrets"
  run _launch "$P"
  launched
  has_arg GITEA_CLI_HOST=http://a.example.org
  [[ "$output" != *"so gt keeps it"* ]]
}

@test "box CLAUDE.md with two Forgejo hosts: gt logged in for the first only" {
  manifest 'a.example.org 443 forgejo yes\nb.example.org 443 forgejo yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  launched
  md="$(box_md)"
  grep -F -- '- **`a.example.org`**' <<< "$md" | grep -qF '`gt` logged in.'
  grep -F -- '- **`b.example.org`**' <<< "$md" | grep -qF '`gt` not set up for it (gt takes one instance, `a.example.org`'
}

@test "a Kubernetes API server (kubernetes-read) with a credential: a read-only box kubeconfig at http://, no user or token" {
  manifest '10.0.0.10 6443 kubernetes-read yes\nmetrics.example.org 443 victoria-metrics no\n'
  run _launch "$P"
  launched
  arg_matches '/box-config\.[0-9]*\.[0-9]*/kube:/etc/airlock-box/kube:ro$'
  has_arg KUBECONFIG=/etc/airlock-box/kube/config
  grep -qx '    server: http://10.0.0.10' "$SNAP/kube/config"
  grep -qx 'current-context: 10.0.0.10' "$SNAP/kube/config"
  grep -qx '  user: {}' "$SNAP/kube/config"
  [[ "$output" != *"kubectl is not set up"* ]]
  refute arg_matches 'airlock-box/gh'
  # kubectl itself reads it that way.
  if command -v kubectl >/dev/null; then
    [ "$(kubectl --kubeconfig "$SNAP/kube/config" config view -o jsonpath='{.clusters[0].cluster.server} {.current-context}')" = "http://10.0.0.10 10.0.0.10" ]
  fi
  # Last: run replaces $output.
  run bash -c 'grep -v "^#" "$1" | grep -i -e token -e password -e client-key -e exec:' _ "$SNAP/kube/config"
  [ "$status" = 1 ] && [ -z "$output" ]
}

@test "two API servers: a context each, the first current" {
  manifest '10.0.0.10 6443 kubernetes-read yes\nkube.example.org 443 kubernetes-read yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  launched
  [ "$(grep -c '^- name: ' "$SNAP/kube/config")" = 5 ]   # two clusters, two contexts, one user
  grep -qx '    server: http://kube.example.org' "$SNAP/kube/config"
  grep -qx 'current-context: 10.0.0.10' "$SNAP/kube/config"
}

@test "an API server without a credential: no kubeconfig (said)" {
  manifest '10.0.0.10 6443 kubernetes-read no\n'
  run _launch "$P"
  launched
  [[ "$output" == *"no credential for 10.0.0.10, so kubectl is not set up"* ]]
  refute arg_matches 'airlock-box/kube'
  refute arg_matches '^KUBECONFIG='
}

@test "a KUBECONFIG secret wins over the box kubeconfig, and the launch says so" {
  manifest '10.0.0.10 6443 kubernetes-read yes\n'
  _launch "$P" secret set KUBECONFIG /home/dev/.kube-claude/config >/dev/null
  run _launch "$P"
  launched
  [[ "$output" == *"a KUBECONFIG secret is set and used instead"* ]]
  refute arg_matches 'airlock-box/kube'
  refute arg_matches '^KUBECONFIG=/etc/airlock-box'
}

# The box CLAUDE.md: the seeded conventions, plus a section on the proxy's hosts when there are any.
box_md() { cat "$(state_dir "$P")/dot-claude/CLAUDE.md"; }
seed_md() { cat "$BATS_TEST_DIRNAME/../config/box-CLAUDE.md"; }

@test "box CLAUDE.md: the manifest's hosts, how to reach each and what its rules allow, after the seeded conventions" {
  manifest 'metrics.example.org 443 victoria-metrics no\ngit.example.org 443 forgejo yes\napi.github.com 443 github-issues no\n10.0.0.10 6443 kubernetes-read yes\nx.example.org 443 newrules no\n'
  run _launch "$P"
  launched
  md="$(box_md)"
  [[ "$md" == "$(seed_md)"* ]]
  [ "$(grep -c '^## Hosts behind the egress proxy' <<< "$md")" = 1 ]
  grep -qF "plain \`http://<host>/\` URLs" <<< "$md"
  # A locked credential (airlock-envoy's 423): stop and ask the human, never retry or unlock.
  grep -qF "A **423 Locked**" <<< "$md"
  grep -qF "ask the human to unlock it on the host. Never retry, and never try to unlock from the box" <<< "$md"
  grep -qF -- "- **\`metrics.example.org\`** (rules \`victoria-metrics\`, no credential): Prometheus-style" <<< "$md"
  grep -qF "curl 'http://metrics.example.org/api/v1/query?query=up'" <<< "$md"
  grep -qF -- "- **\`git.example.org\`** (rules \`forgejo\`, the proxy adds the credential): Forgejo as the proxy's bot account: git fetch and push (remotes rewritten), \`gt\` logged in. API" <<< "$md"
  grep -qF "\`gh\` is set up, no token needed (not set up here: the proxy holds no credential for it). Reads" <<< "$md"
  grep -qF -- "- **\`10.0.0.10\`** (rules \`kubernetes-read\`, the proxy adds the credential): \`kubectl\` is set up read-only, KUBECONFIG is set: get" <<< "$md"
  grep -qF "rules the launcher doesn't know" <<< "$md"
  # Repo scoping: what a 403 means on git and GitHub hosts, and REST through gh api for GitHub.
  grep -qF "gt\` logged in. API" <<< "$md"
  grep -qF "the web UI. It may be scoped to some repos: a 403 for another repo is that scope" <<< "$md"
  grep -qF "deletes. It may be scoped to some repos" <<< "$md"
  grep -qF "If \`/graphql\` gets 403" <<< "$md"
  grep -qF "\`gh api repos/<owner>/<repo>/pulls -f title=... -f head=<branch> -f base=main\` (create)" <<< "$md"
  grep -qF "\`git fetch origin pull/<n>/head\`" <<< "$md"
  [ "$(grep -c 'If `/graphql` gets 403' <<< "$md")" = 1 ]
  ! grep -q 'metrics.example.org.*scoped to some repos' <<< "$md"
  [ "$(grep -c '^- \*\*`' <<< "$md")" = 5 ]
}

@test "box CLAUDE.md: no manifest, a rejected one, or not the proxy posture: exactly the seeded file" {
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(box_md)" = "$(seed_md)" ]
  manifest 'Bad.example.org 443 git yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(box_md)" = "$(seed_md)" ]
  manifest 'git.example.org 443 git yes\n'
  _launch "$P" egress minimal >/dev/null
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(box_md)" = "$(seed_md)" ]
}

@test "box CLAUDE.md: a launch with hosts, then one without: the section does not linger" {
  manifest 'git.example.org 443 git yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  grep -q '^## Hosts behind the egress proxy' <<< "$(box_md)"
  manifest ''
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(box_md)" = "$(seed_md)" ]
}

@test "box CLAUDE.md with the proxy's hosts and web research: rule, seeded conventions, hosts, how to ask" {
  # the queue's lib/ (root's) and this account's own requests/ and answers/ under its box/<account>
  # (root's, closed to others)
  Q="$BATS_TEST_TMPDIR/srv/q"; B="$Q/box/$(id -un)"; mkdir -p "$B/requests" "$B/answers" "$Q/lib"
  chmod 755 "$BATS_TEST_TMPDIR/srv" "$Q" "$Q/box" "$Q/lib"; chmod 750 "$B"; chmod 700 "$B/requests" "$B/answers"
  rootdirs "$Q/lib"; owns 0 "$Q/box"; owns 0 "$B"
  # the queue's parents as /srv's would be: root's and closed (the tmpdir's are open)
  d="$(dirname "$Q")"
  while :; do printf '755 %s\n' "$d" >> "$FAKE_OWNERS.modes"; [ "$d" = / ] && break; d="$(dirname "$d")"; done
  printf '# RULE-TOP\n' > "$Q/lib/web-research-rule.md"; printf '\n## HOW-TO-ASK\n' > "$Q/lib/web-research.md"
  chmod 644 "$Q/lib/"*.md; owns 0 "$Q/lib/web-research-rule.md"; owns 0 "$Q/lib/web-research.md"
  host_config "AIRLOCK_EXTRA_MOUNTS=\"$B/requests:rw $B/answers:ro $Q/lib:ro\""
  manifest 'git.example.org 443 git yes\n'
  _launch "$P" >/dev/null 2>&1 || true
  md="$(box_md)"
  [[ "$md" == "# RULE-TOP"$'\n\n'"$(seed_md)"* ]]
  [[ "$md" == *"## HOW-TO-ASK" ]]
  h="$(grep -n '^## Hosts behind the egress proxy' <<< "$md" | cut -d: -f1)"
  w="$(grep -n '^## HOW-TO-ASK' <<< "$md" | cut -d: -f1)"
  [ -n "$h" ] && [ "$h" -lt "$w" ]
  # another posture: no hosts section, the web parts stay
  _launch "$P" egress minimal >/dev/null
  _launch "$P" >/dev/null 2>&1 || true
  [ "$(box_md)" = "$(printf '# RULE-TOP\n\n'; seed_md; printf '\n## HOW-TO-ASK')" ]
}
