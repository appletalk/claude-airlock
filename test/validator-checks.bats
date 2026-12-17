#!/usr/bin/env bats
# scripts/validator-checks.sh runs its sections in parallel copies of itself. Outside an image
# (no groups built: every group section skips; the few core sections run against this host's
# tools, passing or failing as they may), the parallel run must print exactly what one copy
# prints and exit the same, and a copy that breaks must fail the run, never pass it.

setup() {
  T="$BATS_TEST_TMPDIR"
  : > "$T/groups"                                    # no groups built
  export AIRLOCK_GROUPS_FILE="$T/groups"
  export AIRLOCK_GROUPS_CATALOG="$BATS_TEST_DIRNAME/../image/dev/groups"
  S="$BATS_TEST_DIRNAME/../scripts/validator-checks.sh"
  F="$BATS_TEST_DIRNAME/fixtures/validators"
}

# counts <file>: the summary's "<checks> <skipped>" and the printed "<ok+FAIL lines> <skip lines>"
counts() {
  local sum; sum="$(sed -E $'s/\e\\[[0-9;]*m//g' "$1" | sed -nE 's/^all ([0-9]+) validator checks passed.*\(([0-9]+) sections skipped.*/\1 \2/p; s/^validator checks failed.*\(([0-9]+) checks, ([0-9]+) sections skipped.*/\1 \2/p')"
  printf '%s|%s %s\n' "$sum" "$(grep -cE $'^  \e\\[3[12]m(ok|FAIL)' "$1")" "$(grep -c '^  skipped: group' "$1")"
}

# The output without the summary's "N at a time".
norm() { sed -E 's/;? ?\(?[0-9]+ at a time\)?//' "$1"; }

@test "validator-checks: parallel copies print what one copy prints, in order, and exit the same" {
  one=0; AIRLOCK_VALIDATOR_JOBS=1 bash "$S" "$F" > "$T/one" 2>&1 || one=$?
  three=0; AIRLOCK_VALIDATOR_JOBS=3 bash "$S" "$F" > "$T/three" 2>&1 || three=$?
  [ "$one" = "$three" ] || { echo "exit $one vs $three"; false; }
  diff <(norm "$T/one") <(norm "$T/three")
  # every section printed once (groups, acl, shellcheck, ... and the skipped ones)
  [ "$(grep -c 'skipped: group' "$T/three")" -gt 5 ]
  grep -q '1 at a time' "$T/one"; grep -q '3 at a time' "$T/three"
  # the summary counts what was printed, once (a double count or a copy running every
  # section would break this)
  c="$(counts "$T/three")"; [ "${c%|*}" = "${c#*|}" ] || { echo "summary|printed: $c"; false; }
  c="$(counts "$T/one")"; [ "${c%|*}" = "${c#*|}" ] || { echo "summary|printed (1 copy): $c"; false; }
  # in the script's order: the first section first, the last last (a reversed or shuffled
  # merge would print the same thing in both runs, so the comparison alone can't see it)
  heads="$(grep -E $'^\e\\[1m.+\e\\[0m$' "$T/three" | sed -E $'s/\e\\[[0-9;]*m//g')"
  [[ "$(head -n1 <<<"$heads")" == "groups ("* ]] || { echo "first: $(head -n1 <<<"$heads")"; false; }
  [[ "$(tail -n1 <<<"$heads")" == "out-of-scope commands"* ]] || { echo "last: $(tail -n1 <<<"$heads")"; false; }
}

@test "validator-checks: a copy that breaks fails the run" {
  run bash "$S" "$T/no-such-fixtures"
  [ "$status" -ne 0 ]
  [[ "$output" == *"said, before its first section"* ]]
  [[ "$output" == *"validator checks failed"* ]]
}

@test "validator-checks: a failing check fails the parallel run" {
  echo shellcheck-is-not-a-group > "$T/groups"      # a listed name the catalog lacks: the record check fails
  run env AIRLOCK_VALIDATOR_JOBS=4 bash "$S" "$F"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL"*"the record matches the image"* ]]
  [[ "$output" == *"validator checks failed"* ]]
}

@test "validator-checks: a copy is refused a malformed shard" {
  run env AIRLOCK_VALIDATOR_SHARD=3/3 AIRLOCK_VALIDATOR_OUT="$T" bash "$S" "$F"
  [ "$status" -eq 2 ]
  run env AIRLOCK_VALIDATOR_SHARD=x AIRLOCK_VALIDATOR_OUT="$T" bash "$S" "$F"
  [ "$status" -eq 2 ]
}

# faulty <name> <after-pattern> <line>: a copy of the script with <line> inserted after the first
# line matching <after-pattern>; prints its path.
faulty() {
  local f="$T/$1.sh"
  awk -v pat="$2" -v ins="$3" '{ print } !done && index($0, pat) { print ins; done = 1 }' "$S" > "$f"
  grep -qF -- "$3" "$f" || { echo "fault not inserted: $1" >&2; return 1; }
  printf '%s' "$f"
}
SUMMARY='printf '"'"'%d %d %d %d\\n'"'"' "$sec"'

@test "validator-checks: each driver guard fails the run when one copy breaks" {
  # name, inserted after, the fault (copy 1 of 3), what the driver must say: tab-separated
  while IFS=$'\t' read -r name after line want; do
    f="$(faulty "$name" "$after" "$line")"
    rc=0; out="$(AIRLOCK_VALIDATOR_JOBS=3 bash "$f" "$F" 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "$name: the run passed"; false; }
    [[ "$out" == *"$want"* ]] || { echo "$name: no '$want' in:"; tail -5 <<<"$out"; false; }
    [[ "$out" == *"validator checks failed"* ]] || { echo "$name: no failure summary"; false; }
  done <<EOF2
exit-code	OUT="\${AIRLOCK_VALIDATOR_OUT:?}"	[ "\$SHARD_I" != 1 ] || exit 3	ended with exit 3
no-report	$SUMMARY	[ "\$SHARD_I" != 1 ] || rm -f "\$OUT/summary.\$SHARD_I"	did not report back
sections	hdr "drill"	[ "\$SHARD_I" != 1 ] || sec=\$((sec + 1))	different sections
no-output	$SUMMARY	[ "\$SHARD_I" != 1 ] || rm -f "\$OUT/sec.0002"	section 2 has no output
stray	hdr "drill"	echo ungated output	outside its own sections
EOF2
}

@test "validator-checks: a bad AIRLOCK_VALIDATOR_JOBS says so" {
  run env AIRLOCK_VALIDATOR_JOBS=0 bash "$S" "$T/no-such-fixtures"
  [[ "$output" == *"AIRLOCK_VALIDATOR_JOBS=0 is not 1-99"* ]]
}
