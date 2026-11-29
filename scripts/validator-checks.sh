#!/usr/bin/env bash
#
# Runs INSIDE the box, behind the raised firewall, as the unprivileged dev user.
# Launched by scripts/image-smoke.sh -- see that file for the why.
#
# Every validator is checked in BOTH directions. Asserting only that a good
# fixture passes is the trap this whole file exists to avoid: a tool that has
# silently degraded to a no-op passes the good fixture too. The bad fixture is
# the real test, so each tool must also REJECT input it is supposed to reject.
set -uo pipefail

FIXTURES="${1:-/fixtures}"
fail=0
ran=0

pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; ran=$((ran + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=1; ran=$((ran + 1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

# expect_ok <label> <cmd...>   : the command must succeed
expect_ok() {
  local label="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then
    pass "$label"
  else
    bad "$label (exit $?) -- a VALID fixture was rejected"
    printf '%s\n' "$out" | sed 's/^/        /'
  fi
}

# expect_fail <label> <cmd...> : the command must FAIL (this is the no-op detector)
#
# 127 is treated as a FAILURE of the check, not a pass. An absent tool "fails" every
# known-bad fixture for the wrong reason, so without this an uninstalled validator
# reports ok on every negative check it has -- the assertion that cannot fail.
expect_fail() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then
    bad "$label -- the tool ACCEPTED a known-bad fixture (no-op or degraded)"
    printf '%s\n' "$out" | sed 's/^/        /'
  elif [ "$rc" -eq 127 ]; then
    bad "$label -- the tool is NOT INSTALLED (exit 127); a missing tool must not read as a pass"
  else
    pass "$label"
  fi
}

# Work on a writable copy: the fixtures are mounted read-only, and some linters
# want to write a cache next to the files they read.
work="$(mktemp -d)"
cp -r "$FIXTURES"/. "$work"/
cd "$work" || exit 1

hdr "promtool (Prometheus config + rules)"
expect_ok   "check config accepts a valid scrape config"  promtool check config prometheus/good.prometheus.yml
expect_fail "check config rejects a bad duration"         promtool check config prometheus/bad.prometheus.yml
expect_ok   "check rules accepts valid alerting rules"    promtool check rules prometheus/good.rules.yml
expect_fail "check rules rejects invalid PromQL"          promtool check rules prometheus/bad.rules.yml

hdr "terraform fmt (HCL syntax + formatting)"
expect_ok   "fmt -check accepts formatted HCL"            terraform fmt -check -recursive terraform/good
expect_fail "fmt -check rejects misformatted HCL"         terraform fmt -check terraform/bad-fmt.tf

hdr "tflint (bundled terraform ruleset, no plugin download)"
expect_ok   "accepts a clean module"                      tflint --chdir=terraform/good
expect_fail "flags unused declarations / deprecated interpolation" tflint --chdir=terraform/bad-lint

hdr "vector validate --no-environment"
expect_ok   "accepts a valid topology"                    vector validate --no-environment vector/good.yaml
expect_fail "rejects an unknown sink field"               vector validate --no-environment vector/bad.yaml

hdr "otelcol-contrib validate (Collector config load + component Validate, offline)"
expect_ok   "accepts a valid pipeline"                    otelcol-contrib validate --config=otelcol/good.yaml
expect_fail "rejects an unknown processor field"          otelcol-contrib validate --config=otelcol/bad.yaml

hdr "envoy --mode validate (Envoy config schema, offline)"
expect_ok   "accepts a valid static config"               envoy --mode validate -c envoy/good.yaml
expect_fail "rejects an unknown route field"              envoy --mode validate -c envoy/bad.yaml

hdr "luajit (Lua for Envoy's Lua filter, run outside it)"
expect_ok   "runs a valid chunk"                          luajit lua/good.lua
expect_fail "refuses a syntax error"                      luajit lua/bad.lua

hdr "acl (setfacl, getfacl on PATH)"
expect_ok   "setfacl runs"                                setfacl --version
expect_ok   "getfacl runs"                                getfacl --version

hdr "alloy fmt / validate (Alloy syntax + component schema)"
expect_ok   "fmt -t accepts formatted config"             alloy fmt -t alloy/good.alloy
expect_fail "fmt -t rejects misformatted config"          alloy fmt -t alloy/bad-fmt.alloy
expect_ok   "validate accepts a valid component graph"    alloy validate alloy/good.alloy
expect_fail "validate rejects an unknown attribute"       alloy validate alloy/bad.alloy

hdr "ansible-lint (offline, ANSIBLE_LINT_NODEPS=1)"
expect_ok   "accepts a clean play"                        ansible-lint --offline ansible/good.yml
expect_fail "flags an unnamed, non-FQCN task"             ansible-lint --offline ansible/bad.yml

# ansible.windows is baked in (image/dev/Dockerfile). Module names are checked by
# syntax-check: ansible-lint only WARNS on a module it cannot resolve and still passes,
# so it cannot be the name check. The good fixture is also the presence check: without
# the collection, syntax-check rejects every win_* task, valid or not. Module ARGUMENTS
# are not checked by anything offline: ansible-lint's args rule skips PowerShell modules.
# ansible-doc and ansible-lint both exit 0 on a module they cannot find, so those two
# checks assert on the output instead of the exit status.
hdr "ansible.windows collection (offline)"
# Invoked indirectly through expect_ok, which shellcheck cannot follow.
# shellcheck disable=SC2317,SC2329
{
unresolved() { local out; out="$(ansible-playbook --syntax-check "$1" 2>&1)"; grep -q "couldn't resolve module/action '$2'" <<<"$out" || { printf '%s\n' "$out"; return 1; }; }
doc_options() { ansible-doc -j "$1" | python3 -I -c 'import json, sys; sys.exit("path" not in json.load(sys.stdin)[sys.argv[1]]["doc"]["options"])' "$1"; }
lint_resolves() {
  local out rc=0; out="$(ansible-lint --offline "$1" 2>&1)" || rc=1
  grep -q 'Unable to load module' <<<"$out" && rc=1
  [ "$rc" -eq 0 ] || printf '%s\n' "$out"
  return "$rc"
}
}
expect_ok   "syntax-check resolves ansible.windows modules"     ansible-playbook --syntax-check ansible/windows-good.yml
expect_ok   "syntax-check rejects an unknown win_* module"      unresolved ansible/windows-bad-module.yml ansible.windows.win_doesnotexist
expect_ok   "ansible-doc reads win_file's options"              doc_options ansible.windows.win_file
expect_ok   "ansible-lint resolves and passes a Windows play"   lint_resolves ansible/windows-good.yml

# PSScriptAnalyzer reports findings as OBJECTS and still exits 0, so exit status
# is meaningless here -- assert on the finding count instead.
hdr "PSScriptAnalyzer"
pssa() { pwsh -NoProfile -NonInteractive -Command "@(Invoke-ScriptAnalyzer -Path '$1').Count"; }
if n="$(pssa powershell/good.ps1 2>&1)" && [ "$n" = "0" ]; then
  pass "clean script yields 0 findings"
else
  bad "clean script yielded '$n' (expected 0)"
fi
if n="$(pssa powershell/bad.ps1 2>&1)" && [ "${n:-0}" -gt 0 ] 2>/dev/null; then
  pass "aliased/unused-variable script yields $n findings"
else
  bad "known-bad script yielded '$n' findings (expected > 0) -- rules not loaded?"
fi

hdr "shellcheck (shell lint)"
expect_ok   "accepts a clean script"                shellcheck shell/good.sh
expect_fail "rejects an unquoted expansion"         shellcheck shell/bad.sh

# bats is checked against a suite that MUST fail. A runner reporting a failing suite
# as green would make every other green result in this repo worthless.
hdr "bats (shell test runner)"
expect_ok   "a passing suite passes"                bats bats/good.bats
expect_fail "a FAILING suite is reported as failed" bats bats/bad.bats

# Image conversion backs `airlock paste`: WSLg offers BMP only, and the Claude API
# takes PNG/JPEG/GIF/WebP. Exit status alone is not enough -- a converter that exits
# 0 having written garbage is exactly the failure that matters -- so each check also
# asserts the PNG magic bytes of what was actually produced.
hdr "image conversion (BMP -> PNG, for airlock paste)"
# Asserting the OUTPUT's magic bytes, not just the exit status: a converter that
# exits 0 having written garbage is the failure mode that matters here.
# Invoked indirectly through expect_ok/expect_fail's "$@", which shellcheck cannot
# see (SC2317 up to 0.10, SC2329 from 0.11). pil_* return 127 when Pillow is absent
# so expect_fail's not-installed guard fires:
# a bare ImportError is exit 1, indistinguishable from a correct rejection.
# shellcheck disable=SC2317,SC2329
{
png_magic()     { [ "$(head -c4 "$1" | od -An -tx1 | tr -d ' \n')" = "89504e47" ]; }
magick_to_png() { magick "$1" png:"$2" && png_magic "$2"; }
have_pil()      { python3 -c 'import PIL' 2>/dev/null; }
pil_to_png()    { have_pil || return 127
                  python3 -c 'import sys
from PIL import Image
Image.open(sys.argv[1]).save(sys.argv[2], "PNG")' "$1" "$2" && png_magic "$2"; }
pil_open()      { have_pil || return 127
                  python3 -c 'import sys
from PIL import Image
Image.open(sys.argv[1])' "$1"; }
}

expect_ok   "ImageMagick produces a real PNG"  magick_to_png image/sample.bmp out-magick.png
expect_fail "ImageMagick rejects a non-image"  magick_to_png image/not-an-image.bmp out-bad.png
# Pillow's absence is an ImportError (exit 1), not 127, so expect_fail's guard cannot
# see it -- assert the module is importable explicitly.
expect_ok   "Pillow is importable"             python3 -c 'import PIL'
expect_ok   "Pillow produces a real PNG"       pil_to_png image/sample.bmp out-pil.png
expect_fail "Pillow rejects a non-image"       pil_open image/not-an-image.bmp

# Distro Python modules baked in so ad-hoc scripts work with minimal egress. Each check
# exercises the compiled part, not just the package wrapper: the cryptography OpenSSL
# binding and openpyxl's lxml, which it loads lazily.
hdr "distro python modules (no PyPI needed)"
expect_ok   "cryptography binding loads"       python3 -c 'from cryptography.hazmat.primitives.asymmetric import rsa; rsa.generate_private_key(public_exponent=65537, key_size=2048)'
expect_ok   "requests imports"                 python3 -c 'import requests'
expect_ok   "openpyxl builds a workbook"       python3 -c 'import lxml.etree, openpyxl; openpyxl.Workbook()'
expect_ok   "jinja2 renders a template"        python3 -c 'import jinja2, sys; sys.exit(jinja2.Template("{{ x }}").render(x="ok") != "ok")'

# pytest is the distro's; uv is the pinned upstream binary. uv must build a venv on the
# image's Python offline, and must refuse (fast, not hang on the firewall) a Python it
# would have to download: UV_PYTHON_DOWNLOADS=never.
# shellcheck disable=SC2317,SC2329
uv_venv_offline() { command -v uv >/dev/null || return 127
                    local t rc; t="$(mktemp -d)" || return 1
                    UV_CACHE_DIR="$t/cache" uv venv --offline -q "$t/v" \
                      && "$t/v/bin/python" -c 'import sys; sys.exit(sys.version_info[:2] != (3, 13))'
                    rc=$?; rm -rf "$t"; return "$rc"; }
# The firewall rejects fast, so "downloads disabled" and "tried to download, the network
# said no" both just fail: the check also requires that uv never tried (no download or
# network error, no URL in its output), so removing UV_PYTHON_DOWNLOADS=never fails it.
# shellcheck disable=SC2317,SC2329
uv_no_python_download() { command -v uv >/dev/null || return 127
                          local t out rc; t="$(mktemp -d)" || return 1
                          out="$(UV_CACHE_DIR="$t/cache" timeout 20 uv venv -q --python 3.10 "$t/v" 2>&1)"
                          rc=$?; rm -rf "$t"
                          if [ "$rc" -eq 124 ]; then echo "uv hung on the network"; return 0; fi
                          # only what an attempt prints (uv's own refusal may mention downloads)
                          if grep -qiE 'failed to download|error sending request|dns error|tcp connect|connection (refused|reset)|unreachable|timed out|https?://' <<<"$out"; then
                            echo "uv tried to download a python: $out"; return 0
                          fi
                          return "$rc"; }
# shellcheck disable=SC2317,SC2329
pytest_bad_is_a_test_failure() { python3 -m pytest -q -p no:cacheprovider python/test_bad.py >/dev/null 2>&1
                                 [ "$?" -ne 1 ]; }   # 1 = a test failed; 2-5 are usage/collection errors
hdr "python test tooling (pytest, mypy, Hypothesis, uv)"
expect_ok   "pytest passes a passing test"     python3 -m pytest -q -p no:cacheprovider python/test_good.py
expect_fail "pytest fails a failing test (exit 1, not a usage error)" pytest_bad_is_a_test_failure
# mypy and Hypothesis are the distro's too. mypy must reject a real type error (exit 1),
# not just run; its cache goes nowhere. Hypothesis must find a counterexample to a false
# property, through pytest as a project would run it (its example database is off in the
# fixtures).
# shellcheck disable=SC2317,SC2329
mypy_bad_is_a_type_error() { mypy --cache-dir=/dev/null python/typed_bad.py >/dev/null 2>&1
                             [ "$?" -ne 1 ]; }   # 1 = type errors found; 2 = a usage or crash
# shellcheck disable=SC2317,SC2329
hypothesis_bad_is_a_test_failure() { python3 -m pytest -q -p no:cacheprovider python/test_hypothesis_bad.py >/dev/null 2>&1
                                     [ "$?" -ne 1 ]; }
expect_ok   "mypy accepts well-typed code"     mypy --cache-dir=/dev/null python/typed_good.py
expect_fail "mypy rejects a type error (exit 1)" mypy_bad_is_a_type_error
expect_ok   "Hypothesis passes a true property" python3 -m pytest -q -p no:cacheprovider python/test_hypothesis_good.py
expect_fail "Hypothesis finds a counterexample to a false one" hypothesis_bad_is_a_test_failure
expect_ok   "uv runs"                          uv --version
expect_ok   "uvx runs"                         uvx --version
expect_ok   "UV_PYTHON_DOWNLOADS is never"     test "${UV_PYTHON_DOWNLOADS:-}" = never
expect_ok   "uv builds a venv offline on the image's python" uv_venv_offline
expect_fail "uv refuses a python it would download (UV_PYTHON_DOWNLOADS=never)" uv_no_python_download

# The infra clients' offline halves (image/dev/Dockerfile, "Infra clients"). Each client
# is otherwise only useful against an endpoint a project grants, so these are the parts
# that must work at minimal egress - and, like the validators, must reject bad input.
hdr "infra clients, offline halves (kubectl, helm, sops)"
expect_ok   "kubectl kustomize builds a valid overlay"      kubectl kustomize kustomize/good
expect_fail "kubectl kustomize rejects a missing resource"  kubectl kustomize kustomize/bad
expect_ok   "helm lint accepts a valid chart"               helm lint helm/good
expect_fail "helm lint rejects a broken template"           helm lint helm/bad
expect_ok   "helm template renders a valid chart"           helm template helm/good
expect_fail "helm template rejects a broken template"       helm template helm/bad
# filestatus exits 0 for plaintext too; the verdict is in its JSON. Invoked through "$@".
# shellcheck disable=SC2317,SC2329
# 127 when sops is absent, so the negative check cannot pass for the wrong reason.
sops_status() { command -v sops >/dev/null || return 127
                [ "$(sops filestatus "$1")" = "{\"encrypted\":$2}" ]; }
expect_ok   "sops filestatus reports an encrypted file"     sops_status sops/encrypted.yaml true
expect_ok   "sops filestatus reports a plaintext file"      sops_status sops/plain.yaml false
expect_fail "sops filestatus does not call plaintext encrypted" sops_status sops/plain.yaml true
# No offline mode to exercise: these only prove the binaries are present and run.
expect_ok   "gt runs"                                       gt --version
expect_ok   "fj runs"                                       fj version
expect_ok   "drill runs"                                    drill -v

# Developer tools: dev's, not the base's (image/Dockerfile keeps them out). A local round
# trip, no remote. Invoked through "$@"; 127 when git is absent, as for sops above.
# shellcheck disable=SC2317,SC2329
git_roundtrip() { command -v git >/dev/null || return 127
                  local r; r="$(mktemp -d)"
                  git -C "$r" init -q \
                    && git -C "$r" -c user.name=smoke -c user.email=smoke@example.invalid commit -q --allow-empty -m smoke \
                    && [ "$(git -C "$r" rev-list --count HEAD)" = 1 ]; }
# Same for rsync: a local tree copy, checked byte for byte.
# shellcheck disable=SC2317,SC2329
rsync_roundtrip() { command -v rsync >/dev/null || return 127
                    local t rc; t="$(mktemp -d)" || return 1
                    mkdir -p "$t/src/sub" && printf 'x\n' > "$t/src/sub/f" \
                      && rsync -a "$t/src/" "$t/dst/" && cmp -s "$t/src/sub/f" "$t/dst/sub/f"
                    rc=$?; rm -rf "$t"; return "$rc"; }
hdr "developer tools (git, rg, gh, make, rsync)"
expect_ok   "git commits in a fresh repo"                   git_roundtrip
expect_ok   "rg finds a pattern"                            rg -q -F 'printf' shell/good.sh
expect_fail "rg reports no match"                           rg -q -F 'no-such-string-in-this-file' shell/good.sh
expect_ok   "gh runs"                                       gh --version
expect_ok   "make runs"                                     make --version
expect_ok   "rsync copies a tree"                           rsync_roundtrip

hdr "runtimes (node, pwsh)"
expect_ok   "node runs a script"                            node node/good.js
expect_fail "node --check rejects a syntax error"           node --check node/bad.js
expect_ok   "npm runs"                                      npm --version
expect_ok   "pwsh runs a script"                            pwsh -NoProfile -NonInteractive -File powershell/good.ps1
expect_fail "pwsh rejects a parse error"                    pwsh -NoProfile -NonInteractive -File powershell/parse-error.ps1

# Go: a stdlib-only module must build, test, fuzz and vet at minimal egress. The go.mod
# asking for a newer Go is the GOTOOLCHAIN=local check. A plain expect_fail could not
# catch a regression there: with GOTOOLCHAIN=auto the blocked download fails too. So the
# build must fail with go's own refusal, which names GOTOOLCHAIN=local (the timeout stops
# a download attempt hanging against the firewall).
# shellcheck disable=SC2317,SC2329
go_toolchain_local() { command -v go >/dev/null || return 127
                       local out; ! out="$(timeout 20 go build -C go/newer . 2>&1)" \
                         && grep -qF 'GOTOOLCHAIN=local' <<<"$out"; }
hdr "go (test, fuzz, vet, GOTOOLCHAIN=local)"
expect_ok   "go test passes a stdlib-only module"           go test -C go/good ./...
expect_ok   "go test -fuzz runs a fuzz target"              go test -C go/good -run '^$' -fuzz '^FuzzAdd$' -fuzztime 3s .
expect_ok   "go vet accepts a clean module"                 go vet -C go/good ./...
expect_fail "go vet rejects a bad Printf verb"              go vet -C go/bad-vet .
expect_ok   "a go.mod newer than the toolchain is refused, no download" go_toolchain_local

# airlock-pg-start is this repo's own script, so it gets a real round trip: start the
# cluster over loopback (behind the raised firewall) and run a query through it.
hdr "PostgreSQL (airlock-pg-start)"
expect_ok   "airlock-pg-start brings a server up"           airlock-pg-start
expect_ok   "psql runs a query over 127.0.0.1"              psql -h 127.0.0.1 -U postgres -tAc 'select 1'
expect_fail "psql reports a failing query"                  psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -tAc 'select no_such_column'

# The scope claim in image/dev/Dockerfile cuts both ways: the network-dependent
# commands must NOT quietly appear to work. The firewall DROPs (does not reject),
# so these hang rather than fail fast -- hence the timeout, which is also why
# ANSIBLE_LINT_NODEPS is set in the image rather than left to each project.
hdr "out-of-scope commands do not succeed offline"
expect_fail "terraform init cannot reach the provider registry" \
  timeout 20 terraform init -backend=false -input=false terraform/good

hdr ""
if [ "$fail" -eq 0 ]; then
  printf '\033[32mall %d validator checks passed\033[0m -- offline, at minimal egress.\n' "$ran"
else
  printf '\033[31mvalidator checks failed\033[0m -- see above.\n'
fi
exit "$fail"
