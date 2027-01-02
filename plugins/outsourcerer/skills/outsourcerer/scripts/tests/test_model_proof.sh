#!/usr/bin/env bash
set -eo pipefail
S="$(cd "$(dirname "$0")/.." && pwd)"
. "$S/tests/clean_env.sh"
. "$S/tests/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
. "$S/outsourcerer.sh" >/dev/null
set -eo pipefail
trap 'echo "stopped at line $LINENO: $BASH_COMMAND" >&2' ERR
have() { [ "$1" = jq ] || [ "$1" = python3 ]; }
_fleet_cc_peer_observations() { echo '[]'; }
_external_session_observations() { echo "$1"; }
_job_child=1
export OSRC_JOB_DIR="$OSRC_JOBS/proof"
mkdir -p "$OSRC_JOB_DIR"
jd="$OSRC_JOB_DIR"
echo '{"model":"neon","actual_model":"gemini-4-neon-high","id":"proof","provider":"gm","started":1}' > "$jd/meta.json"
echo 0 > "$jd/exit"
fleet() { _fleet_snapshot_collect | jq -e ".items[] | select(.job_id==\"proof\") | $1" >/dev/null; }
fleet '.requested_model=="neon" and .observed_model=="unknown"'
echo 'PASS route alone is unknown'
(
  set +e
  _osrc_ols_tmux_live() { :; }
  _owned_live_state() { echo live; }
  _session_registry_last_event() { echo '{"model":"neon","resolved_model":"route"}'; }
  osrc_remote_state() { echo live; }
  _osrc_lane_moving() { :; }
  OSRC_HOME="$HOME/card-fixtures"
  mkdir -p "$OSRC_HOME/remote"
  cp "$jd/meta.json" "$OSRC_HOME/remote/proof.json"
  for kind in job session remote; do
    "_osrc_hub_lane_$kind" proof | jq -e '.model=="requested neon"' || echo "$kind" >>"$HOME/bad"
  done
  _status_line proof | grep -F 'requested neon' || echo status >>"$HOME/bad"
  echo '{"observed_model":"seen","model":"neon"}' > "$OSRC_HOME/remote/proof.json"
  _osrc_hub_lane_remote proof | jq -e '.model=="seen"' || echo observed >>"$HOME/bad"
  echo '{"branch":"b","vehicle":"claude"}' > "$OSRC_HOME/remote/proof.json"
  _osrc_hub_lane_remote proof | jq -e 'has("model")|not' || echo invented >>"$HOME/bad"
  # Finished work carries the same label, from either history reader.
  OSRC_JOBS="$OSRC_HOME/jobs"; OSRC_SESSION_REGISTRY="$OSRC_HOME/registry"; unset _OSRC_HUB_MEMO
  mkdir -p "$OSRC_JOBS/asked" "$OSRC_JOBS/proven"
  echo '{"id":"asked","model":"neon","observed_model":"unknown"}' > "$OSRC_JOBS/asked/meta.json"
  echo '{"id":"proven","model":"neon","observed_model":"seen"}' > "$OSRC_JOBS/proven/meta.json"
  printf '%s\n' '{"session_id":"s1","ts":"2027-01-01T10:00:00Z","event":"start","model":"neon"}' '{"session_id":"s1","ts":"2027-01-01T10:05:00Z","event":"end","model":"","requested_model":""}' \
    '{"session_id":"s2","ts":"2027-01-01T10:00:00Z","event":"start","requested_model":"neon","model":"neon"}' '{"session_id":"s2","ts":"2027-01-01T10:05:00Z","event":"start","model":"opus"}' \
    '{"session_id":"s3","ts":"2027-01-01T10:00:00Z","event":"start","observed_model":"seen"}' '{"session_id":"s3","ts":"2027-01-01T10:05:00Z","event":"end","observed_model":"unknown"}' > "$OSRC_SESSION_REGISTRY"
  rows="$(_osrc_hub_history_cands_fast)"
  for want in 'asked|job|.*|requested neon|' 'proven|job|.*|seen|' 's1|registry|.*|requested neon|' 's2|registry|.*|requested opus|' 's3|registry|.*|seen|'; do
    grep -q "^$want" <<<"$rows" || echo "history $want" >>"$HOME/bad"
  done
  mkdir -p "$OSRC_HOME/owners/lead"; : > "$OSRC_HOME/owners/lead/asked"; : > "$OSRC_HOME/owners/lead/s2"
  for reader in fast plain; do
    [ "$reader" = fast ] || unset -f _osrc_hub_history_cands_fast
    _osrc_hub_history_lanes lead "" 0 | jq -e 'map(.model) | sort == ["requested Opus","requested neon"] or sort == ["requested neon","requested opus"]' >/dev/null || echo "lanes $reader" >>"$HOME/bad"
  done
  [ "$(_osrc_hub_model_label 'requested claude-opus-5-5')" = 'requested Opus 5.5' ] || echo name >>"$HOME/bad"
  # Callers that load the hub alone get the label too.
  bash -euc '. "$1"; [ -n "$_OSRC_MODEL_LABEL_JQ" ]' _ "$S/lib/hub.sh" || echo alone >>"$HOME/bad"
  jq -ner "$_OSRC_MODEL_LABEL_JQ"'{model:("m"*60)}|card_model|startswith("requested ") and length==48' || echo length >>"$HOME/bad"
  if [ -f "$HOME/bad" ]; then cat "$HOME/bad"; exit 1; fi
)

