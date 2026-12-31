#!/usr/bin/env bash
# Unit checks for result delivery, task clocks and diagnostic excerpts.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
cd "$(dirname "$0")/.." || exit 1
result_root="$(mktemp -d "${TMPDIR%/}/result.XXXXXXXX")" || exit 1
export OSRC_HOME="$result_root"
trap 'rm -rf -- "$OSRC_HOME"' EXIT
SCRIPT_PATH="$PWD/outsourcerer.sh"
_OSRC_FACTORY_DIR="$PWD"
export OSRC_JOBS="$OSRC_HOME/jobs"
export OSRC_JOBS_FORCE=1
mkdir -p "$OSRC_JOBS/build" "$OSRC_JOBS/concurrent" "$OSRC_JOBS/queue"   # jobs with a result to open
source lib/atomic-claim.sh
source lib/handover.sh
source lib/pending_results.sh
source lib/handin_local.sh
source lib/supervise.sh
source lib/supervise_dedupe.sh
source lib/plan-auto.sh
source lib/limits.sh
source lib/lane_life.sh
source lib/stall.sh
_reconcile_status() { cat "$OSRC_JOBS/$1/status"; }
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
_sv_append done same.DONE "alice's file" "cat a" test alice "handin/watch.1/same.DONE:1"
seen_by() { _sv_read_range "$OSRC_HOME/lanes/events.jsonl" 0 - "$1" bob; }
check "a second watcher of the folder gets the hand-in" grep -q "alice's file" <<< "$(seen_by '["same.DONE","watch.1"]')"
check "the same file name in another folder stays private" test -z "$(seen_by '["same.DONE","watch.2"]')"

check "a watcher that only knows the folder gets it too" grep -q "alice's file" <<< "$(seen_by '["watch.1"]')"

# What a reader is owed comes from the job, whatever happened to the log row.
mkdir -p "$OSRC_JOBS/late1" "$OSRC_HOME/owners/dave"
echo done > "$OSRC_JOBS/late1/status"; echo 0 > "$OSRC_JOBS/late1/exit"; echo report > "$OSRC_JOBS/late1/last.txt"; : > "$OSRC_JOBS/late1/out.log"
own() { mkdir -p "$OSRC_HOME/owners/$1"; : > "$OSRC_HOME/owners/$1/$2"; }
got() { grep -c "^EVENT done $1 " <<< "$2"; }
own dave late1; _sv_observe_emit late1 $((now-200000)) beacon dave
check "a result nobody collected for two days is delivered" test "$(got late1 "$(wake dave)")" = 1
check "and delivered once" test "$(got late1 "$(own dave late1; wake dave)")" = 0
sed -E "s/^[0-9]+/$((now-400000))/" "$OSRC_HOME/supervise/dave/delivered" > "$OSRC_HOME/aged" && mv "$OSRC_HOME/aged" "$OSRC_HOME/supervise/dave/delivered"
_sv_ledger_add "$OSRC_HOME/supervise/dave/delivered" "$(printf '6\t%s\tidle\tx\t-\t-\tx' "$now")"
check "a delivered result stays delivered for days" test "$(got late1 "$(own dave late1; wake dave)")" = 0
own ivy late1; ( _sv_deliver() { exit 9; }; _sv_main ivy 1 ) >/dev/null 2>&1
check "a waiter killed before delivery still owns the job" test -f "$OSRC_HOME/owners/ivy/late1"
check "so the next one delivers it" test "$(got late1 "$(wake ivy)")" = 1
check "and then lets it go" test ! -e "$OSRC_HOME/owners/ivy/late1"
older=""; _sv_observe late1; _sv_owed_add late1 1; _sv_owed_add late1 2
check "polling again does not grow the batch" test "$(grep -c . <<< "$older")" = 1
two="$(printf '5\t10\tdone\tj\tfirst\tn\tdone/j/a/9\n5\t10\tdone\tk\tother\tn\tdone/k/a/9\n5\t12\tdone\tj\tsaved\tn\tdone/j/b/9\n2\t12\tquestion\tj\tq\tn\tz')"
check "a result whose text was saved late shows once" test "$(_sv_latest_done "$two" | cut -f5 | tr '\n' ' ')" = "other saved q "
mkdir -p "$OSRC_HOME/supervise/kim"; own kim watch.1
starts="$(_sv_watch_since "$OSRC_HOME/supervise/kim" kim watch.1 late1)"
from() { _sv_read_range "$OSRC_HOME/lanes/events.jsonl" 0 - '["watch.1"]' kim "$1"; }
check "watching from now on still gets new hand-ins" grep -q "alice's file" <<< "$(from "$(jq -c '.["watch.1"] -= 3600' <<< "$starts")")"
check "but not the ones from before" test -z "$(from "$(jq -c '.["watch.1"] += 3600' <<< "$starts")")"
sleep 1; own kim watch.1
check "arming again keeps the start" test "$(_sv_watch_since "$OSRC_HOME/supervise/kim" kim watch.1)" = "$starts"
own lee late1
( n=0; _sv_ledger_filter() { n=$((n+1)); [ "$n" -gt 1 ] || printf '%s\n' "$2"; }; _sv_deliver() { return 2; }
  _sv_latest_done() { [ -e "$OSRC_HOME/polled" ] || printf '%s\n' "$1"; : > "$OSRC_HOME/polled"; }
  _sv_drop_owned() { [ -z "$first" ] && exit 7; exit 8; }; sleep() { :; }; _sv_main lee 0 ) >/dev/null 2>&1
