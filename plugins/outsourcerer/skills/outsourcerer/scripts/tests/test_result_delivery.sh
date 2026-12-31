#!/usr/bin/env bash
# Unit checks for result delivery, task clocks and diagnostic excerpts.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
cd "$(dirname "$0")/.." || exit 1
result_root="$(mktemp -d "${TMPDIR%/}/result.XXXXXXXX")" || exit 1
export OSRC_HOME="$result_root"
trap 'rm -rf -- "$OSRC_HOME"' EXIT
SCRIPT_PATH="$PWD/outsourcerer.sh"
_OSRC_FACTORY_DIR="$PWD"
export OSRC_JOBS_FORCE=1
source lib/atomic-claim.sh
source lib/handover.sh
source lib/pending_results.sh
source lib/handin_local.sh
source lib/supervise.sh
source lib/supervise_dedupe.sh
source lib/plan-auto.sh
passed=0 failed=0
check() {
  local label="$1"; shift
  if "$@"; then echo "ok $label"; passed=$((passed+1))
  else echo "FAIL $label"; failed=$((failed+1)); fi
}
now=$(date +%s)
ledger="$OSRC_HOME/supervise/unit/delivered"
rows=$(printf '5\t%s\tdone\tbuild\tfirst\tresult build\tr1\n5\t%s\tdone\tbuild\tsecond\tresult build\tr2\n' "$now" "$now")
_sv_deliver "$ledger" "$rows" batch > "$OSRC_HOME/out"
check "both revisions printed" test "$(grep -c '^EVENT done build' "$OSRC_HOME/out")" = 2
( _sv_deliver "$ledger.fail" "$rows" batch ) >&- 2>/dev/null
check "failed output is retriable" test "$?" -gt 1
check "no receipt on failed output" test ! -s "$ledger.fail"
extra=$(printf '6\t%s\tidle\tbuild\told\tn\ti1\n6\t%s\tidle\tbuild\tlatest\tn\ti2\n2\t%s\tquestion\tbuild\task\tn\tq1\n' "$((now-1))" "$now" "$now")
mixed=$rows$'\n'$extra
output=$(_sv_deliver "$ledger.mixed" "$mixed" batch)
check "only replaceable progress merges" test "$(grep -c '^EVENT' <<< "$output")" = 4
check "newest progress wins" grep -q 'idle build .*latest' <<< "$output"
check "all merged inputs covered by successful print" test -z "$(_sv_ledger_filter "$ledger.mixed" "$mixed")"
(
  printf() {
    if [ "$1" = 'EVENT %s %s %s %s\nNEXT %s\n' ] && [ "$5" = first ]; then return 1; fi
    builtin printf "$@"
  }
  _sv_deliver "$ledger.partial" "$rows" batch
) >/dev/null
check "a later row cannot mask a failed print" test "$?" = 4
check "no partial receipts" test ! -s "$ledger.partial"

# Each call runs a new waiter. End the first one immediately after its delivery.
_sv_bounded() { return 0; }
_sv_bounded_kill() { :; }
_sv_underused() { :; }
osrc_watcher_alive() { :; }
have() { command -v "$1" >/dev/null; }
unset CLAUDE_CODE_SESSION_ID
_sv_append done job "finished report" "result job" stopguard alice rev1
( _sv_approval_summary() { exit 17; }; _sv_main alice 1 ) > "$OSRC_HOME/wake"
check "interrupted after output" test "$?" = 17
check "original event delivered" grep -q '^EVENT done job ' "$OSRC_HOME/wake"
wake() { ( _sv_main "$1" 1 ) 2>/dev/null; }
again=$(wake alice)
check "restart reminds with a command" grep -q 'job .*supervise .*--ack ' <<< "$again"
check "no repeat of report text" test -z "$(grep 'finished report' <<< "$again")"
check "include the result command" grep -q 'result job' <<< "$again"
check "other owner sees no result" test -z "$(wake bob | grep 'job ')"
check "same target cannot leak another owner's result" test -z "$(_sv_read_range "$OSRC_HOME/lanes/events.jsonl" 0 - '["job"]' bob)"
if CLAUDE_CODE_SESSION_ID=bob cmd_supervise --session alice --ack job 2>/dev/null; then
  check "side waiter cannot acknowledge owner's result" false
