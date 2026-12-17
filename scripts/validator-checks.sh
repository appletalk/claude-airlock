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
skipped=0

# The sections run in parallel: this script starts AIRLOCK_VALIDATOR_JOBS copies of itself
# (default: the CPU count, at most 8; 1 runs them one at a time), each running every Nth
# section and writing each section's output to its own file. Then it prints the sections in
# their order and sums the counts, so the output reads as one serial run. The checks are the
# same; only what runs at the same time changes. Every copy must see the same list of
# sections and report back, and every section must have its output, or the run fails.
SHARD="${AIRLOCK_VALIDATOR_SHARD:-}"   # i/N in a copy; empty in the driver
if [ -z "$SHARD" ]; then
  jobs="${AIRLOCK_VALIDATOR_JOBS:-}"
  if ! [[ "$jobs" =~ ^[1-9][0-9]?$ ]]; then
    [ -z "$jobs" ] || echo "validator-checks: AIRLOCK_VALIDATOR_JOBS=$jobs is not 1-99; using the CPU count" >&2
    jobs="$(nproc 2>/dev/null || echo 1)"; [[ "$jobs" =~ ^[0-9]+$ ]] || jobs=1
    [ "$jobs" -le 8 ] || jobs=8; [ "$jobs" -ge 1 ] || jobs=1
  fi
  out="$(mktemp -d)" || { echo "validator-checks: no temporary directory" >&2; exit 1; }
  trap 'rm -rf -- "$out"' EXIT
  pids=()
  for ((i = 0; i < jobs; i++)); do
    AIRLOCK_VALIDATOR_SHARD="$i/$jobs" AIRLOCK_VALIDATOR_OUT="$out" bash "${BASH_SOURCE[0]}" "$FIXTURES" &
    pids+=("$!")
  done
  bad_copy=0
  for ((i = 0; i < jobs; i++)); do
    wait "${pids[$i]}"; rc=$?
    [ "$rc" -le 1 ] || { echo "validator-checks: copy $i/$jobs ended with exit $rc" >&2; bad_copy=1; }
  done
  for f in "$out"/pre.* "$out"/stray.*; do
    [ -s "$f" ] || continue
    case "$f" in */pre.*) w="before its first section" ;; *) w="outside its own sections (code a section doesn't gate)" ;; esac
    echo "validator-checks: copy ${f##*.} said, $w:" >&2; sed 's/^/  /' "$f" >&2; bad_copy=1
  done
  secs=""
  for ((i = 0; i < jobs; i++)); do
    if ! read -r n r k fl 2>/dev/null < "$out/summary.$i" || ! [[ "$n$r$k$fl" =~ ^[0-9]+$ ]]; then
      echo "validator-checks: copy $i/$jobs did not report back" >&2; bad_copy=1; continue
    fi
    [ -z "$secs" ] || [ "$secs" = "$n" ] || { echo "validator-checks: the copies saw different sections ($secs, $n)" >&2; bad_copy=1; }
    secs=$n; ran=$((ran + r)); skipped=$((skipped + k)); [ "$fl" = 0 ] || fail=1
  done
  for ((j = 1; j <= ${secs:-0}; j++)); do
    f="$out/$(printf 'sec.%04d' "$j")"
    if [ -f "$f" ]; then cat "$f"; else echo "validator-checks: section $j has no output" >&2; bad_copy=1; fi
  done
  [ "$bad_copy" = 0 ] && [ -n "$secs" ] || fail=1
  printf '\n'
  if [ "$fail" -eq 0 ]; then
    printf '\033[32mall %d validator checks passed\033[0m -- offline, at minimal egress (%d sections skipped: groups not in this image; %d at a time).\n' "$ran" "$skipped" "$jobs"
  else
    printf '\033[31mvalidator checks failed\033[0m -- see above (%d checks, %d sections skipped; %d at a time).\n' "$ran" "$skipped" "$jobs"
  fi
  exit "$fail"
fi
[[ "$SHARD" =~ ^([0-9]+)/([1-9][0-9]?)$ ]] && [ "${BASH_REMATCH[1]}" -lt "${BASH_REMATCH[2]}" ] \
  || { echo "validator-checks: bad AIRLOCK_VALIDATOR_SHARD $SHARD" >&2; exit 2; }
