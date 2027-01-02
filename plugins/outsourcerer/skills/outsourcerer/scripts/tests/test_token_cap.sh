#!/usr/bin/env bash
# Synthetic usage only. Exercise the same supervisor as background jobs.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T" OSRC_HOME="$T/home" OSRC_POLL=1
mkdir -p "$OSRC_HOME"
. "$DIR/../outsourcerer.sh" >/dev/null 2>&1
set -e
export OSRC_JOBS="$OSRC_HOME/jobs" OSRC_LEDGER="$OSRC_HOME/ledger.jsonl"
mkdir -p "$OSRC_JOBS"
_osrc_cashcap_argv bg --token-cap 500k edit task
[ "$OSRC_TOKEN_CAP" = 500000 ]
[ "${_OSRC_CC_ARGV[*]}" = 'bg edit task' ]
unset OSRC_TOKEN_CAP OSRC_TASK_REF OSRC_TOKEN_PLAN
(
  _osrc_cashcap_argv plan start demo list --token-cap=2m
  [ "${_OSRC_CC_ARGV[*]}" = 'plan start demo list --token-cap=2000000' ]
  [ -z "${OSRC_TOKEN_CAP:-}" ]
  cmd_plan_start() { jq -e '.token_cap==2000000' <<<"$_plan_options"; }
  _plan_start_checked demo list --token-cap 2m
)
export CODEX_HOME="$HOME/.codex"
sessions="$CODEX_HOME/sessions/2027/01/01"
mkdir -p "$sessions"
[ "$(_token_number 2m)" = 2000000 ]
[ "$(_token_number 500000)" = 500000 ]
if ( _osrc_cashcap_argv bg --token-cap 0 edit x ); then exit 1; fi
if ( _osrc_cashcap_argv run --token-cap 20 x ); then exit 1; fi
if ( osrc_lane_token_cap cc 1k ); then exit 1; fi
osrc_lane_token_cap cx 1k
[ "$(osrc_lane_token_cap)" = 'cx 1000' ]
echo 'PASS parsing, defaults and refusal'
(
  ps() { return 1; }
  if OSRC_TOKEN_CAP=100 _token_preflight cx 2>"$T/platform"; then exit 1; fi
  grep -q 'process group' "$T/platform"
  OSRC_HOME="$T/uncapped"
  _token_preflight cx
)
case "$OSTYPE" in msys*|cygwin*|win32*)
  if OSRC_TOKEN_CAP=100 _token_preflight cx; then exit 1; fi
  echo 'PASS Windows refuses capped launches'
  exit 0 ;;
