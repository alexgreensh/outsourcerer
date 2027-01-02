#!/usr/bin/env bash
# Exercise default proof at the actual ship, session and remote boundaries, offline.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
S="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR%/}/proof-default.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" OSRC_HOME="$T/state" OSRC_JOBS="$T/jobs" OSRC_PROOF_NO_SEND=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
unset TMUX OSRC_LANE OSRC_PROOF_REQUIRE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
R="$T/repo"; mkdir -p "$HOME" "$OSRC_JOBS/j" "$R/.outsourcerer/guards" "$OSRC_HOME/remote" || exit 1
for file in jq-text perm land-guards proof proof-observe done remote; do . "$S/lib/$file.sh" || exit 1; done
. "$S/factory-land.sh" || exit 1
pass=0
python3 -I "$S/tests/hygiene_cases.py" Proof || exit 1
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { pass=$((pass+1)); echo "PASS: $1"; }
have() { command -v "$1" >/dev/null; }
die() { fail "$@"; }
_state_lock_acquire() { :; }; _state_lock_release() { :; }   # the engine is not loaded and nothing else writes here
report() { cmd_proof report --json; }
expect() {
  local out
  out="$(report)" && jq -e "$1" <<<"$out" >/dev/null || fail "$2 ($1) $out"
  ok "$2"
}
commit_fixture() { git -C "$R" add -A && git -C "$R" commit -qm "$1" || fail "fixture $1"; }
git -C "$R" init -q -b main || exit 1
echo base > "$R/app"
cat > "$R/.outsourcerer/guards/.proof-checks.json" <<'JSON'
[
  {"trigger":"app","check":"changed:tests/*","incident":"regression A"},
  {"trigger":"app","check":"contains:app:required","incident":"regression B"},
  {"trigger":"rare","check":"changed:manual","incident":"never seen"}
]
JSON
commit_fixture base
B="$(git -C "$R" rev-parse HEAD)"
_osrc_done_start plain "" "$R" || fail "pin session without contract"
osrc_done_set local "check:exit 0" "$R" || fail "pin session with contract"
git -C "$R" checkout -qb lane || exit 1
echo change >> "$R/app"
printf '$(touch SHOULD_NEVER_RUN)\n' > "$R/.outsourcerer/guards/.proof-checks.json"
commit_fixture READY
H="$(git -C "$R" rev-parse HEAD)"

# Keep the real factory evaluation, success/failure routing, and atomic evidence writer.
_plan_dir() { echo "$T/plan"; }
_task_get() { jq -cn --arg wt "$R" --arg base "$B" --arg c "$CHECK" --arg s "$SHAPE" \
  '{job:"j",worktree:$wt,base_sha:$base,shape:$s,check:$c}'; }
_task_update() { return 0; }
_plan_lock() { :; }; _plan_unlock() { :; }   # one process, so nothing else can hold the plan
_crew_worktree_clean() { git -C "$1" diff --quiet HEAD; }
_factory_scan_range() { return 1; }
_crew_check() { echo "$SUMMARY" > "$3"; return "$EXIT_CODE"; }
_check_signature() { cat; }
echo done > "$OSRC_JOBS/j/status"
CHECK="unit"; SHAPE=ship; SUMMARY="1 passed, 0 failed"; EXIT_CODE=0
mkdir -p "$T/plan/tasks"; echo "{}" > "$T/plan/plan.json"; for tid in t1 t2 t3 t4 t5 scout timeout; do
  _task_get | jq --arg id "$tid" '.id=$id' > "$T/plan/tasks/$tid.json"
done
_factory_done_check demo t1 || fail "incident blocked a passing ship"
jq -e --arg h "$H" '.verdict=="done" and .head_sha==$h' "$T/plan/tasks/t1/evidence.json" >/dev/null || fail evidence
expect '.mode=="observe" and .week_ends-.first_seen==604800 and .would_stop==1 and
  .false_alarm_percent==null and .unreviewed==1 and
  (.observations[0] | .subject=="demo/t1" and .head=="'"$H"'" and .base=="'"$B"'" and
  .result=="0" and [.checks[].status]==["miss","miss","unmatched"])' "base rules flag both misses without blocking ship"