else check "side waiter cannot acknowledge owner's result" true; fi
check "explicit acknowledgement accepted" cmd_supervise --session alice --ack job
check "acknowledgement survives restart" test -z "$(wake alice | grep 'job ')"

_sv_append done late "late revision" "result late" stopguard carol rev2
( _sv_ledger_add() { exit 18; }; _sv_main carol 1 ) > "$OSRC_HOME/before-receipt"
check "interrupt between print and receipt" test "$?" = 18
check "first output reached the reader" grep -q '^EVENT done late ' "$OSRC_HOME/before-receipt"
check "no receipt after interruption" test ! -s "$OSRC_HOME/supervise/carol/delivered"
check "replay unreceipted output" grep -q '^EVENT done late ' <<< "$(wake carol)"
check "reminder survives the replay" grep -q '^PENDING late ' <<< "$(wake carol)"

export CLAUDE_CODE_SESSION_ID=unit
pending="$OSRC_HOME/supervise/unit/pending.json"
count() { jq length "$pending"; }
check "two pending revisions" test "$(count)" = 2
cmd_supervise --ack build 2>/dev/null
check "target alone is ambiguous" test "$?" != 0
_sv_result_command cancel true build
check "an action without a read leaves both" test "$(count)" = 2
_sv_result_command result false build
check "failed read leaves both unread" test "$(jq '[.[]|select(.state=="read")]|length' "$pending")" = 0
_sv_result_command result true build
check "read alone leaves both pending" test "$(count)" = 2
check "only newest revision was read" test "$(jq -r 'to_entries[-1].value.state' "$pending")" = read
_sv_result_command cancel false build
check "failed follow-on action leaves both" test "$(count)" = 2
_sv_result_command land true build --dry-run
check "dry run leaves both" test "$(count)" = 2
_sv_result_command review true queue add build
check "successful review handles exactly one revision" test "$(count)" = 1
_sv_result_command result true build
_sv_result_command cancel true build
check "reading again cannot handle a superseded revision" test "$(count)" = 1
token=$(wake unit | awk '/^PENDING /{print $NF; exit}')
check "ack by displayed id" cmd_supervise --ack "$token"
check "both handled" test "$(count)" = 0

_plan_resolve() { echo "$1"; }
_task_get() { [ "$1/$2" = "p/t1" ] && echo '{"job":"build"}'; }
for op in retry cancel land; do
  _sv_append done build "$op" "result build" test unit "$op"
  wake unit >/dev/null
  _sv_result_command result true build
  if [ "$op" = land ]; then _sv_result_command land true t1 --plan p
  else _sv_result_command task true "$op" t1 --plan p; fi
  check "task $op resolves the read job" test "$(count)" = 0