esac
job() {
  jd="$OSRC_JOBS/$1"
  mkdir -p "$jd"
  printf '{"id":"%s","verb":"explore","lane":"%s","model":"stub","cwd":"%s"}\n' "$1" "$2" "$T" > "$jd/meta.json"
  : > "$jd/out.log"
}
thread() {
  thread_id="00000000-0000-0000-0000-00000000000$1"
  rollout="$sessions/rollout-test-$thread_id.jsonl"
  printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread_id" >> "$jd/out.log"
}
usage() {
  printf '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":%s,"cached_input_tokens":70,"output_tokens":%s}}}}\n' "$1" "$2" >> "$rollout"
}
export OSRC_JOB_VERB=explore
failures=0
check_failure() { echo "FAIL $1"; failures=$((failures+1)); }
(
  job survivor cx
  echo '{"final":true,"in_tokens":1,"out_tokens":1}' > "$jd/tokencap.json"
  echo 123 > "$jd/pgid"
  : > "$jd/cancel-requested"
  _osrc_job_group_left() { return 0; }
  _token_finalize "$jd"
  _osrc_job_mark_canceled "$jd"
  [ -f "$jd/.token-unknown" ] && [ -f "$jd/kill-survivors-remain" ] && grep -q kill-survivors-remain "$jd/reason"
) || check_failure 'finalized with a live process group'
(
  job unreadable cx
  echo '{"final":true}' > "$jd/tokencap.json"
  echo 123 > "$jd/pgid"
  ps() { return 1; }
  _token_finalize "$jd"
  [ -f "$jd/.token-unknown" ]
) || check_failure 'treated unreadable group as stopped'
(
  job isolated cx
  echo '{"final":true}' > "$jd/tokencap.json"
  echo 123 > "$jd/pid"
  _token_finalize "$jd"
  [ -f "$jd/.token-unknown" ]
) || check_failure 'finalized a launched job without a verified group'
(
  job hop cx
  echo 'or 2' > "$OSRC_HOME/lane-cash-caps"
  osrc_lane_billing() { echo metered; }
  _osrc_spend_ok() { return 0; }
  OSRC_JOB_DIR="$jd" OSRC_SPEND_OK=1 _osrc_spend_gate or stub "" failover
) && check_failure 'paid hop ignored standing cash cap'
(
  job paid or
  osrc_lane_billing() { echo metered; }
  _osrc_spend_ok() { return 0; }
  export OSRC_JOB_DIR="$jd"
  if _osrc_lane_spendable or stub; then exit 1; fi
  _osrc_cashcap_arm "$jd" -- x explore task || exit 1
  _osrc_lane_spendable or stub || exit 1
  echo 'or 1' > "$OSRC_HOME/lane-cash-caps"
  if _osrc_lane_spendable or stub; then exit 1; fi
  echo '{"source":"flag","applied":false,"cap":1,"lane":"cx"}' > "$jd/cashcap.json"
  if _osrc_lane_spendable or stub; then exit 1; fi
) || check_failure 'paid picker failed to match armed meter'
rm -f "$OSRC_HOME/lane-cash-caps"
(
  job plain cc
  mkdir -p "$OSRC_HOME/plans/plain"
  echo '{}' > "$OSRC_HOME/plans/plain/plan.json"
  echo plain/t1 > "$jd/task_ref"
  _plan_lock() { return 1; }
  _token_arm "$jd" x explore task
) || check_failure 'uncapped task needed plan lock'
(
  job queued cx
  mkdir "$jd/.resume.claim"
  echo waiting > "$jd/.resume.claim/job"
  job waiting cx
  echo launching > "$jd/status"
  echo "$$" > "$jd/resume-launch-pid"
  if _cap_recover_claim "$OSRC_JOBS/queued"; then exit 1; fi
  [ -d "$OSRC_JOBS/queued/.resume.claim" ] || exit 1
  echo 99999999 > "$jd/resume-launch-pid"
  _cap_recover_claim "$OSRC_JOBS/queued" || exit 1
  [ ! -d "$OSRC_JOBS/queued/.resume.claim" ]
) || check_failure 'launch without supervisor acknowledgment was not recoverable'
(
  job pending cx
  mkdir "$jd/.resume.claim"
  echo retry > "$jd/.resume.claim/job"
  echo interrupted/t1 > "$jd/task_ref"
  job retry cx
  echo 99999999 > "$jd/resume-started"
  pd="$OSRC_HOME/plans/interrupted"
  mkdir -p "$pd/tasks" "$pd/token-legs"
  echo '{"token_cap":100}' > "$pd/plan.json"
  echo '{"job":"pending","state":"held"}' > "$pd/tasks/t1.json"
  : > "$pd/token-legs/retry"
  _cap_recover_claim "$OSRC_JOBS/pending" || exit 1
  [ ! -e "$pd/token-legs/retry" ]
) || check_failure 'dead supervisor left an unarmed reservation'
job hop cc
if ( osrc_lane_billing() { echo subscription; }; OSRC_JOB_DIR="$jd" _osrc_spend_gate cx stub "" failover ); then check_failure "unarmed hop"; fi
echo '{"cap":0,"plan_cap":2000}' > "$jd/tokencap.json"
if ( osrc_lane_billing() { echo subscription; }; OSRC_JOB_DIR="$jd" _osrc_spend_gate cx stub "" failover ); then check_failure "plan meter missed standing job limit"; fi
for kind in cash token; do
  job "$kind-lost" cx
  jq --arg path "$T/lost" '.cwd=$path | .worktree=$path' "$jd/meta.json" > "$jd/new"
  mv "$jd/new" "$jd/meta.json"
  printf 'task\0' > "$jd/cashcap.argv"
  echo cx > "$jd/cashcap.provider"
  echo '{"parked":true,"spent_at_park":1,"used":1}' > "$jd/${kind}cap.json"
  if ( OSRC_CASHCAP_SELF=/usr/bin/true osrc_cashcap_resume "$kind-lost" "--$kind-cap" 2 ); then
    check_failure "$kind resumed outside lost checkout"
  fi