_factory_done_check demo t1 >/dev/null || fail retry
[ ! -e "$R/SHOULD_NEVER_RUN" ] && [ ! -e SHOULD_NEVER_RUN ] || fail "executed lane text"
expect '.handins==1' "duplicate evaluation counts once"
echo result > "$OSRC_JOBS/j/last.txt"
SHAPE=scout; _factory_done_check demo scout >/dev/null || fail scout
expect '.handins==1' "scouts excluded"
SHAPE=ship; CHECK=""
_factory_done_check demo t2 >/dev/null || fail "missing check blocked"
CHECK=unit; SUMMARY="0 passed, 1 failed"
_factory_done_check demo t3 >/dev/null || fail "summary blocked"
EXIT_CODE=124
if _factory_done_check demo timeout >/dev/null; then fail "lost existing contract failure"; fi
expect '[.observations[].result]==["0","missing","summary","124"]' "no check, swallowed failure and timeout recorded separately"
cmd_proof mark 1 false-alarm || fail mark
cmd_proof mark 2 real || fail mark
expect '.would_stop==4 and .false_alarms==1 and .real==1 and .false_alarm_percent==50 and .unreviewed==2' "rate uses only reviewed flags"
if OSRC_LANE=worker cmd_proof mark 2 false-alarm 2>/dev/null; then fail "lane self-review"; fi
grep -q 'regression A' <<<"$(cmd_proof report)" || fail "report missing incident"
ok "human report explains the stop and lanes cannot label their own work"

osrc_proof_handin plain fp || fail "first hand-in blocked"
osrc_proof_handin plain fp2 || fail "second hand-in blocked"
if osrc_proof_required plain; then fail "observation enabled enforcement"; fi
[ ! -f "$OSRC_HOME/proof/plain/rounds.json" ] && [ ! -f "$OSRC_HOME/proof/plain/SENDBACK.md" ] || fail "charged rounds"
expect 'any(.observations[]; .subject=="plain" and .head=="'"$H"'" and .result=="missing")' "plain session pins its head without opting into the gate"
_osrc_done_check_run local "$R" 'exit 0' 'check:exit 0' || fail probe
osrc_proof_handin local first || fail "contract hand-in blocked"
expect 'any(.observations[]; .stage=="contract" and .head=="'"$H"'" and .result=="0" and .verdict=="flagged")' "session contract recorded against the checked head"
# Mock only the fetch and the review service. No network and no automatic test discovery.
git clone -q --local --bare "$R" "$OSRC_HOME/remote/cloud.git" || fail "bare fixture"
_osrc_lane_cache() { echo "$OSRC_HOME/remote/cloud.git"; }
_osrc_proof_remote_base() { echo "$B"; }
_osrc_review_enqueue() { echo "$2" > "$T/queued"; }
_osrc_review_settled() { return 1; }
jq -n --arg h "$H" '{head:$h}' > "$OSRC_HOME/remote/cloud.json"   # a poll saves the head first
_osrc_lane_check_and_enqueue cloud "$OSRC_HOME/remote/cloud.json" "$H" 1 || fail remote
[ "$(cat "$T/queued")" = "$H" ] || fail "missing proof prevented queue"
expect 'any(.observations[]; .stage=="ready" and .subject=="cloud" and .head=="'"$H"'" and .result=="missing" and .checks[0].status=="miss")' "unverified READY recorded and queued"

