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
job() {
  jd="$OSRC_JOBS/$1"
  mkdir -p "$jd"
  printf '{"id":"%s","verb":"explore","lane":"%s","model":"stub"}\n' "$1" "$2" > "$jd/meta.json"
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
job refused cc
if OSRC_TOKEN_CAP=100 _supervise "$jd" 60 120 30 -- touch "$T/ran"; then exit 1; fi
[ ! -f "$T/ran" ]
grep '^token-cap-refused:.*cx' "$jd/reason"
job one cx
_token_arm "$jd" x explore --spend-ok task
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
cat > "$T/resume" <<'SH'
#!/usr/bin/env bash
echo "$OSRC_TOKEN_CAP $OSRC_TOKEN_CARRY $OSRC_TOKEN_FROM $*" > "$HOME/resumed"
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
jq -e '.park_trigger=="overshoot" and .used==1200' "$jd/tokencap.json"
echo 'PASS supervised overshoot stops the delegate'
pd="$OSRC_HOME/plans/demo"
mkdir -p "$pd/tasks"
printf '{"name":"demo","token_cap":1000}\n' > "$pd/plan.json"
printf '{"id":"t1","state":"running","job":"first"}\n' > "$pd/tasks/t1.json"
if _plan_can_claim demo; then exit 1; fi
job first cx
echo demo/t1 > "$jd/task_ref"
_token_arm "$jd" x explore task
thread 3
usage 500 50
_token_poll "$jd" ""
_plan_can_claim demo
job second cx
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