done
# A job that is canceled or refused before its worker exists used zero tokens, so its plan goes on.
for stop in cancel cash; do
  (
    set +e
    pd="$OSRC_HOME/plans/early-$stop"; mkdir -p "$pd/tasks"
    echo '{"token_cap":1000}' > "$pd/plan.json"
    job "early-$stop" cx
    echo "early-$stop/t1" > "$jd/task_ref"
    printf '{"id":"t1","state":"running","job":"early-%s"}\n' "$stop" > "$pd/tasks/t1.json"
    if [ "$stop" = cash ]; then _osrc_cashcap_arm() { _OSRC_CC_REFUSED=no; return 1; }
    else eval "real$(declare -f _token_arm)"; _token_arm() { real_token_arm "$@" && : > "$1/cancel-requested"; }; fi
    _supervise "$jd" 60 120 30 -- touch "$T/ran-early" >/dev/null 2>&1
    [ ! -e "$T/ran-early" ] && { [ "$stop" = cash ] || [ -f "$pd/token-legs/early-$stop" ]; } || exit 1
    OSRC_RUN_ID="early-$stop" OSRC_LEDGER_FORCE=1 OSRC_JOB_DIR="$jd" record_ledger codex stub capable explore "job:early-$stop" "" cx subscription
    _plan_can_claim "early-$stop" || exit 1
    [ "$stop" = cash ] || _token_status_json "$jd" | jq -e '.tokens_used==0' >/dev/null || exit 1
    rm -rf "$jd" "$pd/token-cache.json"   # after cleanup only the ledger knows
    _plan_can_claim "early-$stop"
  ) || check_failure "a job stopped before its worker ($stop) held its plan"
done
for stop in excluded worktree; do
  (
    set +e
    pd="$OSRC_HOME/plans/early-$stop"; mkdir -p "$pd/tasks"
    echo '{"token_cap":1000}' > "$pd/plan.json"
    job "early-$stop" cx; echo launching > "$jd/status"
    echo "early-$stop/t1" > "$jd/task_ref"
    printf '{"id":"t1","state":"running","job":"early-%s"}\n' "$stop" > "$pd/tasks/t1.json"
    _worktree_setup() { return 1; }; _exclude_active() { [ "$stop" = excluded ]; }; _exclude_hit() { EXCL_HIT=stub; }
    if [ "$stop" = worktree ]; then export OSRC_WORKTREE=1 OSRC_WORKTREE_REQUIRED=1; fi
    run_job "early-$stop" codex explore -m stub task >/dev/null 2>&1
    [ "$(cat "$jd/status")" = failed ] && _plan_can_claim "early-$stop" || exit 1
    rm -rf "$jd" "$pd/token-cache.json"
    _plan_can_claim "early-$stop"
  ) || check_failure "a job refused before its supervisor ($stop) held its plan"
done
job refused cc
if OSRC_TOKEN_CAP=100 _supervise "$jd" 60 120 30 -- touch "$T/ran"; then exit 1; fi
[ ! -f "$T/ran" ]
grep '^token-cap-refused:.*cx' "$jd/reason"
for broken in '{"type":"event_msg","payload":{"type":"token_count","info":null}}' '{"type":"token_count",bad}' '{"type":"event_msg","payload":{"type":"token_count","info":{}}}'; do
  job broken-$RANDOM cx
  _token_arm "$jd" x explore task
  thread 7
  : > "$rollout"
  usage 400 0
  _token_poll "$jd" ""
  echo "$broken" >> "$rollout"
  if _token_meter finish "$jd"; then check_failure "stale final reading"; fi
