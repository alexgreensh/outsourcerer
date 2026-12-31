#!/usr/bin/env bash
# sealed-run-requires: nested-sandbox
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_bash_mode.sh — conformance.sh's OSRC_TEST_BASH mode really switches the interpreter.
#
# Inside the gate (OSRC_TEST_BASH set): this suite checks its own BASH_VERSION, the `bash` found on
# PATH and the symlinked TMPDIR, and writes them to OSRC_BASH_MODE_EVIDENCE when that is set.
# Standalone: it runs the real conformance.sh with only this suite selected, once with a wrapper
# interpreter that logs every call it serves, once with the system bash, and once in default mode,
# and checks the gate launched (or did not launch) the suite through the named interpreter.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="$SCRIPT_DIR/conformance.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
echo "INFO: BASH=${BASH:-} BASH_VERSION=$BASH_VERSION TMPDIR=${TMPDIR:-}"

_link=no; [ -L "${TMPDIR%/}" ] && _link=yes
if [ -n "${OSRC_BASH_MODE_EVIDENCE:-}" ]; then
  # A nested `bash` call: in OSRC_TEST_BASH mode the PATH shim sends it to the test interpreter.
  _nested="$(bash -c ': osrc-nested-probe; printf %s "$BASH_VERSION"' 2>/dev/null)"
  printf 'version=%s\nnested=%s\nlink=%s\ntmpdir=%s\ntest_bash=%s\n' \
    "$BASH_VERSION" "$_nested" "$_link" "${TMPDIR:-}" "${OSRC_TEST_BASH:-}" > "$OSRC_BASH_MODE_EVIDENCE"
fi
if [ -n "${OSRC_TEST_BASH:-}" ]; then
  want="$("$OSRC_TEST_BASH" -c 'printf %s "$BASH_VERSION"' 2>/dev/null)"
  [ -n "$want" ] && [ "$BASH_VERSION" = "$want" ] && ok "suite runs under OSRC_TEST_BASH ($want)" \
    || bad "suite BASH_VERSION $BASH_VERSION, OSRC_TEST_BASH reports '$want'"
  got="$(bash -c 'printf %s "$BASH_VERSION"' 2>/dev/null)"
  [ "$got" = "$want" ] && ok "nested bash on PATH is OSRC_TEST_BASH" || bad "nested bash on PATH is $got, want $want"
  if [ "${OSRC_TEST_TMPDIR_LINK:-0}" = 1 ]; then
    [ "$_link" = yes ] && ok "TMPDIR is a symlink in this mode" || bad "TMPDIR is not a symlink: ${TMPDIR:-}"
    [ "$(cd "$TMPDIR" && pwd -P)" != "${TMPDIR%/}" ] && ok "TMPDIR resolves elsewhere (the /var shape)" \
      || bad "TMPDIR does not resolve to another path"
  fi
fi

