#!/usr/bin/env bash
# sealed-run-requires: nested-sandbox
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_conformance_zero_suites.sh — a suite filter that selects nothing fails the gate (B32-N1).
# Before the fix, OSRC_CONFORMANCE_SUITES of only whitespace, or naming only suites outside the
# shard, left zero suites to run and the gate ended green on the static checks alone.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="$SCRIPT_DIR/conformance.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
W="$OSRC_TEST_ROOT/w"; mkdir -p "$W"
gate() {   # <log> [env assignments...]
  local log="$1"; shift
  env -u OSRC_TEST_BASH -u OSRC_CONFORMANCE_SHARD -u OSRC_CONFORMANCE_SUITES OSRC_CONFORMANCE_LIVE=0 \
    OSRC_CONFORMANCE_JOBS=1 OSRC_SUITE_TIMEOUT=120 "$@" bash "$CONF" > "$log" 2>&1
}
# The first suite in the list lands in shard 1 of 2, never in shard 2.
first="$(sed -n 's/^_ALL_SUITES="\([a-z0-9_]*\) .*/\1/p' "$CONF" | head -1)"
[ -n "$first" ] && ok "first listed suite is $first" || bad "could not read the first suite from conformance.sh"
# The shard banner counts the whole list; the whitespace filter then stops the gate before any suite.
gate "$W/n.log" OSRC_CONFORMANCE_SHARD=1/1 OSRC_CONFORMANCE_SUITES=' '
n_all="$(sed -n 's/^shard 1\/1: *\([0-9][0-9]*\) suites$/\1/p' "$W/n.log" | head -1)"

zero_fails() {   # <label> [env assignments...]
  local label="$1" rc; shift
  gate "$W/z.log" "$@"; rc=$?
  if [ "$rc" -ne 0 ] && grep -q '^FAIL: zero unit suites selected' "$W/z.log" && ! grep -q '^PASS: unit suite ' "$W/z.log"; then
    ok "$label: gate fails (rc=$rc), no suite ran"
  else
    bad "$label: rc=$rc $(grep -E '^(FAIL|RESULT|PASS: unit)' "$W/z.log" | head -3 | tr '\n' ' ')"
  fi
}
zero_fails "whitespace-only OSRC_CONFORMANCE_SUITES" OSRC_CONFORMANCE_SUITES='   '
zero_fails "tab/newline-only OSRC_CONFORMANCE_SUITES" OSRC_CONFORMANCE_SUITES="$(printf '\t\n ')"
zero_fails "named suite outside the shard" OSRC_CONFORMANCE_SUITES="$first" OSRC_CONFORMANCE_SHARD=2/2
case "$n_all" in ''|*[!0-9]*) bad "could not count the suite list: $n_all" ;;
  *) big=$((n_all + 5)); zero_fails "shard past the end of the list ($big/$big, $n_all suites)" OSRC_CONFORMANCE_SHARD="$big/$big" ;;
esac

# Control: the same filter inside its own shard still selects and runs the suite.
gate "$W/c.log" OSRC_CONFORMANCE_SUITES="test_no_subst_ppid" OSRC_CONFORMANCE_SHARD=1/1
! grep -q 'zero unit suites' "$W/c.log" && grep -q '^PASS: unit suite test_no_subst_ppid green' "$W/c.log" \
  && ok "control: a real selection runs its suite" \
  || bad "control: $(grep -E '^(FAIL|RESULT)' "$W/c.log" | head -3 | tr '\n' ' ')"
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