done
job replaced cx
_token_arm "$jd" x explore task
thread 9
usage 100 10
_token_poll "$jd" ""
echo '{"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":2}}}}' >> "$rollout"
_token_poll "$jd" ""
[ ! -f "$jd/.token-unknown" ]
sed 's/input_tokens":100/input_tokens":900/' "$rollout" > "$rollout.changed"
mv "$rollout.changed" "$rollout"
if _token_meter finish "$jd" && jq -e '.used==110' "$jd/tokencap.json"; then check_failure "accepted replaced rollout"; fi
for reply in $'job 1200 1000\r' 'job 50 bad' 'job 20 100 extra' 'job 2 0' 'job 1 999999999999999999999999'; do
  job pipe-$RANDOM cx
  ( _token_meter() { echo "$reply"; }; _token_poll "$jd" "" ) || true
  [ -s "$jd/WRAPUP_NOW" ] || check_failure "ignored threshold or invalid pipe"
  if [ "$reply" = $'job 1200 1000\r' ]; then
    [ ! -f "$jd/.token-unknown" ]
  else
    [ -f "$jd/.token-unknown" ]
  fi
done
job canceled cx
thread 8
usage 400 0
(
  _supervise_run() {
    _token_arm "$jd" x explore task
    _token_poll "$jd" ""
    usage 600 0
    echo canceled > "$jd/status"
    return 130
  }
  _supervise "$jd" 1 2 3 || [ "$?" = 130 ]
)
jq -e '.used==600' "$jd/tokencap.json" || check_failure "stale cancellation"
job one cx
_token_arm "$jd" x explore --spend-ok task
( osrc_lane_billing() { echo subscription; }; OSRC_JOB_DIR="$jd" _osrc_spend_gate cx stub "" dispatch )
if ( OSRC_JOB_DIR="$jd" _osrc_spend_gate cc stub "" failover ); then check_failure "meter left cx"; fi
thread 1
printf '%s\n' '{"name":"Read"}' '{"name":"Write"}' '{"name":"Bash"}' >> "$jd/out.log"
usage 770 30
usage 100 1
_token_poll "$jd" ""
_token_poll "$jd" ""
[ "$(grep -c 'token-cap: job 800/1000' "$OSRC_HOME/lanes/events.jsonl")" = 1 ]
[ ! -f "$jd/WRAPUP_NOW" ]
usage 970 30
_token_poll "$jd" ""
[ -s "$jd/WRAPUP_NOW" ]
printf 'OSRC::WRAPUP\nLeft: test\nOSRC::WRAPUP_END\n' >> "$jd/out.log"
rc=0; _token_poll "$jd" "" || rc=$?
[ "$rc" = 3 ]
grep 'Left: test' "$jd/last.txt"
[ "$(_token_summary "$jd")" = "tokens 1000/1000" ]
OSRC_JOB_DIR="$jd" _osrc_cashcap_ledger_json | jq -e '.in_tokens==970 and .out_tokens==30 and .parked'
_job_json one | jq -e '.token_cap==1000 and .tokens_used==1000'
cmd_result one 2>"$T/result"
grep 'tokens 1000/1000' "$T/result"
if ( osrc_cashcap_resume one --token-cap 1000 ); then exit 1; fi
mkdir -p "$OSRC_JOBS/refusal"
echo failed > "$OSRC_JOBS/refusal/status"
echo token-cap-refused > "$OSRC_JOBS/refusal/reason"
cat > "$T/refuse" <<'SH'
#!/usr/bin/env bash
echo refusal > "$OSRC_JOBS/one/.resume.claim/job"
echo refusal
SH
chmod +x "$T/refuse"
if ( OSRC_CASHCAP_SELF="$T/refuse" osrc_cashcap_resume one --token-cap 2k ); then
  check_failure "detached refusal consumed resume"
