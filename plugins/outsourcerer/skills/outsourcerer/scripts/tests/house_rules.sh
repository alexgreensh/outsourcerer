#!/usr/bin/env bash
# The rules every change must keep, side by side in under a minute: run it before handing work in.
#   bash tests/house_rules.sh
# These suites read the source; none starts a worker. The full gate (conformance.sh) runs them too.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
R="$(mktemp -d "${TMPDIR%/}/osrc-house.XXXXXX")" || exit 1
trap 'rm -rf "$R"' EXIT
rules="test_shell_scratch test_tests_set_home test_tool_boundaries test_python_utf8 test_sandbox_guard
test_no_pipe_grep_q test_no_dead_pid_scan test_no_gnu_timeout test_no_subst_ppid test_redirect_order
test_sed_extract_targets test_case_in_substitution test_portable_mtime test_hermetic_disk_home
test_state_map test_conformance_shards test_windows_portability test_patient_waits test_file_size"
run_rule() { # <suite>
  case "$1" in
    test_file_size) (cd ../../../../.. && python3 scripts/check_file_size.py) ;;
    *) if [ -f "tests/$1.sh" ]; then bash "tests/$1.sh"; else python3 "tests/$1.py"; fi ;;
  esac
}
n=0
for t in $rules; do
  ( run_rule "$t" > "$R/$t.out" 2>&1; echo "$?" > "$R/$t.rc" ) &
  n=$((n + 1)); [ "${OSRC_TEST_SERIAL:-0}" != 1 ] && [ $((n % 6)) != 0 ] || wait
done
wait
bad=0
for t in $rules; do
  [ "$(cat "$R/$t.rc" 2>/dev/null)" = 0 ] && continue
  bad=$((bad + 1)); echo "FAIL: $t"; tail -15 "$R/$t.out"
done
echo "house rules: $((n - bad)) of $n kept"
[ "$bad" = 0 ]