done
_sv_append done concurrent first "result concurrent" test unit concurrent.1
wake unit >/dev/null
_sv_result_command result true concurrent
new_revision() {
  _sv_append done concurrent second "result concurrent" test unit concurrent.2
  wake unit >/dev/null
}
_sv_result_command review new_revision queue add concurrent
check "result arriving during review stays pending" test "$(count)" = 1
check "new revision starts unread" test "$(jq -r '.[].state' "$pending")" = pending
cmd_supervise --ack concurrent
_sv_append done queue first "result queue" test unit queue.1
wake unit >/dev/null
_sv_result_command result true queue
review_state=queued
_osrc_review_items() { printf '{"id":"item","lane":"queue","head":"abc","state":"%s"}\n' "$review_state"; }
_sv_result_command review true next
check "empty review pass cannot settle a result" test "$(count)" = 1
dispatch() { review_state=inflight; }
_sv_result_command review dispatch next
check "review next settles the item it sent" test "$(count)" = 0
for i in 1 2 3 4 5; do _sv_append done "job$i" "done" "result job$i" test unit "ready$i"; done
wake unit >/dev/null
summary=$(wake unit)
check "three summaries and a count" test "$(grep -c '^PENDING ' <<< "$summary")" = 4
check "overflow names remaining count" grep -q '^PENDING 2 more' <<< "$summary"
summary=$(OSRC_NOW=$((now+90000)) wake unit)
check "older results grouped" test "$(grep -c '^PENDING ' <<< "$summary")" = 1
check "older results retained" grep -q '^PENDING 5 older' <<< "$summary"
summary=$(OSRC_NOW=$((now+8*86400)) wake unit)
check "an unread result stops after a week" test -z "$(grep '^PENDING ' <<< "$summary")"
OSRC_NOW=$now _sv_pending "$OSRC_HOME/supervise/unit" read "$(_sv_pending "$OSRC_HOME/supervise/unit" latest job5)"
check "a result just read still reminds" grep -q '^PENDING job5 finished (read)' <<< "$(OSRC_NOW=$((now+3600)) wake unit)"
check "a read result stops after two hours" test -z "$(OSRC_NOW=$((now+7200)) wake unit | grep 'job5 ')"
unset CLAUDE_CODE_SESSION_ID

# Use the real entry point with a terminal job and isolated state. No worker,
# service refresh, reviewer session or network is needed.
cli_job() (
  export CLAUDE_CODE_SESSION_ID=cli OSRC_SOURCED=1 OSRC_HEARTBEAT_DISABLED=1
  export HOME="$OSRC_HOME" OSRC_NOTIFY=0
  source "$SCRIPT_PATH" || exit 1
  SCRIPT_PATH="$_OSRC_FACTORY_DIR/outsourcerer.sh"
  local jd="$OSRC_JOBS/demo" file="$OSRC_HOME/supervise/cli/pending.json"
  mkdir -p "$jd" "$OSRC_HOME/owners/cli" || exit 1
  touch "$OSRC_HOME/owners/cli/demo"
  echo done > "$jd/status"; echo 0 > "$jd/exit"
  echo 'first payload' > "$jd/last.txt"; cp "$jd/last.txt" "$jd/out.log"
  echo 'permission denied --password hidden' >> "$jd/out.log"
  _explain_evidence "$jd/out.log" > "$OSRC_HOME/excerpt" || exit 1
  grep -Fq 'permission denied [REDACTED]' "$OSRC_HOME/excerpt" || exit 1
  if grep -q hidden "$OSRC_HOME/excerpt"; then exit 1; fi
  if _finding_tool post fact 'cmd: login --password hidden' 2>/dev/null; then exit 1; fi
  if ( _secret_scan_text 'cmd: echo sk-000000000000000000000000' ) 2>/dev/null; then exit 1; fi
  _sv_bounded() { return 0; }
  _sv_remote_poll() { :; }
  _sv_underused() { :; }
  _osrc_notify_drain() { :; }
  _osrc_honesty_midrun() { :; }
  _sv_card() { :; }
  main supervise --once > "$OSRC_HOME/first" || exit 1
  grep -q '^EVENT done demo ' "$OSRC_HOME/first" || exit 1
  [ ! -e "$OSRC_HOME/owners/cli/demo" ] || exit 1
  main supervise --once > "$OSRC_HOME/restart" || exit 1
  grep -q '^PENDING demo ' "$OSRC_HOME/restart" || exit 1
  main result demo > "$OSRC_HOME/read" || exit 1
  [ "$(cat "$OSRC_HOME/read")" = 'first payload' ] || exit 1
  jq -e 'length == 1 and .[].state == "read"' "$file" >/dev/null || exit 1
  main cancel demo >/dev/null || exit 1
  jq -e 'length == 0' "$file" >/dev/null || exit 1
  touch "$OSRC_HOME/owners/cli/demo"
  echo 'other payload' > "$jd/last.txt"
  main supervise --once > "$OSRC_HOME/revised" || exit 1
  grep -q '^EVENT done demo ' "$OSRC_HOME/revised" || exit 1
  main supervise --ack demo || exit 1
  jq -e 'length == 0' "$file" >/dev/null
)
check "CLI job survives owner pruning, read then cancel, equal-length revision and ack" cli_job