fi
if [ -d "$jd/.resume.claim" ]; then
  check_failure 'dead supervisor stranded claim'
  ( run_job() { return 1; }; OSRC_CAP_PARENT=one _cap_run_job refusal ) || true
fi
[ ! -d "$jd/.resume.claim" ]
cat > "$T/resume" <<'SH'
#!/usr/bin/env bash
echo "$OSRC_TOKEN_CAP $OSRC_TOKEN_CARRY $OSRC_TOKEN_FROM $*" > "$HOME/resumed"
[ "$PWD" -ef "$HOME" ] || exit 1
: > "$OSRC_JOBS/one/.resume.claim/armed"
SH
chmod +x "$T/resume"
OSRC_CASHCAP_SELF="$T/resume" osrc_cashcap_resume one --token-cap 2k
[ "$(cat "$T/resumed")" = "2000 1000 one bg explore task" ]
if ( OSRC_CASHCAP_SELF="$T/resume" osrc_cashcap_resume one --token-cap 3k ); then exit 1; fi
osrc_lane_token_cap cx --clear
[ ! -s "$OSRC_HOME/lane-token-caps" ]
echo 'PASS maximum, cached input, warning, note, receipt and one resume'
job live cx
thread 2
usage 1100 100
cat > "$T/lane" <<'SH'
#!/usr/bin/env bash
printf '{"type":"thread.started","thread_id":"%s"}\n' "$1"
sleep 30
SH
rc=0
OSRC_TOKEN_CAP=1000 _supervise "$jd" 60 120 45 -- bash "$T/lane" "$thread_id" || rc=$?
[ "$rc" = 3 ]
[ "$(cat "$jd/status")" = blocked ]
grep '^token-cap-parked:' "$jd/reason"
if [ -s "$jd/pgid" ]; then
  jq -e '.park_trigger=="overshoot" and .used==1200' "$jd/tokencap.json"
else
  [ -f "$jd/.token-unknown" ]
  jq -e '.park_trigger=="overshoot" and .used==null' "$jd/tokencap.json"
fi
echo 'PASS supervised overshoot stops the delegate'
pd="$OSRC_HOME/plans/demo"
mkdir -p "$pd/tasks"
printf '{"name":"demo","token_cap":1000}\n' > "$pd/plan.json"
printf '{"id":"t1","state":"running","job":"first"}\n' > "$pd/tasks/t1.json"
if _plan_can_claim demo; then exit 1; fi
job first cx
live_meter() {
  echo running > "$jd/status"
  echo "$$" > "$jd/supervisor_pid"
  _osrc_start_utc "$$" "$jd/supervisor_pid_start"
}
live_meter
echo demo/t1 > "$jd/task_ref"
_token_arm "$jd" x explore task
thread 3
usage 500 50
_token_poll "$jd" ""
_plan_can_claim demo
echo 999999999 > "$jd/supervisor_pid"
if _plan_can_claim demo; then check_failure 'accepted dead supervisor'; fi
live_meter
echo wrong > "$jd/supervisor_pid_start.utc"
if _plan_can_claim demo; then check_failure 'accepted reused supervisor pid'; fi
live_meter
jq '.checked_at=1' "$jd/tokencap.json" > "$T/stale"
mv "$T/stale" "$jd/tokencap.json"
if _plan_can_claim demo; then check_failure 'accepted stale meter'; fi
_token_poll "$jd" ""
for folder in tasks token-legs; do
  mv "$pd/$folder" "$pd/saved"
  : > "$pd/$folder"
  if _plan_can_claim demo; then check_failure "ignored unreadable $folder"; fi
  if _token_meter poll "$jd"; then check_failure "meter ignored unreadable $folder"; fi
  rm "$pd/$folder"
  mv "$pd/saved" "$pd/$folder"