check "a batch delivered elsewhere does not keep the wait open" test "$?" = 7
own erin late1; own frank late1
check "each owner of a job gets its result" test "$(got late1 "$(wake erin)")$(got late1 "$(wake frank)")" = 11
check "a named job is reported to whoever asks" test "$(got late1 "$( ( _sv_main grace 1 late1 ) 2>/dev/null)")" = 1
# Takeover: the new session was already past the log row, and the old one left a result unread.
own old late1; mkdir -p "$OSRC_HOME/supervise/old"
_sv_append done lane9 "ready for review" "review next" test old "done/lane9/abc"
_sv_append done read9 "unread" "result read9" test old "done/read9/abc"
( _sv_main old 1 ) >/dev/null 2>&1; own old late1
wake heir >/dev/null
( die() { echo "$*" >&2; exit 1; }; CLAUDE_CODE_SESSION_ID=heir cmd_adopt old ) >/dev/null 2>&1
check "takeover delivers the finished job" test "$(got late1 "$(wake heir)")" = 1
check "takeover brings the unread results" grep -q read9 "$OSRC_HOME/supervise/heir/pending.json"
check "and leaves none behind" test "$(cat "$OSRC_HOME/supervise/old/pending.json")" = '{}'
mkdir -p "$OSRC_HOME/supervise/gone"; cp "$OSRC_HOME/supervise/heir/pending.json" "$OSRC_HOME/supervise/gone/pending.json"
( die() { echo "$*" >&2; exit 1; }; CLAUDE_CODE_SESSION_ID=heir2 cmd_adopt gone ) >/dev/null 2>&1
check "unread results move even when the old session owns nothing" grep -q read9 "$OSRC_HOME/supervise/heir2/pending.json"
# A lane without a result to open is settled by acting on it.
_sv_pending "$OSRC_HOME/supervise/heir" handled "$(_sv_pending "$OSRC_HOME/supervise/heir" latest lane9)"
check "reviewing a remote lane clears it" test -z "$(_sv_pending "$OSRC_HOME/supervise/heir" latest lane9)"
_sv_pending "$OSRC_HOME/supervise/heir" handled "$(_sv_pending "$OSRC_HOME/supervise/heir" latest late1)"
check "a job's result must be read first" test -n "$(_sv_pending "$OSRC_HOME/supervise/heir" latest late1)"
echo '{"cut' > "$OSRC_HOME/supervise/heir/pending.json"
check "a damaged list does not stop the watch" test -z "$(wake heir | grep 'internal error')"
check "the damaged list is kept aside" test -f "$OSRC_HOME/supervise/heir/pending.damaged"
again=$(printf '3\t10\tfailed\tj\tjob failed\tn\ta\n3\t20\tfailed\tj\tstill unresolved, waiting 20m: job failed\tn\tb\n2\t30\tquestion\tp\tone\tn\tc\n2\t31\tquestion\tp\ttwo\tn\td\n')
check "repeats merge, different questions do not" test "$(_sv_print_rows "$again" batch | grep -c ^EVENT)" = 3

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

# The background watcher shows every revision that its receipt will cover.
(
  source lib/watchsvc.sh
  _ws_channel() { return 1; }
  _ws_failed() { :; }
  mkdir -p "$OSRC_HOME/ws"; _ws_start unit "$OSRC_HOME/ws" "$rows"
)
check "a wake lists both revisions" test "$(cat "$OSRC_HOME"/ws/wake-*.txt | grep -c '^EVENT done build')" = 2

# Ordinary text stays readable; credentials do not.
masked() { printf '%s\n' "$1" | python3 lib/secret_rules.py; }
kept() { [ "$(masked "$1")" = "$1" ]; }
hidden() { ! grep -Fq "$2" <<< "$(masked "$1")"; }
for text in 'Fixed task-12345678 today' 'risk-assessment01 is done' 'pass: 12 fail: 0' 'tests pass locally'; do
  check "readable: $text" kept "$text"
done
check "a real key is masked" hidden 'key sk-000000000000000000' 0000000000
check "a key after an underscore is masked" hidden 'MY_sk-000000000000000000' 0000000000
check "a password value is masked" hidden 'pass=hunter2secret' hunter2secret
check "a password flag is masked" hidden 'login --password swordfish' swordfish
check "a very long line is scanned quickly" python3 -c '
import subprocess, sys
for line in ("--" + "a-" * 16000, "a" * 32000, "a+" * 16000):
    subprocess.run([sys.executable, "lib/secret_rules.py"], input=line.encode(), stdout=subprocess.DEVNULL, check=True, timeout=20)'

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