SHARD_I=${BASH_REMATCH[1]} SHARD_N=${BASH_REMATCH[2]}
OUT="${AIRLOCK_VALIDATOR_OUT:?}"
exec >"$OUT/pre.$SHARD_I" 2>&1
sec=0

# Optional groups (image/dev/groups): what this image was built with, one name per line.
# A section of a group that was not built is skipped and SAYS so; the "groups" section
# below checks the record against the image both ways, so a skip cannot hide a group that
# is missing although listed, or present although not.
# (Overridable only so the script itself can be tested outside an image.)
GROUPS_FILE="${AIRLOCK_GROUPS_FILE:-/etc/airlock/groups}"
CATALOG="${AIRLOCK_GROUPS_CATALOG:-/usr/share/claude-airlock/groups}"
in_group() { grep -qxF -- "$1" "$GROUPS_FILE" 2>/dev/null; }
on=1
pass() { [ "$on" = 1 ] || return 0; printf '  \033[32mok\033[0m    %s\n' "$1"; ran=$((ran + 1)); }
bad()  { [ "$on" = 1 ] || return 0; printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=1; ran=$((ran + 1)); }
# hdr <title> [group]: start a section; with a group that is not built, its checks are skipped.
# Every copy counts every section; it runs only its own (every SHARD_N-th), each into its own
# file. In the others its checks do nothing (on=0); anything else that prints there is code no
# section gates (it would run in every copy), and the driver fails the run on it.
hdr()  { sec=$((sec + 1))
         if [ $(((sec - 1) % SHARD_N)) -ne "$SHARD_I" ]; then exec >>"$OUT/stray.$SHARD_I" 2>&1; on=0; return 0; fi
         exec >"$OUT/$(printf 'sec.%04d' "$sec")" 2>&1
         printf '\n\033[1m%s\033[0m\n' "$1"; on=1
         if [ -n "${2:-}" ] && ! in_group "$2"; then
           on=0; skipped=$((skipped + 1)); printf '  skipped: group %s is not in this image\n' "$2"
         fi; }

