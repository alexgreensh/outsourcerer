#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_loop_resume.sh — a loop must be bounded even when the CHECK hangs, and must be resumable.
#
# Two defects this pins down:
#
# 1. The acceptance check ran unbounded (`cout="$(bash -c "$check" 2>&1)"`). The loop's time guard is
#    only consulted BETWEEN attempts, so a check that hangs means --max-minutes never fires at all and
#    a "bounded" loop runs forever. That is the single promise a bounded loop makes.
#
# 2. A loop that stopped without converging (blocked / max_turns / max_time) was a dead end: the task,
#    the check and the accumulated failure feedback were all on disk, but the only way forward was to
#    start again at attempt 1 and pay for the same ground twice.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; rm -rf "$OSRC_TEST_ROOT"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

. "$SRC" >/dev/null 2>&1
# A suite that silently fails to load the functions passes by doing nothing. Refuse to run blind.
for fn in _loop_check cmd_loop _check_signature; do
  type -t "$fn" >/dev/null || { echo "FAIL: $fn not loaded from $SRC"; exit 1; }
done

export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME"
SCRIPT_PATH="$TMP/delegate"
DELEGATE_LOG="$TMP/delegate.log"; export DELEGATE_LOG
cat > "$SCRIPT_PATH" <<'EOF'
#!/usr/bin/env bash
printf '%s\n---\n' "$*" >> "$DELEGATE_LOG"
exit 0
EOF
chmod +x "$SCRIPT_PATH"

# ---------------------------------------------------------------------------------------------
# 1. A hung check is killed, recorded as a timeout, and counted as a FAILED attempt.
# ---------------------------------------------------------------------------------------------
_new_job_id() { printf 'timeout-test'; }
t0=$(date +%s)
OSRC_CHECK_TIMEOUT=2 cmd_loop verify -m fake --max 1 --check "sleep 60.$$" 'exercise timeout' >/dev/null 2>&1
rc=$?
el=$(( $(date +%s) - t0 ))
d="$OSRC_HOME/loops/timeout-test"

[ "$el" -lt 20 ] \
  && ok "a hung acceptance check is bounded (${el}s, not the full 60s sleep)" \
  || bad "the check ran unbounded (${el}s) — --max-minutes can never fire behind a hung check"
[ "$rc" -eq 2 ] \
  && ok "a timed-out check exits non-zero (never mistaken for success)" \
  || bad "timed-out loop exited $rc (expected 2)"
grep -q 'TIMED OUT after 2s' "$d/check-1.out" 2>/dev/null \
  && ok "the timeout is written into the check artifact, so the reason survives the run" \
  || bad "no timeout recorded in check-1.out"
grep -q 'timed out after 2s' "$d/last_fail" 2>/dev/null \
  && ok "last_fail names the timeout rather than an empty failure" \
  || bad "last_fail does not record the timeout"

# The killer must not leave the check's children behind: a leaked child outliving the loop is how a
# "bounded" loop quietly keeps consuming the machine.
# Scope this to a marker unique to THIS test run. A global `pgrep -f 'sleep 60'` matches any unrelated
# process on the machine — it was observed failing because another shell was running its own polling
# loop — and a test that goes red for something it does not control teaches people to ignore it.
sleep 1
if pgrep -f "sleep 60.$$" >/dev/null 2>&1; then
  bad "the timed-out check left a child process running (kill did not reach the tree)"
else
  ok "the timed-out check's process tree was actually reaped"
fi

# ---------------------------------------------------------------------------------------------
# 2. Resume continues from the saved attempt and feedback instead of restarting at 1.
# ---------------------------------------------------------------------------------------------
: > "$DELEGATE_LOG"
_new_job_id() { printf 'resume-test'; }
cmd_loop verify -m fake --max 1 --check 'printf "first failure\n"; false' 'fix the failure' >/dev/null 2>&1
first_rc=$?
rd="$OSRC_HOME/loops/resume-test"

[ "$first_rc" -eq 2 ] \
  && ok "the initial loop exhausts its single attempt and reports max_turns" \
  || bad "initial loop exited $first_rc (expected 2)"
[ "$(cat "$rd/attempt" 2>/dev/null)" = "1" ] \
  && ok "the stopped loop records the attempt it reached" \
  || bad "attempt state not persisted"
[ -s "$rd/feedback" ] \
  && ok "the failing check output is persisted for a later resume" \
  || bad "no feedback persisted (resume would hand the delegate a blank slate)"

# These calls are EXPECTED to `die`. die exits the process, and cmd_loop is sourced into this one, so
# every refusal case must run in a subshell or the first one silently ends the suite mid-run.
# Refusing to resume without headroom: same ceiling would start at 2 and exit having done nothing.
( cmd_loop resume resume-test --max 1 ) >/dev/null 2>&1 \
  && bad "resume accepted a ceiling that leaves no room to run" \
  || ok "resume refuses a ceiling that is not greater than the original"