cat > "$OSRC_TEST_ROOT/bin/agy" <<'STUB'
#!/bin/bash
if [ "$1" = --help ]; then
  if [ "$MODE" != old ]; then echo '--output-format (text, json, stream-json)' >&2; fi
  exit 0
fi
if [ "$MODE" = old ]; then
  case "$*" in *--output-format*) exit 80 ;; esac
  echo 'legacy response'
  exit 0
fi
case "$*" in *'--output-format stream-json'*) ;; *) exit 81 ;; esac
if [ "$MODE" = retry ]; then
  echo "$*" >> "$FIXTURE.calls"
  case " $* " in
    *" --effort "*) ;;
    *) cat "$FIXTURE.success"; exit 0 ;;
  esac
fi
cat "$FIXTURE"
exit "$STATUS"
STUB
chmod +x "$OSRC_TEST_ROOT/bin/agy"
_keycard_exec() { shift; "$@"; }
export FIXTURE="$jd/events" MODE=new STATUS=0
AGY_ENV_ARGS=(-u GEMINI_API_KEY -u GOOGLE_API_KEY)
atok=gemini-4-neon-high wrapped=hello _await=5s _aerr="$jd/err"
attempt() { _agy_attempt >"$jd/out" 2>"$jd/receipt"; }
stream() {
  printf '{"event":"init","init":{"model":"%s"}}\n' "$1"
  echo '{"event":"step_update","step_update":{"step_index":1,"text_delta":"OSRC::PRO"}}'
  echo '{"event":"step_update","step_update":{"step_index":1,"text_delta":"GRESS live\n"}}'
  echo '{"event":"result","result":{"response":"OSRC::PROGRESS work","usage":{"output_tokens":5}}}'
}
stream "$atok" > "$FIXTURE"
attempt
grep -qx 'OSRC::PROGRESS work' "$jd/out"
grep -q 'step in progress' "$jd/receipt"
grep -qx 'OSRC::PROGRESS live' "$jd/receipt"
fleet '.model_check=="match" and .observed_model=="gemini-4-neon-high"'
echo 'PASS match and progress'
stream gemini-4-carbon-low > "$FIXTURE"
attempt
grep -q 'WARNING MODEL DRIFT.*gemini-4-neon-high.*gemini-4-carbon-low' "$jd/receipt"
fleet '.model_check=="mismatch" and .model_target=="gemini-4-neon-high" and .observed_model=="gemini-4-carbon-low"'
_fleet_ls_group "$(_fleet_snapshot_collect)" managed Managed | grep 'WARNING MODEL DRIFT: gemini-4-neon-high -> gemini-4-carbon-low' >/dev/null
OSRC_LOOP_RUN_ID=proof OSRC_TASK_CLASS=code OSRC_REPO_KEY=123 record_ledger antigravity-agy neon mid auto task 0 gm subscription
jq -e '.model=="neon" and .observed_model=="gemini-4-carbon-low" and .model_check=="mismatch"' "$OSRC_LEDGER" >/dev/null
echo '{"head_sha":"head"}' > "$jd/worktree.json"
record_outcome completed_unverified "" "" proof gm neon code 123
_verdict_job proof 0 head "" 0
jq -es 'any(.[]; .run_id=="proof" and .outcome=="passed" and .model=="gemini-4-carbon-low")' "$(_outcomes_current)" >/dev/null
[ "$(_verdict_ran proof)" = $'gm\tgemini-4-carbon-low\tcode' ]
echo 'PASS mismatch in receipt, fleet and both verdicts'
echo '{"event":"result","result":{"response":"model: neon","usage":{"output_tokens":1}}}' > "$FIXTURE"
attempt
fleet '.observed_model=="unknown" and .model_check=="unknown"'
echo '{"event":"result","result":{"response":"","error":"RESOURCE_EXHAUSTED 429"}}' > "$FIXTURE"
STATUS=1
rc=0; attempt || rc=$?
[ "$rc" = 1 ] && grep -q RESOURCE_EXHAUSTED "$jd/receipt" || exit 1
[ ! -s "$jd/out" ]
MODE=old STATUS=0
attempt
grep -qx 'legacy response' "$jd/out"
fleet '.observed_model=="unknown"'
echo 'PASS unreadable, quota, empty answer and old CLI'
echo '{"type":"result","modelUsage":{"claude-opus-4-8":{"outputTokens":3}}}' > "$jd/out.log"
_cc_stream_proof fable 2>"$jd/receipt"
fleet '.model_check=="mismatch" and .observed_model=="claude-opus-4-8"'
echo '{"type":"result","modelUsage":{"claude-opus-4-8":{},"claude-fable-5":{}}}' > "$jd/out.log"
_cc_stream_proof fable 2>"$jd/receipt"
fleet '.model_check=="mixed"'
echo '{"run_id":"proof","lane":"cc","model":"fable","model_check":"mixed"}' >> "$OSRC_LEDGER"
if _verdict_ran proof; then exit 1; fi
_swarm_record_route other
fleet '.observed_model=="unknown" and .model_check=="unknown"'
echo 'PASS Claude usage, mixed verdict and route reset'