# expect_ok <label> <cmd...>   : the command must succeed
expect_ok() {
  [ "$on" = 1 ] || return 0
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
  [ "$on" = 1 ] || return 0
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
trap 'rm -rf -- "$work"' EXIT
cp -R "$FIXTURES"/. "$work"/
cd "$work" || exit 1

# The record of what was built must match the image, both ways: a listed group's probe
# exists, an unlisted one's does not (otherwise a skip above could hide a lie), and every
# listed name is in the catalog.
# shellcheck disable=SC2317,SC2329
probe_present() { case "$1" in /*) [ -e "$1" ] ;; *) command -v "$1" >/dev/null ;; esac; }
# shellcheck disable=SC2317,SC2329
groups_match_image() { local g p bad=0
                       [ -r "$GROUPS_FILE" ] && [ -r "$CATALOG" ] || { echo "no $GROUPS_FILE or $CATALOG"; return 1; }
                       while read -r g; do
                         awk -v g="$g" '!/^#/ && $1 == g { f = 1 } END { exit !f }' "$CATALOG" || { echo "listed but not in the catalog: $g"; bad=1; }
                       done < "$GROUPS_FILE"
                       while read -r g p _; do
                         case "$g" in ''|'#'*) continue ;; esac
                         if in_group "$g"; then probe_present "$p" || { echo "$g is listed, but $p is missing"; bad=1; }
                         else ! probe_present "$p" || { echo "$g is not listed, but $p is present"; bad=1; }; fi
                       done < "$CATALOG"
                       return "$bad"; }
hdr "groups (what this image was built with: $(paste -sd' ' "$GROUPS_FILE" 2>/dev/null))"
expect_ok   "the record matches the image, both ways"   groups_match_image

hdr "promtool (Prometheus config + rules)" observability
expect_ok   "check config accepts a valid scrape config"  promtool check config prometheus/good.prometheus.yml
expect_fail "check config rejects a bad duration"         promtool check config prometheus/bad.prometheus.yml
expect_ok   "check rules accepts valid alerting rules"    promtool check rules prometheus/good.rules.yml
expect_fail "check rules rejects invalid PromQL"          promtool check rules prometheus/bad.rules.yml

hdr "terraform fmt (HCL syntax + formatting)" terraform
expect_ok   "fmt -check accepts formatted HCL"            terraform fmt -check -recursive terraform/good
expect_fail "fmt -check rejects misformatted HCL"         terraform fmt -check terraform/bad-fmt.tf

hdr "tflint (bundled terraform ruleset, no plugin download)" terraform
expect_ok   "accepts a clean module"                      tflint --chdir=terraform/good
expect_fail "flags unused declarations / deprecated interpolation" tflint --chdir=terraform/bad-lint

hdr "vector validate --no-environment" observability
expect_ok   "accepts a valid topology"                    vector validate --no-environment vector/good.yaml
expect_fail "rejects an unknown sink field"               vector validate --no-environment vector/bad.yaml

# vmalert checks MetricsQL, which promtool cannot (the good rule uses a MetricsQL-only
# function); vmalert-tool runs rule unit tests like promtool test rules; amtool checks an
# Alertmanager config.
# The failing test must fail on its assertion, not because its rules did not load (a wrong
# rule_files path also exits 1): a load error returns 0 here, which expect_fail reports.
# shellcheck disable=SC2317,SC2329
vmalert_test_fails() { command -v vmalert-tool >/dev/null || return 127
                       local out rc; out="$(vmalert-tool unittest --files="$1" 2>&1)"; rc=$?
                       if grep -qiE 'found no rule group|no such file|cannot (read|parse|load)' <<<"$out"; then
                         echo "the rules did not load: $out"; return 0
                       fi
                       return "$rc"; }
hdr "vmalert -dryRun, vmalert-tool unittest, amtool check-config" observability
expect_ok   "vmalert -dryRun accepts MetricsQL rules"     vmalert -dryRun -rule=vmalert/good.rules.yml
expect_fail "vmalert -dryRun rejects a broken expression" vmalert -dryRun -rule=vmalert/bad.rules.yml
expect_ok   "vmalert-tool passes a passing rule test"     vmalert-tool unittest --files=vmalert/good.test.yml
expect_fail "vmalert-tool fails a failing rule test"      vmalert_test_fails vmalert/bad.test.yml
expect_ok   "amtool accepts a valid config"               amtool check-config alertmanager/good.yml
expect_fail "amtool rejects an undefined receiver"        amtool check-config alertmanager/bad.yml

hdr "otelcol-contrib validate (Collector config load + component Validate, offline)" otelcol
expect_ok   "accepts a valid pipeline"                    otelcol-contrib validate --config=otelcol/good.yaml
expect_fail "rejects an unknown processor field"          otelcol-contrib validate --config=otelcol/bad.yaml

hdr "envoy --mode validate (Envoy config schema, offline)" envoy
expect_ok   "accepts a valid static config"               envoy --mode validate -c envoy/good.yaml
expect_fail "rejects an unknown route field"              envoy --mode validate -c envoy/bad.yaml

hdr "luajit (Lua for Envoy's Lua filter, run outside it)" envoy
expect_ok   "runs a valid chunk"                          luajit lua/good.lua
expect_fail "refuses a syntax error"                      luajit lua/bad.lua

hdr "acl (setfacl, getfacl on PATH)"
expect_ok   "setfacl runs"                                setfacl --version
expect_ok   "getfacl runs"                                getfacl --version

hdr "alloy fmt / validate (Alloy syntax + component schema)" alloy
expect_ok   "fmt -t accepts formatted config"             alloy fmt -t alloy/good.alloy
expect_fail "fmt -t rejects misformatted config"          alloy fmt -t alloy/bad-fmt.alloy
expect_ok   "validate accepts a valid component graph"    alloy validate alloy/good.alloy
expect_fail "validate rejects an unknown attribute"       alloy validate alloy/bad.alloy

hdr "ansible-lint (offline, ANSIBLE_LINT_NODEPS=1)" ansible
expect_ok   "accepts a clean play"                        ansible-lint --offline ansible/good.yml
expect_fail "flags an unnamed, non-FQCN task"             ansible-lint --offline ansible/bad.yml

# ansible.windows is baked in (image/dev/Dockerfile). Module names are checked by
# syntax-check: ansible-lint only WARNS on a module it cannot resolve and still passes,
# so it cannot be the name check. The good fixture is also the presence check: without
# the collection, syntax-check rejects every win_* task, valid or not. Module ARGUMENTS
# are not checked by anything offline: ansible-lint's args rule skips PowerShell modules.
# ansible-doc and ansible-lint both exit 0 on a module they cannot find, so those two
# checks assert on the output instead of the exit status.
hdr "ansible.windows collection (offline)" ansible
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

# shellcheck disable=SC2317,SC2329
collection_lists() { command -v ansible-doc >/dev/null || return 127
                     ansible-doc -l "$1" 2>/dev/null | grep "^$1\." >/dev/null; }
hdr "more Ansible collections (offline)" ansible-collections
expect_ok   "syntax-check resolves a module from each collection" ansible-playbook --syntax-check ansible/collections-good.yml
expect_ok   "syntax-check rejects an unknown module"              unresolved ansible/collections-bad-module.yml community.general.doesnotexist
expect_ok   "ansible-doc lists vmware.vmware's modules"            collection_lists vmware.vmware

# PSScriptAnalyzer reports findings as OBJECTS and still exits 0, so exit status
# is meaningless here -- assert on the finding count instead.
hdr "PSScriptAnalyzer" powershell
pssa() { pwsh -NoProfile -NonInteractive -Command "@(Invoke-ScriptAnalyzer -Path '$1').Count"; }
if [ "$on" = 0 ]; then :
elif n="$(pssa powershell/good.ps1 2>&1)" && [ "$n" = "0" ]; then
  pass "clean script yields 0 findings"
else
  bad "clean script yielded '$n' (expected 0)"
fi
if [ "$on" = 0 ]; then :
elif n="$(pssa powershell/bad.ps1 2>&1)" && [ "${n:-0}" -gt 0 ] 2>/dev/null; then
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

# Image conversion lets an agent make and verify images (`airlock paste` itself converts on
# the host). Exit status alone is not enough -- a converter that exits
# 0 having written garbage is exactly the failure that matters -- so each check also
# asserts the PNG magic bytes of what was actually produced.
hdr "image conversion (BMP/SVG -> PNG; ImageMagick, Pillow, rsvg-convert)" images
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
rsvg_to_png()   { rsvg-convert -o "$2" "$1" && png_magic "$2"; }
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
expect_ok   "rsvg-convert renders an SVG to a real PNG"  rsvg_to_png image/sample.svg out-rsvg.png
expect_fail "rsvg-convert rejects a non-SVG"  rsvg_to_png image/not-an-image.bmp out-rsvg-bad.png

# Distro Python modules baked in so ad-hoc scripts work with minimal egress. Each check
# exercises the compiled part, not just the package wrapper: the cryptography OpenSSL
# binding and openpyxl's lxml, which it loads lazily.
hdr "distro python modules (no PyPI needed)" python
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
hdr "python test tooling (pytest, mypy, Hypothesis, uv)" python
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

# The wheel groups (image/dev/Dockerfile, "Python wheel groups"): a project venv must
# install a set's whole lock from it with no index, through pip and through uv, and import
# what the set is there for. The negative halves: a package that is not in it must fail to
# install through uv --offline, without reaching for an index, and the system python must
# not see it (wheels only, never on sys.path).
# wheel_imports <set> <python>: what each set is for (a new set adds its line here).
# shellcheck disable=SC2317,SC2329
wheel_imports() { case "$1" in
                    vsphere) "$2" -c 'import pyVmomi, vmware.vapi
from pyVmomi import vim
assert vim.VirtualMachine' ;;
                    mcp) "$2" -c 'import mcp
from mcp.server.mcpserver import MCPServer' ;;
                    build) "$2" -c 'import hatchling.build, setuptools.build_meta, flit_core.buildapi, poetry.core.masonry.api, setuptools_scm, uv_build, wheel' ;;
                    *) echo "no import check for wheel set $1 (scripts/validator-checks.sh)"; return 1 ;;
                  esac; }
# shellcheck disable=SC2317,SC2329
wheels_pip_install() { local w="/opt/python-wheels/$1" t rc; t="$(mktemp -d)" || return 1
                       python3 -m venv "$t/v" \
                         && "$t/v/bin/pip" install -q --no-cache-dir --no-index --require-hashes \
                              --find-links "$w" -r "$w/requirements.txt" \
                         && "$t/v/bin/pip" check && wheel_imports "$1" "$t/v/bin/python"
                       rc=$?; rm -rf "$t"; return "$rc"; }
# shellcheck disable=SC2317,SC2329
wheels_uv_install() { local w="/opt/python-wheels/$1" t rc; t="$(mktemp -d)" || return 1
                      UV_CACHE_DIR="$t/cache" uv venv --offline -q "$t/v" \
                        && VIRTUAL_ENV="$t/v" UV_CACHE_DIR="$t/cache" uv pip install -q --offline \
                             --find-links "$w" -r "$w/requirements.txt" \
                        && wheel_imports "$1" "$t/v/bin/python"
                      rc=$?; rm -rf "$t"; return "$rc"; }
# Through uv, the documented path that has no --no-index: --offline alone must refuse a
# package the set lacks, at once, rather than try an index (this runs behind the firewall,
# where a try would hang or fail slowly; the timeout catches a hang).
# shellcheck disable=SC2317,SC2329
wheels_refuse_missing() { local t rc out; t="$(mktemp -d)" || return 1
                          # a missing uv stays 127 (expect_fail's not-installed guard); any other venv
                          # failure or hang is a failure of this check, never a pass
                          UV_CACHE_DIR="$t/cache" timeout 60 uv venv --offline -q "$t/v" \
                            || { rc=$?; rm -rf "$t"; [ "$rc" = 127 ] && return 127; echo "uv venv failed ($rc)"; return 0; }
                          out="$(VIRTUAL_ENV="$t/v" UV_CACHE_DIR="$t/cache" timeout 60 uv pip install -q --offline \
                                   --find-links "/opt/python-wheels/$1" airlock-no-such-package 2>&1)"
                          rc=$?; rm -rf "$t"
                          if [ "$rc" -eq 124 ]; then echo "uv hung instead of refusing offline"; return 0; fi
                          # the refusal must be uv's offline one, not a failed attempt at an index
                          if grep -qiE 'failed to fetch|error sending request|https?://' <<<"$out" \
                             || ! grep -qi 'network was disabled' <<<"$out"; then
                            echo "uv did not refuse offline: $out"; return 0
                          fi
                          return "$rc"; }
# shellcheck disable=SC2317,SC2329
system_python_blind() { case "$1" in vsphere) python3 -c 'import pyVmomi' ;; mcp) python3 -c 'import mcp' ;; build) python3 -c 'import hatchling' ;; *) return 0 ;; esac; }
while read -r s; do
  hdr "python-$s wheels (offline installs from /opt/python-wheels/$s)" "python-$s"
  expect_ok   "pip installs the whole lock into a venv offline"   wheels_pip_install "$s"
  expect_ok   "uv installs the whole lock into a venv offline"    wheels_uv_install "$s"
  expect_fail "a package not in the set fails to install"         wheels_refuse_missing "$s"
  expect_fail "the system python does not see the set"            system_python_blind "$s"
done < <(awk '!/^#/ && $1 ~ /^python-/ { sub(/^python-/, "", $1); print $1 }' "$CATALOG" 2>/dev/null)

# The infra clients' offline halves (image/dev/Dockerfile, "Infra clients"). Each client
# is otherwise only useful against an endpoint a project grants, so these are the parts
# that must work at minimal egress - and, like the validators, must reject bad input.
hdr "infra clients, offline halves (kubectl, helm, sops)" kubernetes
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
hdr "Forgejo CLIs (gt, fj)" forgejo
expect_ok   "gt runs"                                       gt --version
expect_ok   "fj runs"                                       fj version
hdr "drill"
expect_ok   "drill runs"                                    drill -v

# ssh: the offline halves only. ssh-keygen makes and fingerprints a key; ssh -G parses a
# config and must refuse an unknown option. Nothing connects anywhere.
# shellcheck disable=SC2317,SC2329
sshkey_roundtrip() { command -v ssh-keygen >/dev/null || return 127
                     local t rc; t="$(mktemp -d)" || return 1
                     ssh-keygen -q -t ed25519 -N '' -C smoke -f "$t/k" && ssh-keygen -l -f "$t/k.pub" >/dev/null
                     rc=$?; rm -rf "$t"; return "$rc"; }
hdr "ssh (ssh-keygen, ssh -G)" ssh
expect_ok   "ssh-keygen makes and fingerprints a key"       sshkey_roundtrip
expect_fail "ssh-keygen rejects a file that is no key"      ssh-keygen -l -f ssh/bad_config
expect_ok   "ssh -G parses a valid config"                  ssh -G -F ssh/good_config example
expect_fail "ssh -G rejects an unknown option"              ssh -G -F ssh/bad_config example

# Developer tools: dev's, not the base's (image/Dockerfile keeps them out). A local round
# trip, no remote. Invoked through "$@"; 127 when git is absent, as for sops above.
# shellcheck disable=SC2317,SC2329
git_roundtrip() { command -v git >/dev/null || return 127
                  local r rc; r="$(mktemp -d)" || return 1
                  git -C "$r" init -q \
                    && git -C "$r" -c user.name=smoke -c user.email=smoke@example.invalid commit -q --allow-empty -m smoke \
                    && [ "$(git -C "$r" rev-list --count HEAD)" = 1 ]
                  rc=$?; rm -rf "$r"; return "$rc"; }
# Same for rsync: a local tree copy, checked byte for byte.
# shellcheck disable=SC2317,SC2329
rsync_roundtrip() { command -v rsync >/dev/null || return 127
                    local t rc; t="$(mktemp -d)" || return 1
                    mkdir -p "$t/src/sub" && printf 'x\n' > "$t/src/sub/f" \
                      && rsync -a "$t/src/" "$t/dst/" && cmp -s "$t/src/sub/f" "$t/dst/sub/f"
                    rc=$?; rm -rf "$t"; return "$rc"; }
hdr "developer tools (git, rg, make, rsync)"
expect_ok   "git commits in a fresh repo"                   git_roundtrip
expect_ok   "rg finds a pattern"                            rg -q -F 'printf' shell/good.sh
expect_fail "rg reports no match"                           rg -q -F 'no-such-string-in-this-file' shell/good.sh
expect_ok   "make runs"                                     make --version
expect_ok   "rsync copies a tree"                           rsync_roundtrip

hdr "gh" github
expect_ok   "gh runs"                                       gh --version

hdr "node" node
expect_ok   "node runs a script"                            node node/good.js
expect_fail "node --check rejects a syntax error"           node --check node/bad.js
expect_ok   "npm runs"                                      npm --version

hdr "pwsh" powershell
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
hdr "go (test, fuzz, vet, GOTOOLCHAIN=local)" go
expect_ok   "go test passes a stdlib-only module"           go test -C go/good ./...
expect_ok   "go test -fuzz runs a fuzz target"              go test -C go/good -run '^$' -fuzz '^FuzzAdd$' -fuzztime 3s .
expect_ok   "go vet accepts a clean module"                 go vet -C go/good ./...
expect_fail "go vet rejects a bad Printf verb"              go vet -C go/bad-vet .
expect_ok   "a go.mod newer than the toolchain is refused, no download" go_toolchain_local

# airlock-pg-start is this repo's own script, so it gets a real round trip: start the
# cluster over loopback (behind the raised firewall) and run a query through it.
hdr "PostgreSQL (airlock-pg-start)" postgres
expect_ok   "airlock-pg-start brings a server up"           airlock-pg-start
expect_ok   "psql runs a query over 127.0.0.1"              psql -h 127.0.0.1 -U postgres -tAc 'select 1'
expect_fail "psql reports a failing query"                  psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -tAc 'select no_such_column'

# The scope claim in image/dev/Dockerfile cuts both ways: the network-dependent
# commands must NOT quietly appear to work. The firewall DROPs (does not reject),
# so these hang rather than fail fast -- hence the timeout, which is also why
# ANSIBLE_LINT_NODEPS is set in the image rather than left to each project.
hdr "out-of-scope commands do not succeed offline" terraform
expect_fail "terraform init cannot reach the provider registry" \
  timeout 20 terraform init -backend=false -input=false terraform/good

# This copy's counts, for the driver: sections seen, checks run, sections skipped, failed.
printf '%d %d %d %d\n' "$sec" "$ran" "$skipped" "$fail" > "$OUT/summary.$SHARD_I"
exit "$fail"
