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