done
: > "$jd/cancel-requested"
if _plan_can_claim demo; then check_failure "accepted pending cancellation"; fi
rm "$jd/cancel-requested"
_token_poll "$jd" ""
job second cx
live_meter
echo demo/t2 > "$jd/task_ref"
printf '{"id":"t2","state":"running","job":"second"}\n' > "$pd/tasks/t2.json"
_token_arm "$jd" x explore task
thread 4
usage 400 50
_token_poll "$jd" ""
_token_poll "$OSRC_JOBS/first" ""
if _plan_can_claim demo; then exit 1; fi
for d in "$jd" "$OSRC_JOBS/first"; do
  [ -s "$d/WRAPUP_NOW" ]
  rc=0; OSRC_CASHCAP_GRACE=0 _token_poll "$d" "" || rc=$?
  [ "$rc" = 3 ]
  jq -e '.plan_used==1000 and .park_trigger=="grace"' "$d/tokencap.json"
done
printf '{"id":"t3","state":"done","job":"earlier"}\n' > "$pd/tasks/t3.json"
printf '{"name":"demo","token_cap":2000}\n' > "$pd/plan.json"
printf '{"run_id":"earlier","in_tokens":9}\n' > "$OSRC_LEDGER"
if _plan_can_claim demo; then exit 1; fi
printf '{"run_id":"earlier","in_tokens":900,"out_tokens":99}\n' > "$OSRC_LEDGER"
_plan_can_claim demo
jq -s . "$pd"/tasks/t*.json | _plan_records json demo | jq -e '.usage.tokens_used==1999 and .usage.token_cap==2000'
echo 'PASS unknown usage holds claims and combined usage parks both jobs'
job race cx
echo demo/t4 > "$jd/task_ref"
if ( _plan_lock() { return 1; }; _token_arm "$jd" x explore task ); then check_failure "armed without plan lock"; fi
[ -s "$pd/token-cache.json" ] || check_failure "no terminal cache"
jq -e '.terminal.first==550 and .terminal.second==450 and .ledger.receipts.earlier==999' "$pd/token-cache.json"
echo '{"run_id":"earlier","in_tokens":0,"out_tokens":1}' >> "$OSRC_LEDGER"
if _plan_can_claim demo; then check_failure "missed added ledger receipt"; fi
jq -e '.ledger.receipts.earlier==1000' "$pd/token-cache.json"
python3 -I - "$DIR/../lib/tokencap.py" "$pd" <<'PY' || check_failure 'terminal cache'
import runpy
import sys
from pathlib import Path

balance = runpy.run_path(sys.argv[1])["balance"]
pd = Path(sys.argv[2])
assert balance(pd, None) == (2000, [])
original = Path.open
def checked(path, *args, **kwargs):
    assert path.name not in ("tokencap.json", "ledger.jsonl") and path.parent.name != "tasks", path
    return original(path, *args, **kwargs)
Path.open = checked
assert balance(pd, None) == (2000, [])
unknown = pd.parent.parent / "jobs/first/.token-unknown"
unknown.touch()
if "first" not in balance(pd, None)[1]:
    print("FAIL cached terminal usage hid unknown marker")
    sys.exit(1)
PY
echo 'PASS ledger additions count once'

# A tiny two-commit repository. CI checks out one commit, so the history is built here.
git init -q "$T/repo"
for n in one two; do
  git -C "$T/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "$n"