failures=0
check() {
  if "$@" >/dev/null; then echo "PASS $*"; else echo "FAIL $*"; failures=$((failures+1)); fi
}
MODE=new
atok=gemini-3.8-flash
aeffflag=(--effort medium)
pair() {
  stream "$atok-$1" > "$FIXTURE"
  attempt && jq -e --arg state "$2" '.model_check==$state' "$jd/meta.json"
}
check pair medium match
check pair high mismatch
check pair medium-extra mismatch
echo '{"type":"result","modelUsage":{"claude-opus-4-8[1m]":{}}}' > "$jd/out.log"
_cc_stream_proof opus 2>"$jd/receipt"
check fleet '.model_check=="match" and .observed_model=="claude-opus-4-8[1m]"'
echo '{"type":"result","modelUsage":{"claude-opus-4-8":{},"claude-opus-4-8[1m]":{}}}' > "$jd/out.log"
_cc_stream_proof opus 2>"$jd/receipt"
check fleet '.model_check=="match"'
nojq() { (have() { false; }; _cc_verify_model opus '{}' 2>&1) | grep -i 'unknown: jq'; }
check nojq
echo '{"type":"result","modelUsage":{"bad key":{},"claude-haiku-4-5":{}}}' > "$jd/out.log"
_cc_stream_proof opus 2>"$jd/receipt"
check grep -i unknown "$jd/receipt"
check grep haiku "$jd/receipt"
check fleet '.model_check=="unknown" and .observed_model=="unknown"'
family() {
  _model_proof opus "claude-opus-4-8 $1" modelUsage "$1"
  [ "$(_swarm_known_family "$(_swarm_lane_model proof)" || echo unknown)" = "$2" ]
}
check family claude-haiku-4-5 anthropic
check family gemini-4-neon-high unknown
_swarm_record_route neon
snap="$(_fleet_snapshot_collect)"
check grep -F 'requested neon' <<<"$(_fleet_ls_group "$snap" managed Managed)"
check grep -F 'requested neon' <<<"$(_heartbeat_line "$(jq '.items[].state="working"' <<<"$snap")")"
hub_label() (
  have() { [ "$1" = t3 ] || command -v "$1" >/dev/null; }
  _t3_external() { echo '[{"requested_model":"opus","observed_model":"unknown","session_id":"t3"}]'; }
  _osrc_hub_also() { echo '[]'; }
  _osrc_hub_limits_cached() { echo '[]'; }
  _osrc_hub_cc_rows() { :; }
  _osrc_inventory() { :; }
  _osrc_hub_export_run | jq -e '.also[].model=="requested opus"'
)
check hub_label
for i in 1 2 3; do
  mkdir "$OSRC_JOBS/opus$i"
  echo '{"model_check":"match","observed_model":"claude-opus-4-8"}' > "$OSRC_JOBS/opus$i/meta.json"
  echo '{"head_sha":"head"}' > "$OSRC_JOBS/opus$i/worktree.json"
  record_outcome completed_unverified "" "" "opus$i" cc opus code 123
  printf '{"run_id":"opus%s","lane":"cc","model":"opus","model_check":"match","observed_model":"claude-opus-4-8"}\n' "$i" >> "$OSRC_LEDGER"
  _verdict_job "opus$i" 0 head "" 0