mkdir -p "$R/tests"; echo required >> "$R/app"; echo regression > "$R/tests/test"
commit_fixture fix
H2="$(git -C "$R" rev-parse HEAD)"
EXIT_CODE=0; SUMMARY="1 passed, 0 failed"
_factory_done_check demo t4 >/dev/null || fail "fixed head"
expect 'any(.observations[]; .subject=="demo/t4" and .head=="'"$H2"'" and .verdict=="passed" and [.checks[].status]==["pass","pass","unmatched"])' "both checks pass on a new exact head"
osrc_proof_handin local fp || fail "new head blocked"
expect 'any(.observations[]; .subject=="local" and .head=="'"$H2"'" and .result=="missing")' "earlier contract does not prove a later commit"
osrc_proof_observe push local "$R" "$H2" "$B" pending
expect '.handins==9 and (.observations | length)==10' "pushes stay visible outside the hand-in denominator"
if cmd_proof mark 10 real 2>/dev/null; then fail "marked a work in progress"; fi
OSRC_PROOF_REQUIRE=1
if osrc_proof_handin strict fp; then fail "explicit gate disabled"; fi
unset OSRC_PROOF_REQUIRE
[ -f "$OSRC_HOME/proof/strict/SENDBACK.md" ] || fail "existing gate lost sendback"
ok "explicit enforcement still works"

(
  . "$S/factory-tasks.sh" || exit 1
  _plan_lock() { return 0; }
  _plan_unlock() { return 0; }
  _task_event_full() { return 0; }
  _task_file() { echo "$T/$2.json"; }
  _task_get() { cat "$T/$2.json"; }
  for tid in t6 t7; do
    jq -cn --arg wt "$R" --arg b "$B" '{state:"running",shape:"ship",worktree:$wt,base_sha:$b,job:"j"}' > "$T/$tid.json"
  done
  _OSRC_FORCED_DONE=1 _task_update demo t6 '.state = "done"' || exit 1
  _task_update demo t7 '.state = "canceled"' || exit 1
) || fail "terminal task transitions"
expect 'any(.observations[]; .subject=="demo/t6" and .result=="forced" and .stage=="ship")
  and any(.observations[]; .subject=="demo/t7" and .result=="cancelled" and .stage=="aborted")' "forced and cancelled tasks leave evidence without inventing passes"

# Drive the real retirement boundary with distinct real commits and the same pinned rules.
i=2
while [ "$i" -lt 30 ]; do
  i=$((i+1)); echo "$i" >> "$R/readme"; commit_fixture "head $i"
  osrc_proof_observe ship demo/retire "$R" "$(git -C "$R" rev-parse HEAD)" "$B" 0
  if [ "$i" = 29 ]; then expect '.retired==[]' "29 distinct heads do not retire a rule"; fi
done
expect '.retired==[]' "30 heads on one day cannot retire a rule"
python3 -I - "$OSRC_HOME/proof/observations.sqlite3" <<'PY' || fail "age proof history"
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("UPDATE hits SET evaluated_at=evaluated_at-30*86400").rowcount > 0
PY
expect '[.retired[].incident]==["never seen"]' "only a never-fired rule retires at 30 distinct heads"
expect '.retired[0].reason | contains("30 days")' "retirement explains both limits"
echo rare > "$R/rare"; commit_fixture rare
_factory_done_check demo t5 >/dev/null || fail retired
expect '.observations[-1] | .checks[2].status=="retired" and .verdict=="passed"' "retired check stays quiet"
osrc_proof_observe ship demo/bad "$R" "$(git -C "$R" rev-parse HEAD)" "$H" 0
expect '.observations[-1].reasons==["cannot read base checks or diff"]' "invalid base policy is visible"
# Break the observer in isolation. A lane-supplied rule list must fail the base-rule assertion.
sed 's/rules = rules_at(directory, base)/rules = rules_at(directory, head)/' "$_OSRC_OBSERVER" > "$T/broken.py" || fail mutation
if (
  OSRC_HOME="$T/mutant"; _OSRC_OBSERVER="$T/broken.py"
  osrc_proof_observe ship demo/mutant "$R" "$H" "$B" 0
  expect '.observations[0].checks[0].status=="miss"' "must read pinned rules"
) > "$T/mutation.log" 2>&1; then fail "accepted head-supplied rules"; fi
grep -q 'cannot read base checks or diff' "$T/mutation.log" || fail "mutation failed for the wrong reason"
ok "suite catches a deliberate swap from base to head"
python3 -I "$S/tests/state_map.py" "$S/../../../../../docs/STATE-MACHINES.md" "$S" || fail "state map"
ok "state map matches observation writes"
echo "RESULT: $pass passed, 0 failed"