# The outer proof runs once: a nested copy of this suite inside the gate must not recurse.
if [ -z "${OSRC_BASH_MODE_NESTED:-}" ]; then
  W="$OSRC_TEST_ROOT/w"; mkdir -p "$W"
  sysbash="$(cd "$(dirname "$BASH")" && pwd -P)/$(basename "$BASH")"
  # The wrapper is the "other interpreter": it logs a marker for every call, then runs bash.
  printf '#!/bin/sh\nprintf "OSRC-WRAP %%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$W/wrap.log" "$sysbash" > "$W/wrapbash"
  chmod +x "$W/wrapbash"
  run_gate() {   # <evidence-file> <log> [env assignments...]
    local ev="$1" log="$2"; shift 2
    rm -f "$ev"
    # Nested gates never run the live lane matrix: it spends quota and tokens.
    env -u OSRC_TEST_BASH -u OSRC_TEST_TMPDIR_LINK OSRC_CONFORMANCE_LIVE=0 "$@" OSRC_BASH_MODE_NESTED=1 OSRC_BASH_MODE_EVIDENCE="$ev" \
      OSRC_CONFORMANCE_SUITES=test_bash_mode OSRC_CONFORMANCE_JOBS=1 OSRC_SUITE_TIMEOUT=120 \
      bash "$CONF" > "$log" 2>&1
  }
  ev_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

  # 1. Wrapper interpreter: the gate must launch the suite through it, nested calls too.
  : > "$W/wrap.log"
  run_gate "$W/ev1" "$W/gate1.log" OSRC_TEST_BASH="$W/wrapbash"; rc=$?
  grep -q '^PASS: unit suite test_bash_mode green' "$W/gate1.log" && ok "wrapper mode: suite green inside the gate" \
    || bad "wrapper mode: suite not green (rc=$rc): $(grep -E '^(FAIL|RESULT)' "$W/gate1.log" | head -5 | tr '\n' ' ')"
  grep -q "^test bash: $W/wrapbash " "$W/gate1.log" && ok "wrapper mode: gate names the interpreter" || bad "wrapper mode: no 'test bash:' banner"
  grep -q 'test_bash_mode.sh' "$W/wrap.log" && ok "wrapper mode: the suite itself was launched by the wrapper" \
    || bad "wrapper mode: wrapper never ran the suite: $(head -3 "$W/wrap.log" | tr '\n' ' ')"
  grep -q 'osrc-nested-probe' "$W/wrap.log" && ok "wrapper mode: a nested bash call went through the wrapper" \
    || bad "wrapper mode: nested bash call bypassed the wrapper"
  [ "$(ev_get "$W/ev1" link)" = yes ] && ok "wrapper mode: suite saw a symlinked TMPDIR" || bad "wrapper mode: TMPDIR link=$(ev_get "$W/ev1" link)"
  [ "$(ev_get "$W/ev1" test_bash)" = "$W/wrapbash" ] && ok "wrapper mode: OSRC_TEST_BASH reached the suite" || bad "wrapper mode: suite saw OSRC_TEST_BASH=$(ev_get "$W/ev1" test_bash)"

  grep -q '^after teardown: .* stale=none$' "$W/gate1.log" && ok "wrapper mode: PATH and TMPDIR restored after the unit suites" \
    || bad "wrapper mode: teardown left stale PATH/TMPDIR: $(grep '^after teardown' "$W/gate1.log")"

  # 2. The system bash, named explicitly: same result, no wrapper calls.
  : > "$W/wrap.log"
  run_gate "$W/ev2" "$W/gate2.log" OSRC_TEST_BASH="$sysbash"; rc=$?
  grep -q '^PASS: unit suite test_bash_mode green' "$W/gate2.log" && ok "system bash mode: suite green" \
    || bad "system bash mode: suite not green (rc=$rc): $(grep -E '^(FAIL|RESULT)' "$W/gate2.log" | head -5 | tr '\n' ' ')"
  [ "$(ev_get "$W/ev2" version)" = "$BASH_VERSION" ] && ok "system bash mode: suite BASH_VERSION $(ev_get "$W/ev2" version)" \
    || bad "system bash mode: version $(ev_get "$W/ev2" version)"
  [ ! -s "$W/wrap.log" ] && ok "system bash mode: wrapper not used" || bad "system bash mode: wrapper ran"
  [ "$(ev_get "$W/ev2" link)" = yes ] && ok "system bash mode: symlinked TMPDIR" || bad "system bash mode: link=$(ev_get "$W/ev2" link)"

  # 3. Default mode: unchanged behaviour, no shim, TMPDIR resolved. The caller asks for the live
  # matrix here; a nested gate must still skip it. PATH carries an empty element, which must not
  # read as a stale shim directory.
  PATH="$PATH:" OSRC_CONFORMANCE_LIVE=1 run_gate "$W/ev3" "$W/gate3.log"; rc=$?
  grep -q '^after teardown: .* stale=none$' "$W/gate3.log" && ok "default mode: an empty PATH element is not a stale shim" \
    || bad "default mode: $(grep '^after teardown' "$W/gate3.log")"
  grep -q 'live lane probes skipped' "$W/gate3.log" && ok "nested gate skips the live matrix under OSRC_CONFORMANCE_LIVE=1" \
    || bad "nested gate ran the live lane matrix"
  grep -q '^PASS: unit suite test_bash_mode green' "$W/gate3.log" && ok "default mode: suite green" || bad "default mode: suite not green (rc=$rc)"
  ! grep -q '^test bash:' "$W/gate3.log" && ok "default mode: no test-bash banner" || bad "default mode printed a test-bash banner"
  [ ! -s "$W/wrap.log" ] && ok "default mode: wrapper not used" || bad "default mode: wrapper ran"
  [ "$(ev_get "$W/ev3" link)" = no ] && [ -z "$(ev_get "$W/ev3" test_bash)" ] && ok "default mode: resolved TMPDIR, no OSRC_TEST_BASH" \
    || bad "default mode: link=$(ev_get "$W/ev3" link) test_bash=$(ev_get "$W/ev3" test_bash)"

  # 4. OSRC_TEST_TMPDIR_LINK=0 keeps the interpreter switch but not the link.
  run_gate "$W/ev4" "$W/gate4.log" OSRC_TEST_BASH="$sysbash" OSRC_TEST_TMPDIR_LINK=0
  [ "$(ev_get "$W/ev4" link)" = no ] && [ "$(ev_get "$W/ev4" test_bash)" = "$sysbash" ] && ok "OSRC_TEST_TMPDIR_LINK=0: switch kept, link off" \
    || bad "OSRC_TEST_TMPDIR_LINK=0: link=$(ev_get "$W/ev4" link) test_bash=$(ev_get "$W/ev4" test_bash)"

  # 5. A bad OSRC_TEST_BASH fails the gate before any suite runs.
  for b in "relative/bash" "$W/missing-bash" "$W/wrap.log"; do
    run_gate "$W/ev5" "$W/gate5.log" OSRC_TEST_BASH="$b"; rc=$?
    [ "$rc" -ne 0 ] && grep -q '^FAIL: OSRC_TEST_BASH' "$W/gate5.log" && [ ! -f "$W/ev5" ] && ok "bad OSRC_TEST_BASH '$b' fails closed (rc=$rc)" \
      || bad "bad OSRC_TEST_BASH '$b': rc=$rc $(head -2 "$W/gate5.log" | tr '\n' ' ')"
  done
  # An unknown suite name fails the gate.
  env -u OSRC_TEST_BASH OSRC_CONFORMANCE_LIVE=0 OSRC_CONFORMANCE_SUITES=test_no_such_suite bash "$CONF" > "$W/gate6.log" 2>&1; rc=$?
  [ "$rc" -ne 0 ] && grep -q 'unknown suite: test_no_such_suite' "$W/gate6.log" && ok "unknown OSRC_CONFORMANCE_SUITES name fails" \
    || bad "unknown suite name: rc=$rc"
fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