( cmd_loop resume resume-test --max 2 ) >/dev/null 2>&1
resume_rc=$?
[ "$(cat "$rd/attempt" 2>/dev/null)" = "2" ] \
  && ok "resume continues at attempt 2 rather than restarting at 1" \
  || bad "resume restarted the count (attempt=$(cat "$rd/attempt" 2>/dev/null))"
grep -q 'first failure' "$DELEGATE_LOG" \
  && ok "the resumed delegate receives the saved failure as feedback" \
  || bad "resumed delegate got no prior feedback (the ground would be re-covered)"
[ "$resume_rc" -eq 3 ] \
  && ok "the stall guard survives the restart: an identical failure stops rather than spins" \
  || bad "resumed loop exited $resume_rc (expected 3 = blocked by the preserved stall guard)"

# A successful loop is not a thing you re-run.
printf 'success\n' > "$rd/state"
( cmd_loop resume resume-test --max 9 ) >/dev/null 2>&1 \
  && bad "resume re-ran a loop that had already succeeded" \
  || ok "resume refuses a loop that already succeeded"

printf 'max_turns\n' > "$rd/state"
out="$( ( cmd_loop resume resume-test --max 20 "do something else entirely" ) 2>&1 )" \
  && bad "resume accepted replacement task text" \
  || { grep -q 'task is fixed by the original loop' <<<"$out" && ok "resume refuses replacement task text" || bad "resume refused, but not because of the task ($out)"; }

( cmd_loop resume no-such-loop-id ) >/dev/null 2>&1 \
  && bad "resume accepted a loop id that does not exist" \
  || ok "resume refuses an unknown loop id"

# ---------------------------------------------------------------------------------------------
# 3. A task or check with line breaks comes back whole, whatever it contains.
# ---------------------------------------------------------------------------------------------
# The last line decides: a resume that keeps only `set -e` would pass at once.
_new_job_id() { printf 'twoline-test'; }
( cmd_loop verify -m fake --max 1 --check "$(printf 'set -e\nfalse')" 'two-line check' ) >/dev/null 2>&1
( cmd_loop resume twoline-test --max 2 ) >/dev/null 2>&1; tl_rc=$?
[ "$tl_rc" -ne 0 ] && [ "$(cat "$OSRC_HOME/loops/twoline-test/state" 2>/dev/null)" != success ] \
  && ok "a resumed two-line check runs both lines" || bad "resume ran only the first line of the check and passed (rc=$tl_rc)"
_new_job_id() { printf 'multiline-test'; }
ml="$OSRC_HOME/loops/multiline-test"
ml_check="$(printf 'set -e\nmax: 99 2>/dev/null || true\nprintf "a\\\\b \\"q\\"\\n"; false')"
ml_task="$(printf 'first line\nverb: yolo\n-x last "line"')"
( cmd_loop verify -m fake --max 1 --check "$ml_check" "$ml_task" ) >/dev/null 2>&1
: > "$DELEGATE_LOG"
( cmd_loop resume multiline-test --max 2 ) >/dev/null 2>&1; ml_rc=$?
[ "$ml_rc" -ne 0 ] && [ "$(cat "$ml/state" 2>/dev/null)" != success ] \
  && ok "a resumed multi-line check still fails on its last line" \
  || bad "resume ran only part of a multi-line check and called it a success (rc=$ml_rc)"
grep -q 'verb: yolo' "$DELEGATE_LOG" && grep -q -- '-x last "line"' "$DELEGATE_LOG" \
  && ok "a resumed multi-line task reaches the delegate whole" || bad "task was cut: $(head -5 "$DELEGATE_LOG")"
[ "$(_loop_meta_get "$ml" check)" = "$ml_check" ] && [ "$(_loop_meta_get "$ml" max)" = 2 ] \
  && ok "the saved check is byte for byte the one given, and the new cap is saved" || bad "saved check differs: $(cat "$ml/meta.json" 2>/dev/null)"
if command -v python3 >/dev/null 2>&1; then
  got="$(have() { [ "$1" != jq ] && command -v "$1" >/dev/null 2>&1; }
         _loop_meta_write "$ml" check "$ml_check" max 1 && _loop_meta_set "$ml" max 7 && _loop_meta_get "$ml" check && printf '|' && _loop_meta_get "$ml" max)"
  [ "$got" = "$ml_check|7" ] && ok "without jq the same record is written and read" || bad "no-jq record differs: $got"
fi
case "$(cmd_loop status 2>/dev/null)" in *"resume-test"*"/20"*|*"resume-test"*"/2 "*) ok "loop status shows the saved cap" ;; *) bad "loop status lost the cap: $(cmd_loop status 2>&1)" ;; esac