done
git -C "$T/repo" worktree add -q -b cap-test "$T/tree" HEAD
base="$(git -C "$T/tree" rev-parse HEAD)"
echo unfinished > "$T/tree/change"
pd="$OSRC_HOME/plans/ship"
mkdir -p "$pd/tasks"
echo '{"name":"ship","token_cap":2000}' > "$pd/plan.json"
original="$(git -C "$T/tree" rev-parse HEAD^)"
for i in 1 2; do
  job old$i cx
  echo "ship/t$i" > "$jd/task_ref"
  echo "attempt$i" > "$jd/task_attempt"
  echo '{"final":true,"in_tokens":100,"out_tokens":0,"used":100,"parked":true,"plan":"ship"}' > "$jd/tokencap.json"
  jq -n --arg p "$T/tree" --arg s "$base" '{path:$p,branch:"cap-test",base_sha:$s,head_sha:$s}' > "$jd/worktree.json"
  jq '{cwd:.path,worktree:.path,branch,base_sha,lane:"cx",verb:"edit"}' "$jd/worktree.json" > "$jd/meta.json"
  mkdir -p "$(_task_dir ship t$i)"
  _att_add "$(_att_task_file ship t$i)" 1 previous "$base" 1 4
  jq -n --arg i "$i" --arg p "$T/tree" --arg b "$original" '{id:("t"+$i),shape:"ship",base_sha:$b,job:("old"+$i),jobs:[("old"+$i)],
    state:"held",hold:{generated:true,reason:"its worker is blocked and needs input (token-cap-parked: usage)"},
    attempt_token:("attempt"+$i),worktree:$p,branch:"cap-test"}' > "$pd/tasks/t$i.json"
  mkdir "$jd/.resume.claim"
done
resume_worker() (
  local i="$1" old="$OSRC_JOBS/old$1" wt="" wbr="" wbase="" _token_active=0
  cd "$T/repo" || exit 1
  _cap_resume_context "$old" || exit 1
  [ "$PWD" -ef "$T/tree" ] && [ -f change ] && [ "$OSRC_WORKTREE_REQUIRED" = 1 ] || exit 1
  job new$i cx
  _cap_bind new$i || exit 1
  echo "$OSRC_TASK_REF" > "$jd/task_ref"
  echo "$OSRC_TASK_ATTEMPT" > "$jd/task_attempt"
  run_job() {
    _cap_restore_job "$jd" || return 1
    jq --arg p "$PWD" '.cwd=$p' "$old/meta.json" > "$jd/meta.json"
    OSRC_TOKEN_FROM=old$i OSRC_TOKEN_CAP=2000 OSRC_TOKEN_CARRY=100 _token_arm "$jd" x edit task
  }
  _cap_run_job new$i
)
# The task changes hands between launch and arming. No reservation may leak.
jq '.job="moved"' "$pd/tasks/t1.json" > "$pd/moved"
echo '{"run_id":"moved","in_tokens":10,"out_tokens":0}' >> "$OSRC_LEDGER"
mv "$pd/tasks/t1.json" "$pd/saved"
mv "$pd/moved" "$pd/tasks/t1.json"
if resume_worker 1; then check_failure "attached over a different owner"; fi
[ ! -f "$pd/token-legs/new1" ] && [ ! -d "$OSRC_JOBS/old1/.resume.claim" ] || exit 1
mv "$pd/tasks/t1.json" "$pd/moved"
mv "$pd/saved" "$pd/tasks/t1.json"
mv "$OSRC_JOBS/new1" "$OSRC_JOBS/refused-owner"
mkdir "$OSRC_JOBS/old1/.resume.claim"
resume_worker 1 & a=$!
resume_worker 2 & b=$!
wins=0
wait "$a" && wins=$((wins+1))
wait "$b" && wins=$((wins+1))
[ "$wins" = 1 ] || { echo "FAIL $wins simultaneous resumes"; exit 1; }
for i in 1 2; do
  if [ -f "$pd/token-legs/new$i" ]; then
    jq -e --arg i "$i" '.state=="running" and .job==("new"+$i) and .jobs==[("old"+$i),("new"+$i)]' "$pd/tasks/t$i.json"
    jq -e .resumed "$OSRC_JOBS/old$i/tokencap.json"
  else
    [ ! -d "$OSRC_JOBS/old$i/.resume.claim" ]
    jq -e '.state=="held"' "$pd/tasks/t$i.json"
  fi
