#!/usr/bin/env bash
# test_outcome_map.sh — the outcome log tells the truth (lib/outcome_map.sh).
#   (a) _status_to_outcome: an operator cancel is abandoned/user_cancelled for any rc
#   (b) _outcome_refine_job on fixture job dirs: outside kill, agy print timeout, our own route
#       refusal, cancel race, and the older proxy_tls/empty-output refinements
#   (c) run_job's outcome tail (_record_job_outcome) on fixture job dirs: the recorded row
#   (d) interactive sessions: one row per run at stop or done, never two
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
LIB="$SCRIPT_DIR/../lib/outcome_map.sh"
[ -f "$SRC" ] && [ -f "$LIB" ] || { echo "FAIL: cannot find $SRC or $LIB"; exit 1; }
bash -n "$SRC" && bash -n "$LIB" || { echo "FAIL: bash -n"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP/home"; export HOME="$TMP"; mkdir -p "$OSRC_HOME"
cleanup() { rm -rf "$TMP"; }; trap cleanup EXIT
. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
pair() { printf '%s|%s' "${1%%$'\t'*}" "${1#*$'\t'}"; }
s2o() { pair "$(_status_to_outcome "$1" "$2")"; }
expect() { [ "$2" = "$3" ] && ok "$1 -> $3" || bad "$1 -> '$2', want '$3'"; }

# === (a) the coarse map ===========================================================================
for rc in 143 137 0 1; do expect "status canceled rc $rc" "$(s2o canceled "$rc")" "abandoned|user_cancelled"; done
expect "status done? rc 2" "$(s2o 'done?' 2)" "completed_unverified|"
expect "status interrupted rc 130" "$(s2o interrupted 130)" "abandoned|user_cancelled"
expect "status failed rc 1" "$(s2o failed 1)" "blocked|provider_error"
expect "status timeout rc 124" "$(s2o timeout 124)" "abandoned|timeout"
expect "status running rc 1" "$(s2o running 1)" "blocked|provider_error"

# === (b) job-scoped refinement ===================================================================
JD="$TMP/jd"
mkjob() { rm -rf "$JD"; mkdir -p "$JD"; printf '%s' "${1:-}" > "$JD/out.log"; [ -z "${2:-}" ] || printf '%s\n' "$2" > "$JD/reason"; }
refine() { local m; m="$(_status_to_outcome "$1" "$2")"; pair "$(_outcome_refine_job "$JD" "$1" "$2" "${m%%$'\t'*}" "${m#*$'\t'}")"; }
AGY='AGY_ERROR: {"short_error":"print timeout after 5m0s with the turn still in progress; the response is partial","status":"DEADLINE_EXCEEDED","retryable":false,"reason":"print_timeout"}'

mkjob "working...\n"; expect "failed 143, no cancel record" "$(refine failed 143)" "abandoned|external_kill"
mkjob "working...\n"; expect "failed 137, no cancel record" "$(refine failed 137)" "abandoned|external_kill"
mkjob "" "canceled:operator"; expect "failed 143 after operator cancel (race)" "$(refine failed 143)" "abandoned|user_cancelled"
mkjob "" "canceled:operator"; expect "canceled 0 after operator cancel" "$(refine canceled 0)" "abandoned|user_cancelled"
mkjob "OSRC::DONE finished" "canceled:operator"; expect "done 0 after a cancel that missed" "$(refine done 0)" "completed_unverified|"
mkjob "$(printf 'partial answer\n%s\n' "$AGY")"; expect "failed 3 with agy print_timeout" "$(refine failed 3)" "abandoned|timeout"
mkjob "$(printf 'the model said: AGY_ERROR: {"reason":"print_timeout"}\n')"; expect "print_timeout quoted mid-line" "$(refine failed 3)" "blocked|provider_error"
mkjob "ERROR: [route-refused] claude-native lane has NO OS sandbox; 'research' is unsafe here."
expect "failed 1 with our route refusal" "$(refine failed 1)" "blocked|refused"
mkjob "Error: 500 upstream\n"; expect "failed 1, plain provider error" "$(refine failed 1)" "blocked|provider_error"
mkjob "x devin TLS handshake failed against a local proxy y"; expect "failed 1, proxy TLS hint" "$(refine failed 1)" "blocked|proxy_tls"
mkjob "" "empty-output"; expect "failed 1, empty-output diagnosis" "$(refine failed 1)" "blocked|empty-output"
mkjob "$AGY"; expect "timeout status keeps its own reason" "$(refine timeout 124)" "abandoned|timeout"
mkjob "ERROR: [route-refused] x"; expect "done? is never relabeled" "$(refine 'done?' 2)" "completed_unverified|"

# The refusal prefix reaches the user (and out.log) from the real lane functions.
out="$( (_route_refuse "lane X has NO OS sandbox") 2>&1 )"; rc=$?
[ "$rc" = 1 ] && grep -qE "$_OSRC_ROUTE_REFUSED_RE" <<<"$out" && ok "_route_refuse exits 1 with the anchored prefix" || bad "_route_refuse rc=$rc out='$out'"
for r in refused external_kill; do
  record_outcome abandoned "$r" "" "rid-enum-$r" dv m code 123 >/dev/null 2>&1
  grep -q "\"run_id\":\"rid-enum-$r\".*\"reason\":\"$r\"" "$(_outcomes_current)" && ok "enum keeps reason $r" || bad "enum dropped reason $r"
done

# === (c) run_job's outcome tail on fixture job dirs ===============================================
# run_job ends with `_record_job_outcome "$id" "$jd" "$sc" "$lane" "$id2"`; the source check pins
# that call, and the cases drive the same function against job dirs shaped like the real ones.
grep -q '^  _record_job_outcome "$id" "$jd" "$sc" "$lane" "$id2"' "$SRC" && ok "run_job records through _record_job_outcome" || bad "run_job does not call _record_job_outcome"
n="$(grep -c '_route_refuse "[a-z-]* lane has NO' "$SRC" "$SCRIPT_DIR/../lib/lane-opencode.sh" | awk -F: '{t+=$2} END {print t}')"
expect "no-sandbox research refusals that use _route_refuse" "$n" "4"
grep -q 'die "[a-z-]* lane has NO' "$SRC" "$SCRIPT_DIR/../lib/lane-opencode.sh" && bad "a no-sandbox refusal still uses bare die" || ok "no bare-die no-sandbox refusal left"
jrow() { # <id> <status> <rc> <out.log text> [reason-file]
  local jd="$OSRC_JOBS/$1"; mkdir -p "$jd"; printf '%s\n' "$2" > "$jd/status"; printf '%s\n' "$3" > "$jd/exit"
  printf '%s\n' "$4" > "$jd/out.log"; [ -z "${5:-}" ] || printf '%s\n' "$5" > "$jd/reason"
  _record_job_outcome "$1" "$jd" "$3" gm gemini-flash >/dev/null 2>&1
  cat "$OSRC_HOME"/outcomes-*.jsonl | jq -r --arg id "$1" 'select(.run_id==$id) | "\(.outcome)|\(.reason // "")|\(.lane)"' | tail -1
}
if have jq; then
  expect "job failed 143, outside SIGTERM" "$(jrow 20261205-000001-aaaaaaaaaaaa failed 143 'step 3 of 5')" "abandoned|external_kill|gm"
  expect "job failed 3, agy print timeout" "$(jrow 20261206-000002-aaaaaaaaaaaa failed 3 "$AGY")" "abandoned|timeout|gm"
  expect "job canceled 137 by the operator" "$(jrow 20261206-000003-aaaaaaaaaaaa canceled 137 '' canceled:operator)" "abandoned|user_cancelled|gm"
  expect "job failed 1, our route refusal" "$(jrow 20261207-000004-aaaaaaaaaaaa failed 1 "ERROR: [route-refused] claude-native lane has NO OS sandbox")" "blocked|refused|gm"
  expect "job failed 1, real provider error" "$(jrow 20261207-000005-aaaaaaaaaaaa failed 1 'Error: 500 upstream')" "blocked|provider_error|gm"
  expect "job done? rc 2" "$(jrow 20261207-000006-aaaaaaaaaaaa 'done?' 2 'all good')" "completed_unverified||gm"
else echo "SKIP: job rows (jq absent)"; fi

# === (d) interactive sessions =====================================================================
if have jq; then
  OSRC_SESSION_REGISTRY="$OSRC_HOME/sessions/registry.jsonl"; mkdir -p "${OSRC_SESSION_REGISTRY%/*}"
  # Start stamps come from the real clock, like the `end` events the code writes: a hardcoded
  # stamp sorts before every real `end` once the wall clock passes it, so a relaunch looked ended.
  # A relaunch of the same session waits for the next second so the run gets its own run_id.
  _last_start=""
  start_sess() {
    local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    while [ "$now" = "$_last_start" ]; do sleep 0.2; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; done
    _last_start="$now"
    printf '{"event":"start","session_id":"%s","provider":"cc","model":"m1","resolved_model":"m1","ts":"%s"}\n' "$1" "$now" >> "$OSRC_SESSION_REGISTRY"
  }
  srows() { cat "$OSRC_HOME"/outcomes-*.jsonl 2>/dev/null | jq -r 'select(.task_class=="session") | "\(.outcome)|\(.reason // "")|\(.lane)"'; }
  start_sess s-plain
  SESSION_NAME=s-plain _session_registry_end stop >/dev/null 2>&1
  expect "session stop, no done contract" "$(srows | tail -1)" "unknown||cc"
  SESSION_NAME=s-plain _session_registry_end stop >/dev/null 2>&1
  _session_outcome_record s-plain stop
  expect "second stop of the same run adds no row" "$(srows | wc -l | tr -d ' ')" "1"
  start_sess s-plain
  _session_outcome_record s-plain done
  expect "relaunch, supervise saw it done" "$(srows | tail -1)" "completed_unverified||cc"
  SESSION_NAME=s-plain _session_registry_end stop >/dev/null 2>&1
  expect "stop after a recorded done adds no row" "$(srows | wc -l | tr -d ' ')" "2"
  mkdir -p "$TMP/wd"; start_sess s-con
  osrc_done_set s-con "file:$TMP/wd/HANDIN" "$TMP/wd" >/dev/null 2>&1
  [ "$(osrc_done_state s-con)" = not-done ] || bad "fixture: done contract not set up ($(osrc_done_state s-con))"
  SESSION_NAME=s-con _session_registry_end stop >/dev/null 2>&1
  expect "stop with the done contract unmet" "$(srows | tail -1)" "abandoned|user_cancelled|cc"
  start_sess s-con; : > "$TMP/wd/HANDIN"
  SESSION_NAME=s-con _session_registry_end control-exit >/dev/null 2>&1
  expect "exit with the done contract met" "$(srows | tail -1)" "completed_unverified||cc"
  start_sess s-bad
  SESSION_NAME=s-bad _session_registry_end liveness-failed >/dev/null 2>&1
  expect "launch that never came up" "$(srows | tail -1)" "blocked||cc"
  _session_outcome_record s-never stop
  expect "never-started session writes nothing" "$(srows | wc -l | tr -d ' ')" "5"
  sids="$(cat "$OSRC_HOME"/outcomes-*.jsonl | jq -r 'select(.task_class=="session") | .run_id')"
  [ -n "$sids" ] && grep -qv '^sess-[0-9]*$' <<<"$sids" \
    && bad "session run_id carries text beyond a cksum" || ok "session run_id is a cksum (no name text)"

else echo "SKIP: session rows (jq absent)"; fi

early=20261228-000004-aaaaaaaaaaaa
mkdir -p "$OSRC_JOBS/$early"
echo "done" > "$OSRC_JOBS/$early/status"
printf '{"id":"%s","lane":"cc","actual_model":"actual"}\n' "$early" > "$OSRC_JOBS/$early/meta.json"
echo '{"head_sha":"h4"}' > "$OSRC_JOBS/$early/worktree.json"
_verdict_job "$early" 1 h4 "" 1
expect "route metadata alone leaves the check pending" "$(cat "$OSRC_JOBS/$early/.verdict-pending" 2>/dev/null)" "failed h4 test_failure"
OSRC_TASK_CLASS=fix _record_job_outcome "$early" "$OSRC_JOBS/$early" 0 cx actual
expect "finish flushes verdict without another check" "$(cat "$OSRC_JOBS/$early/verdict" 2>/dev/null)" "failed h4"
_verdict_job "$early" 1 h4 "" 1
expect "early failure survives job finish and polling" "$(cat "$OSRC_HOME"/outcomes-*.jsonl | jq -r --arg id "$early" 'select(.run_id==$id)|.outcome' | paste -sd , -)" "completed_unverified,failed"

expect "finish credits the final lane, class and repo" "$(_verdict_rows "$early" | jq -r 'select(.outcome=="failed") | [.lane,.task_class,.repo_key] | join("|")')" "cx|fix|$(_repo_key)"

echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
