#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_preflight_gate.sh: runs the real scripts/preflight.sh, start to end, in a throwaway repository
# with tiny suites. A suite that breaks must block even when it dies without a FAIL line, Python suites
# run like shell ones, a registered suite with no file fails, and a failure the base has too does not
# block.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; TOP="$(cd "$HERE/../../../../../.." && pwd)"
PREFLIGHT="$TOP/scripts/preflight.sh"
[ -f "$PREFLIGHT" ] || { echo "FAIL: cannot find $PREFLIGHT"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/osrc-preflight-gate.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc"; mkdir -p "$HOME" "$OSRC_HOME"
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }

R="$TMP/repo"; S=plugins/outsourcerer/skills/outsourcerer/scripts; T="$S/tests"
mkdir -p "$R/scripts" "$R/$T" "$R/$S/lib"; cd "$R" || exit 1
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
suite() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$T/$1.sh"; }
cp "$PREFLIGHT" scripts/preflight.sh
for f in check_file_size check_public_tree test_repo_checks; do echo 'pass' > "scripts/$f.py"; done
echo 'pass' > "$T/test_shell_scratch.py"
echo 'pass' > "$T/keycard_sites.py"
LINTS="test_no_pipe_grep_q test_sandbox_guard test_no_real_browser test_python_utf8 test_no_dead_pid_scan test_tests_set_home test_safe_claims test_state_map test_tool_boundaries test_launch_sites test_tmux_kill_safety"
for l in $LINTS; do suite "$l" 'exit 0'; done
printf '_ALL_SUITES="%s \\\n  test_silent test_known test_line test_quiet test_new test_steady"\n_PYTHON_SUITES="test_shell_scratch test_py"\n_ALL_SUITES="$_ALL_SUITES $_PYTHON_SUITES"\n' "$LINTS" > "$T/conformance.sh"
echo 'x = 1' > "$S/lib/thing.py"
suite test_silent 'exit 0'
suite test_known 'exit 3'
suite test_line 'echo "FAIL: old"; exit 1'
suite test_quiet 'exit 0'
suite test_new 'exit 0'
suite test_steady 'exit 0'
printf '# covers thing.py\nimport sys\nsys.exit(0)\n' > "$T/test_py.py"
printf 'out/\n' > .gitignore
g init -q . && g add -A && g commit -qm base && g branch base || { echo "FAIL: cannot build the scratch repository"; exit 1; }
gate() { PREFLIGHT_TZ=keep PREFLIGHT_JOBS=8 PREFLIGHT_OUT="$TMP/out" bash scripts/preflight.sh --base base "$@" > "$TMP/log" 2>&1; }
said() { grep -qE -- "$1" "$TMP/log"; }

# Failures the base has too: reported, not blocking.
suite test_known '# touched
exit 3'
suite test_line '# touched
echo "FAIL: old"; exit 1'
gate; rc=$?
[ "$rc" = 0 ] && said '^preflight: GREEN' && said '^warn test_known ' && said '^warn test_line ' \
  && ok "failures the base shares (same lines, same exit code) warn and do not block" || no "shared failures (rc=$rc): $(tail -12 "$TMP/log")"

# New failures, each in a different shape.
suite test_silent 'exit 1'
suite test_known 'exit 4'
suite test_quiet 'echo "FAIL: printed but exits 0"; exit 0'
suite test_new 'kill -KILL $$'
echo 'x = 2' > "$S/lib/thing.py"
printf '# covers thing.py\nimport sys\nsys.exit(1)\n' > "$T/test_py.py"
gate; rc=$?
[ "$rc" = 1 ] && said '^preflight: FAILED' && ok "a broken change ends in FAILED with exit code 1" || no "broken change: rc=$rc $(tail -1 "$TMP/log")"
said '^FAIL test_silent ' && said 'exit code 1 here, 0 on the base' && ok "a suite that exits 1 without a FAIL line blocks" || no "silent exit 1 did not block"
said '^FAIL test_known ' && said 'exit code 4 here, 3 on the base' && ok "a different exit code than the base blocks" || no "changed exit code did not block"
said '^FAIL test_new ' && ok "a suite killed by a signal blocks" || no "killed suite did not block"
said '^FAIL test_quiet ' && ok "a suite that prints FAIL and exits 0 blocks" || no "FAIL with exit 0 did not block"
said '^FAIL test_py ' && ok "a broken Python suite blocks" || no "Python suite did not run or did not block"
said '^warn test_line ' && ok "the shared failure still only warns" || no "test_line: $(grep test_line "$TMP/log")"
said 'test_steady' && no "a suite nothing touched ran" || ok "a suite nothing touched is left out"

# A changed library file runs the Python suite that names it.
g checkout -q -- . ; echo 'x = 3' > "$S/lib/thing.py"
gate; rc=$?
[ "$rc" = 0 ] && said '^ok   test_py ' && ok "a changed file runs the Python suite that covers it" || no "library -> Python suite (rc=$rc): $(tail -4 "$TMP/log")"

# A suite that is registered but has no file.
g checkout -q -- . ; g mv "$T/test_steady.sh" "$T/steady_renamed.sh"
gate --static-only; rc=$?
[ "$rc" = 1 ] && said '^FAIL registered in tests/conformance.sh but the file is missing: test_steady$' \
  && ok "a registered shell suite with no file fails the static stage" || no "missing shell suite (rc=$rc): $(tail -3 "$TMP/log")"
g mv "$T/steady_renamed.sh" "$T/test_steady.sh"; g mv "$T/test_py.py" "$T/py_renamed.py"
gate --static-only; rc=$?
[ "$rc" = 1 ] && said 'the file is missing: test_py$' && ok "a registered Python suite with no file fails too" || no "missing Python suite (rc=$rc)"
g mv "$T/py_renamed.py" "$T/test_py.py"
gate --static-only; rc=$?
[ "$rc" = 0 ] && said '^ok   every registered suite has a file' && ok "control: with every file in place the static stage is green" || no "static control (rc=$rc): $(tail -5 "$TMP/log")"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