# Loops saved in the older line format: resumable when whole, refused when a value was cut.
old_loop() { # <id> <check>
  mkdir -p "$OSRC_HOME/loops/$1"; printf 'max_turns\n' > "$OSRC_HOME/loops/$1/state"; echo 1 > "$OSRC_HOME/loops/$1/attempt"
  printf 'task: old: task\ncheck: %s\nmodel: fake\nmax: 1\nmax-minutes: 0\nverb: edit\nworktree: 0\nstarted: 1\n' "$2" > "$OSRC_HOME/loops/$1/meta"
}
old_loop old-one 'true'
( cmd_loop resume old-one --max 2 ) >/dev/null 2>&1
[ "$(cat "$OSRC_HOME/loops/old-one/state")" = success ] && [ "$(_loop_meta_get "$OSRC_HOME/loops/old-one" task)" = "old: task" ] \
  && ok "a loop saved by an older version still resumes" || bad "old loop did not resume"
n=0
for c in "$(printf 'true\nfalse')" "$(printf 'true\nmax: 5')"; do
  n=$((n+1)); old_loop "old-cut$n" "$c"; : > "$DELEGATE_LOG"
  out="$( ( cmd_loop resume "old-cut$n" --max 2 ) 2>&1 )" && bad "an old multi-line check was resumed in part"
  case "$out" in *"could not save whole"*) [ ! -s "$DELEGATE_LOG" ] && ok "an old record with a cut value is refused ($n)" || bad "delegate ran before the refusal" ;; *) bad "wrong refusal: $out" ;; esac
done

# ---------------------------------------------------------------------------------------------
# A killed loop has a way out, and a loop has one runner at a time (docs/STATE-MACHINES.md).
# ---------------------------------------------------------------------------------------------
kd="$OSRC_HOME/loops/killed-one"
bash -c 'src="$1" home="$2" del="$3"; set --; . "$src" >/dev/null 2>&1; export OSRC_HOME="$home"; SCRIPT_PATH="$del"; _new_job_id() { printf killed-one; }
  cmd_loop verify -m fake --max 3 --check "sleep 5.1; false" "get killed"' _ "$SRC" "$OSRC_HOME" "$SCRIPT_PATH" >/dev/null 2>&1 &
kp=$!
for _ in $(seq 100); do [ -f "$kd/attempt" ] && break; sleep 0.1; done
[ "$(_loop_state "$kd")" = running ] && ok "a live loop reads running" || bad "live loop reads '$(_loop_state "$kd")'"
out="$( ( cmd_loop resume killed-one --max 5 ) 2>&1 )" && bad "a live loop was resumed"
case "$out" in *"state: running"*) ok "a live loop cannot be resumed" ;; *) bad "live resume said: $out" ;; esac
kill -9 "$kp" 2>/dev/null; wait "$kp" 2>/dev/null
case "$(cmd_loop status)" in *"killed-one"*" interrupted "*) ok "a killed loop reads interrupted" ;; *) bad "killed loop status: $(cmd_loop status | grep killed-one)" ;; esac
_loop_meta_set "$kd" check true
( cmd_loop resume killed-one ) >/dev/null 2>&1
[ "$(cat "$kd/state")|$(cat "$kd/attempt")" = "success|1" ] && ok "a killed loop resumes at the attempt it never finished" || bad "resume after a kill: $(cat "$kd/state")|$(cat "$kd/attempt")"

old_loop old-dead true; echo running > "$OSRC_HOME/loops/old-dead/state"
[ "$(_loop_state "$OSRC_HOME/loops/old-dead")" = running ] && ok "an older loop without a saved process stays running while it is fresh" || bad "fresh old loop called dead"
touch -t 202601010000 "$OSRC_HOME/loops/old-dead"/* "$OSRC_HOME/loops/old-dead"
[ "$(_loop_state "$OSRC_HOME/loops/old-dead")" = interrupted ] && ok "after a day without a write it reads interrupted" || bad "stale old loop still running"

cd1="$OSRC_HOME/loops/claim-race"; mkdir -p "$cd1"; echo blocked > "$cd1/state"; : > "$TMP/wins"; cps=""
for _ in 1 2 3 4; do
  bash -c 'src="$1" home="$2" d="$3" w="$4"; set --; . "$src" >/dev/null 2>&1; export OSRC_HOME="$home"; _loop_claim "$d" && { echo won >> "$w"; sleep 4; }' _ "$SRC" "$OSRC_HOME" "$cd1" "$TMP/wins" >/dev/null 2>&1 & cps="$cps $!"
done
wait $cps
[ "$(grep -c won "$TMP/wins")" = 1 ] && ok "of four resumes at once, one runs" || bad "$(grep -c won "$TMP/wins") claims won"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