done
echo 'PASS checkout restored, one factory resume attached, other claim released'
(
  for i in 1 2; do
    [ -f "$pd/token-legs/new$i" ] || continue
    [ "$(cat "$OSRC_JOBS/new$i/worktree-owner")" = "old$i" ] || exit 1
    [ -s "$OSRC_JOBS/new$i/resume-started" ] || exit 1
    echo running > "$OSRC_JOBS/new$i/status"
    _cleanup_target_remove() { echo "$1"; }
    if cmd_cleanup "old$i" --force || cmd_cleanup "new$i" --force; then exit 1; fi
    if _cap_cleanup_owner "old$i"; then exit 1; fi
    echo done > "$OSRC_JOBS/new$i/status"
    echo 99999999 > "$OSRC_JOBS/new$i/resume-started"
    [ "$(cmd_cleanup "new$i" --force)" = "old$i" ] || exit 1
    [ "$(cmd_cleanup "old$i" --force)" = "old$i" ] || exit 1
    [ "$(_cap_cleanup_owner "new$i")" = "old$i" ] || exit 1
    mkdir "$OSRC_JOBS/new$i/.resume.claim"
    echo last > "$OSRC_JOBS/new$i/.resume.claim/job"
    : > "$OSRC_JOBS/new$i/.resume.claim/armed"
    job last cx
    echo "old$i" > "$jd/worktree-owner"
    echo launching > "$jd/status"
    if cmd_cleanup "old$i" --force || cmd_cleanup "new$i" --force; then exit 1; fi
    echo done > "$jd/status"
    [ "$(cmd_cleanup last --force)" = "old$i" ] || exit 1
  done
) || check_failure 'cleanup lost active continuation'
(
  pd="$OSRC_HOME/plans/cash"
  mkdir -p "$pd/tasks"
  echo '{"name":"cash"}' > "$pd/plan.json"
  job dollars or
  old="$jd"
  cp "$OSRC_JOBS/old1/worktree.json" "$old/worktree.json"
  jq '.lane="or"' "$OSRC_JOBS/old1/meta.json" > "$old/meta.json"
  echo cash/t1 > "$old/task_ref"
  echo attempt1 > "$old/task_attempt"
  echo '{"applied":true,"parked":true,"spent_at_park":2}' > "$old/cashcap.json"
  mkdir "$old/.resume.claim"
  jq '.job="dollars" | .jobs=["dollars"] | .state="held" |
      .hold={generated:true,reason:"its worker is blocked and needs input (cash-cap-parked: spend)"}' \
    "$OSRC_HOME/plans/ship/tasks/t1.json" > "$pd/tasks/t1.json"
  cd "$T/repo"
  _cap_resume_context "$old"
  job raised or
  _cap_bind raised
  echo "$OSRC_TASK_REF" > "$jd/task_ref"
  echo "$OSRC_TASK_ATTEMPT" > "$jd/task_attempt"
  _cap_restore_job "$jd"
  jq --arg p "$PWD" '.cwd=$p' "$old/meta.json" > "$jd/meta.json"
  OSRC_CASH_CAP=5 OSRC_CASHCAP_CARRY=2 OSRC_CASHCAP_RESUME_FROM=dollars _osrc_cashcap_arm "$jd" -- x explore task
  mkdir -p "$(_task_dir cash t1)"
  if _cap_attach "$jd" "$old"; then check_failure "accepted unrecorded retry base"; exit 1; fi
  _att_add "$(_att_task_file cash t1)" 1 previous "$base" 1 4
  mv "$pd/tasks/t1.json" "$pd/recorded"
  jq 'del(.base_sha)' "$pd/recorded" > "$pd/tasks/t1.json"
  if _cap_attach "$jd" "$old"; then check_failure "accepted missing original base"; exit 1; fi
  mv "$pd/recorded" "$pd/tasks/t1.json"
  _token_arm "$jd" x explore task
  jq -e '.resumed' "$old/cashcap.json"
  jq -e '.state=="running" and .jobs==["dollars","raised"] and .job=="raised"' "$pd/tasks/t1.json"
  [ "$PWD" -ef "$T/tree" ] && [ -f change ]
)
echo 'PASS cash and token resumes keep the original factory checkout'
[ "$failures" = 0 ]