done
check grep -F 'HM|cc|opus|' <<<"$(_history_fold code 123 "$(_outcomes_current)")"
check grep -F $'cc\topus\t' <<<"$(_verdict_ran opus3)"

have() { [ "$1" = agy ] || [ "$1" = jq ] || [ "$1" = python3 ]; }
_agy_launch_prepare() { :; }
_agy_model_token() { echo "$RESOLVED_ID"; }
_with_preamble_render() { :; }
_build_prompt() { echo test; }
_catalog_path() { echo "$jd/catalog"; }
_agy_models_cache() { echo "$jd/cache"; }
REST=(test)
EFFORT=medium
RESOLVED_ID=gemini-4-neon-high
run_error() {
  STATUS="$1"
  printf '{"event":"init","init":{"model":"%s"}}\n' "$RESOLVED_ID" > "$FIXTURE"
  jq -cn --arg error "$2" --arg status "$1" '{event:"result",result:(
    {usage:{output_tokens:0}} + (if $error!="" then {error:$error} else {} end)
    + (if $status=="3" or $error=="" then {status:"ERROR"} else {} end))}' >> "$FIXTURE"
  rc=0
  delegate_gmnative auto >"$jd/out" 2>"$jd/receipt" || rc=$?
  [ "$MODE" != retry ] || return "$rc"
  [ "$rc" != 0 ] && jq -e '.observed_model=="unknown"' "$jd/meta.json"
}
check run_error 0 'timeout waiting for response'
check test "$rc" = 124
check grep 'Antigravity backend' "$jd/receipt"
check run_error 3 'print timeout after 1m0s with the turn still in progress'
check test "$rc" = 3
check grep 'Antigravity backend' "$jd/receipt"
check run_error 0 ''
check run_error 0 RESOURCE_EXHAUSTED
check grep RESOURCE_EXHAUSTED "$jd/receipt"
touch "$jd/catalog" "$jd/cache"
check run_error 0 'invalid model selection'
check test ! -f "$jd/catalog"
check test ! -f "$jd/cache"
RESOLVED_ID="$atok"
MODE=retry
stream "$atok-medium" > "$FIXTURE.success"
check run_error 0 '--effort is not supported for model'
check test "$rc" = 0
check test "$(wc -l < "$FIXTURE.calls")" -eq 2
check grep -q -- '--effort medium' "$FIXTURE.calls"
check jq -e '.model_check=="mismatch"' "$jd/meta.json"
check grep 'retrying once' "$jd/receipt"
cancel() (
  export TMPDIR="$jd"
  local status=0
  ( _agy_attempt_cancel ) || status=$?
  [ "$status" = 143 ] || return 1
  ! compgen -G "$jd/osrc-agy.*" >/dev/null
)
_agy_attempt_cancel() {
  _AGY_ACTIVE_ERR="$(mktemp "$jd/osrc-agy.XXXXXX")"
  _aerr="$_AGY_ACTIVE_ERR"
  _keycard_exec() { kill -TERM "$cancel_pid"; }
  sh -c 'echo "$PPID"' > "$jd/pid"
  read -r cancel_pid < "$jd/pid"
  trap '_agy_delegate_abort 143' TERM
  _agy_attempt
}
check cancel
[ "$failures" = 0 ]