eval "$(sed -n '/^_explain_redact() {/,/^}/p' outsourcerer.sh)"
for shape in '--password hidden' 'token=hidden' 'Bearer hidden' 'https://u:hidden@example.org' \
  '--password = hidden' '--password=hidden' 'Authorization: Basic hidden' '--password "two hidden' \
  '--Db-PASSWD "two hidden"' '-api_key hidden' 'Authorization: Bearer hidden' '"secret": "hidden"' \
  'sk-hidden01234' 'xoxb-hidden012345' 'ghp_hidden12345' 'AKIA0123456789012345'; do
  cleaned=$(echo "denied $shape" | _explain_redact)
  check "diagnostics scrub $shape" test "$cleaned" = 'denied [REDACTED]'
  check "findings refuse $shape" python3 -I -c '
import runpy,sys
try: runpy.run_path("lib/findings.py")["post"]("denied", "cmd: " + sys.argv[1])
except ValueError: sys.exit(0)
sys.exit(1)' "$shape"
done

pd_root="$OSRC_HOME/plan"
mkdir -p "$pd_root/tasks"
echo '{}' > "$pd_root/plan.json"
touch -t 202001010000 "$pd_root/tasks/t1.json"
touch "$pd_root/tasks/t2.json"
_plan_dir() { echo "$pd_root"; }
_pa_get() { [ "$2" != mode ] || echo on; }
_pa_enabled() { return 0; }
_ff_jq() { jq "$@"; }
_ff_num() { _sv_num "$@"; }
_osrc_q() { echo "$1"; }
_mtime() { python3 -I -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"; }
_FF_JQ_LANDFAIL=false
_task_view() { printf '[{"id":"t1","state":"todo","derived":"ready"},{"id":"t2","state":"%s"}]' "$sibling"; }
for sibling in done running; do
  OSRC_PLAN_STUCK_SECS=300 _pa_eval unit
  check "old ready task visible beside $sibling sibling" test "$PA_K" = stalled
done
sibling=done
touch "$pd_root/tasks/t1.json"
OSRC_PLAN_STUCK_SECS=300 _pa_eval unit
check "launch metadata change keeps wait time" test "$PA_K" = stalled
check "task updates still keep the plan driver fresh" _pa_fresh "$pd_root"
clocks="$pd_root/task-clocks.json"
since=$(jq -r '.t1.ready_since' "$clocks")
_task_view() { printf '[{"id":"t1","state":"%s","derived":"%s","launch_failed":%s,"job":"%s"},{"id":"t2","state":"todo","derived":"ready"}]' "$state" "$derived" "$launch_failed" "$worker"; }
worker=""
for state in running failed todo; do
  derived=$state; launch_failed=false
  [ "$state" != failed ] || launch_failed=true
  [ "$state" != todo ] || derived=ready
  OSRC_PLAN_STUCK_SECS=300 _pa_eval unit
  check "no worker during $state preserves wait" test "$(jq -r '.t1.ready_since' "$clocks")" = "$since"
done
check "only the overdue task is named" grep -q 't1: ready, not started' <<< "$PA_D"
state=running derived=running worker=launched
OSRC_PLAN_STUCK_SECS=300 _pa_eval unit
check "real worker ends wait with progress reason" jq -e --argjson old "$since" \
  '.t1.ready_since==null and .t1.reason=="running" and .t1.last_progress>$old' "$clocks"
echo "$passed passed, $failed failed"
exit "$failed"
