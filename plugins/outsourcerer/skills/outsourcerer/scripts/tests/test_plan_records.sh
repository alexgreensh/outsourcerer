#!/usr/bin/env bash
. "$(dirname "$0")/lib_scratch.sh" || exit 1
set -eu
src="$(cd "$(dirname "$0")/.." && pwd)/outsourcerer.sh"
root="$(mktemp -d "${OSRC_TEST_ROOT:-$TMPDIR}/plan-records.XXXXXX")"
trap 'rm -rf "$root"' EXIT
export HOME="$root" OSRC_HOME="$root/state" OSRC_PLAN_AUTO=0 OSRC_JOBS_FORCE=1
pd="$OSRC_HOME/plans/p"
mkdir -p "$pd/tasks/t1" "$root/repo"
cd "$root/repo"
git init -q
git -c user.name=Test -c user.email=t@example.org commit --allow-empty -qm base
OSRC_SOURCED=1 . "$src"
mkdir -p "$OSRC_JOBS/j1"
_finding_tool prepare "$OSRC_HOME" plan-group >/dev/null
echo plan-group > "$OSRC_JOBS/j1/finding-group"
jq -cn --arg r "$PWD" '{name:"p",repo:$r,share:"on",finding_group:"plan-group"}' > "$pd/plan.json"
echo '{"id":"t1","title":"alpha","state":"done","deps":[],"plan":"p","job":"j1"}' > "$pd/tasks/t1.json"
echo "distinctive error" > "$pd/tasks/t1/report.md"
printf 'items: a, b\nalpha | work | covers=a\n' > list
echo 'alpha | work' > plain
pass=0 fail=0
expect() {
  local name="$1" rc="$2" needle="$3" out status=0
  shift 3
  out="$("$@" 2>&1)" || status=$?
  if [ "$status" = "$rc" ] && [[ "$out" == *"$needle"* ]]; then
    echo "PASS $name"; pass=$((pass+1))
  else
    echo "FAIL $name ($status) ${out:0:220}"; fail=$((fail+1))
  fi
}
expect search 0 'distinctive error' cmd_task search 'distinctive error' --json
expect missing 1 'uncovered: b' cmd_plan start example list --dry-run
expect sharing 0 'No shared finding: alpha' cmd_plan status p
expect usage 0 'cash unknown' cmd_plan status p
echo '{"run_id":"j1","lane":"gm","verb":"run","cost_usd":""}' > "$OSRC_HOME/ledger.jsonl"
expect no-proof 0 'cash unknown' cmd_plan status p
echo '{"run_id":"j1","lane":"gm","billing":"metered","cost_usd":""}' > "$OSRC_HOME/ledger.jsonl"
expect metered 0 'cash unknown' cmd_plan status p
for billing in free subscription; do
  printf '{"run_id":"j1","lane":"gm","billing":"%s","cost_usd":""}\n' "$billing" > "$OSRC_HOME/ledger.jsonl"
  expect "$billing" 0 'cash $0' cmd_plan status p
done
echo '{"run_id":"j1","lane":"cc","verb":"run","cost_usd":""}' > "$OSRC_HOME/ledger.jsonl"
expect unpriced 0 'cash unknown' cmd_plan status p
rm "$OSRC_HOME/ledger.jsonl"
git worktree add -q "$root/second" 2>/dev/null
cd "$root/second"
expect other-checkout 0 'distinctive error' cmd_task search 'distinctive error'
cd "$root/repo"
expect cap 0 'cash cap $2' cmd_plan start example plain --cash-cap 2 --dry-run

check() {
  local name="$1"; shift
  if "$@" >/dev/null; then echo "PASS $name"; pass=$((pass+1))
  else echo "FAIL $name"; fail=$((fail+1)); fi
}
# A report outranks even a newer title. Only --all crosses repository boundaries.
mkdir -p "$OSRC_HOME/plans/other/tasks" "$pd/tasks/t2"
echo '{"name":"other","repo":"/another"}' > "$OSRC_HOME/plans/other/plan.json"
echo '{"id":"t1","title":"distinctive error outside","state":"done"}' > "$OSRC_HOME/plans/other/tasks/t1.json"
echo '{"id":"t2","title":"distinctive error","state":"done","updated":"2099","job":"j2","deps":[]}' > "$pd/tasks/t2.json"
echo '{' > "$pd/tasks/t3.json"
: > "$pd/tasks/t4.json"
literal='quote "hello" $(touch SHOULD_NOT_EXIST) [x].*'
echo "distinctive error key sk-secret123456" > "$pd/tasks/t1/report.md"
echo "$literal" >> "$pd/tasks/t1/report.md"
echo 'private log only' > "$pd/tasks/t1/launch.log"
echo '{"task":"t1","to":"done","note":"last words"}' >> "$pd/events.jsonl"
hits="$(cmd_task search 'distinctive error' --json)"
check ranking jq -e 'length==2 and .[0].part=="report" and .[0].id=="t1" and .[1].part=="title" and all(.[];.plan=="p")' <<<"$hits"
check masking jq -e '.[0].excerpt | contains("[REDACTED]") and (contains("secret123456")|not)' <<<"$hits"
expect projects 0 'other/t1' cmd_task search --all 'distinctive error'
expect literal 0 "$literal" cmd_task search "$literal"
check inert test ! -e SHOULD_NOT_EXIST
expect logs 0 '[]' cmd_task search 'private log only' --json
expect closing 0 'last words' cmd_task search 'last words'
echo '{"id":"t5","title":"other entry","state":"done","prompt":"save  the output","evidence":"a  path","deps":[]}' > "$pd/tasks/t5.json"
expect goal 0 'a  path' cmd_task search 'save  the output'
expect cli-search 0 'distinctive error' bash "$src" task search 'distinctive error' --json
expect cli-cap 0 'cash cap $2' bash "$src" plan start simple plain --cash-cap 2 --dry-run
echo 'scan | inspect | provider=tokenrouter' > paid
expect price-warning 0 'Lane tokenrouter cannot report' cmd_plan start prices paid --cash-cap 2 --dry-run
echo 'scan | inspect | provider=t3' > unpriced
expect unpriced-worker 0 'plan cost prices' cmd_plan start prices unpriced --dry-run
worker_flag() {
  local OSRC_CASH_CAP=1
  _osrc_cashcap_argv --cash-cap=2 plan start demo list
  [ "$OSRC_CASH_CAP" = 1 ] && [ "${_OSRC_CC_ARGV[*]}" = 'plan start demo list --cash-cap=2' ] || return 1
  _osrc_cashcap_argv plan --provider local start demo list --cash-cap 3
  [ "$OSRC_CASH_CAP" = 1 ] && [ "${_OSRC_CC_ARGV[*]}" = 'plan --provider local start demo list --cash-cap=3' ]
}
check independent-limits worker_flag
expect worker-only 0 'Launch cap 2' env OSRC_CASH_CAP=1 bash "$src" plan start simple plain --max-parallel 2 --dry-run
_or_run_cost() { :; }
check cash-job test -z "$(_resolve_run_cost cc 0 /dev/null metered)"
check unknown-job test -z "$(_resolve_run_cost dv 0 /dev/null unknown)"
check plan-job test "$(_resolve_run_cost gm 0 /dev/null subscription)" = 0.000000
(
  osrc_lane_billing() { echo metered; }
  OSRC_RUN_ID=paid OSRC_LEDGER_FORCE=1 record_ledger native m normal run task "" gm
  OSRC_RUN_ID=plan OSRC_LEDGER_FORCE=1 record_ledger native m normal run task "" gm subscription
)
check billing-saved jq -se 'any(.[]; .run_id=="paid" and .billing=="metered" and .cost_usd=="") and
  any(.[]; .run_id=="plan" and .billing=="subscription" and .cost_usd=="0.000000")' "$OSRC_LEDGER"
expect empty 2 'enter some text' cmd_task search '' --json
# A successful terminal pass should name only workers actually bound to this group.
mkdir -p "$OSRC_JOBS/j2"
echo plan-group > "$OSRC_JOBS/j2/finding-group"
_finding_tool save "$OSRC_HOME" plan-group j2 "$(_finding_tool post observed src:1)"
echo '{"id":"t3","plan":"p","title":"third","state":"done","deps":[],"job":"j3"}' > "$pd/tasks/t3.json"
echo '{"id":"t4","plan":"p","title":"fourth","state":"canceled","deps":[]}' > "$pd/tasks/t4.json"
export OSRC_FACTORY_GATE=off OSRC_HEARTBEAT_DISABLED=1
_task_disk_precheck() { return 0; }
_task_bg_launch() {
  local id="20261231-110000-${OSRC_TASK_REF##*/}"
  [ "${OSRC_CASH_CAP:-}" = "${want_worker_cap:-}" ] || return 1
  echo "$id" >> "$root/launches"
  mkdir -p "$OSRC_JOBS/$id"
  echo running > "$OSRC_JOBS/$id/status"
  echo "$id"
}
# The scheduler uses nonzero exits for busy, held and more work.
set +e
expect finish 0 'No shared finding: alpha (j1)' cmd_plan run p --once
echo '{"mode":"on"}' > "$pd/auto.json"
_pa_eval p
check auto-finish grep -q 'No shared finding: alpha (j1)' <<<"$PA_D"
check authors jq -e '.without_findings == ["alpha (j1)"]' <<<"$(cmd_plan status p --json)"
cmd_plan share p off >/dev/null
check disabled jq -e '.without_findings == []' <<<"$(cmd_plan status p --json)"
printf 'items: a\nalpha | work | covers=a, ghost\n' > unknown
expect unknown-item 1 'unknown items: ghost (alpha)' cmd_plan start bad unknown
check no-plan test ! -e "$OSRC_HOME/plans/bad"
mkdir lists
printf 'red apple\n"blue, sky"\nlast\n' > 'lists/the items'
printf 'items: @the items\nalpha | work | covers=red apple, "blue, sky" | hold=wait\nbeta | work | covers= red apple, last | hold=wait\n' > lists/tasks
expect duplicate 0 'Covered more than once: red apple (alpha, beta)' cmd_plan start split lists/tasks --dry-run
expect persist 3 'needs the captain' cmd_plan start split lists/tasks
expect coverage 0 '3/3 covered, 0/3 finished' cmd_plan status split
expect brief 0 'blue, sky' cat "$(_task_brief split t1)"
_task_update split t1 '.state="done"' >/dev/null
expect progress 0 '3/3 covered, 2/3 finished' cmd_plan status split
printf 'items: x, y\nalpha | work | covers=x | hold=wait\nbeta | work | covers=y | hold=wait\n' > rewritten
expect changed 1 'changed' cmd_plan start split rewritten
echo 'alpha | inspect | hold=wait' > before
printf 'items: extra\nalpha | inspect | hold=wait | covers=extra\n' > after
expect saved 3 'needs the captain' cmd_plan start assigned before
_task_update assigned t1 '.state="done"' >/dev/null
expect no-credit 1 'new task' cmd_plan start assigned after
check no-assignments jq -e 'has("covers")|not' "$OSRC_HOME/plans/assigned/plan.json"
_task_update assigned t1 '.state="running"' >/dev/null
expect no-active 1 'new task' cmd_plan start assigned after
expect plain 0 'nothing was created' cmd_plan start simple plain --dry-run
expect stdin 0 'nothing was created' cmd_plan start simple - --dry-run <<< $'items: a, b\nx | work | covers=a,b'
expect badcap 1 'positive amount' cmd_plan start simple plain --cash-cap 0
# A single remaining balance is reserved by the first claim under the plan lock.
printf 'first | inspect the output\nsecond | inspect the report\n' > race
OSRC_CASH_CAP=4 want_worker_cap=4 expect initial 0 'started job' cmd_plan start cash race --cash-cap 0.30 --max-parallel 2
cash="$OSRC_HOME/plans/cash"
check reserved test "$(wc -l < "$root/launches" | tr -d ' ')" = 1
check recorded jq -e '.cash_cap=="0.30"' "$cash/plan.json"
expect still-working 1 'Wait for this job' cmd_plan cost cash "$(jq -r .job "$cash/tasks/t1.json")" 0
echo '{"mode":"on"}' > "$cash/auto.json"
_pa_eval cash
check deliberate-wait test "$PA_ST/$PA_MOVE" = moving/1
_task_update cash t1 '.state="done" | .jobs += ["earlier"]' >/dev/null
j="$(jq -r .job "$cash/tasks/t1.json")"
receipt() {
  printf '{"run_id":"earlier","cost_usd":"0.10","weekly_pct":1.5}\n{"run_id":"%s","cost_usd":"%s","weekly_pct":2}\n' "$j" "$1" > "$OSRC_LEDGER"
}
receipt 0.20
expect exact 3 'Plan held: $0.30 spent' cmd_plan run cash --once
expect total 0 '2 jobs, cash $0.30 (cash cap $0.30), weekly plan limit 3.5%' cmd_plan status cash
echo '{"mode":"on"}' > "$cash/auto.json"
_pa_eval cash
check auto-hold test "$PA_ST/$PA_MOVE" = need/0
expect manual 1 'Plan held' cmd_task start t2 --plan cash
check unclaimed jq -e '.attempts==0 and .state=="todo"' "$cash/tasks/t2.json"
receipt 0.21
expect over 3 'Raise it with' cmd_plan start cash race
receipt '~0'
expect uncertain 3 'cash unknown' cmd_plan run cash --once
: > "$OSRC_LEDGER"
expect absent 3 'cash unknown' cmd_plan run cash --once
echo '{"run_id":"earlier","cost_usd":"0.10"}' > "$OSRC_LEDGER"
expect partial 0 'cash unknown' cmd_plan status cash
expect no-meter 0 'weekly plan limit unknown' cmd_plan status cash
echo done > "$OSRC_JOBS/$j/status"
expect receipt-gap 124 'Waiting for the receipt' cmd_plan run cash --once
check still-ready jq -e '.attempts==0 and .state=="todo"' "$cash/tasks/t2.json"
_pa_eval cash
check auto-waits test "$PA_ST/$PA_MOVE" = moving/1
touch -t 202001010000 "$OSRC_JOBS/$j/status"
expect expired 3 "plan cost cash $j" cmd_plan run cash --once
for invalid in -1 1e5 NaN 1.1.2 '$2'; do
  expect invalid-price 1 'actual cost' cmd_plan cost cash "$j" "$invalid"
done
expect wrong-job 1 'does not belong' cmd_plan cost cash j1 0
expect measured 1 'already has' cmd_plan cost cash earlier 0
expect zero-price 0 'Recorded cost' cmd_plan cost cash "$j" 0
expect zero-counted 0 'cash $0.10' cmd_plan status cash
expect enter 0 'Recorded cost' bash "$src" plan cost cash "$j" 0.19
expect shown 0 "Recorded cost for $j: \$0.19" cmd_plan status cash
check counted jq -e --arg j "$j" '.usage.cash_usd=="0.29" and .usage.recorded_costs[$j]=="0.19" and .cash_hold==null' <<<"$(cmd_plan status cash --json)"
receipt '~0'
expect override 0 'cash $0.29' cmd_plan status cash
receipt 0.21
expect authoritative 0 'cash $0.31' cmd_plan status cash
expect raised 0 'started job' cmd_plan start cash race --cash-cap 0.32
check resumed test "$(wc -l < "$root/launches" | tr -d ' ')" = 2
# Race independent task start processes, bypassing the scheduler's driver lock.
cmd_plan new parallel --no-share-findings >/dev/null
cmd_task add one --plan parallel >/dev/null
cmd_task add two --plan parallel >/dev/null
cmd_task add prior --plan parallel >/dev/null
_task_update parallel t3 '.state="done" | .job="prior"' >/dev/null
echo '{"run_id":"prior","cost_usd":"0.99"}' >> "$OSRC_LEDGER"
_plan_options='{"cash_cap":"1"}' _plan_save_options parallel
cmd_task start t1 --plan parallel > "$root/one" 2>&1 & first=$!
cmd_task start t2 --plan parallel > "$root/two" 2>&1 & second=$!
wait "$first"; a=$?
wait "$second"; b=$?
check race test "$((a+b))" = 1
check single test "$(wc -l < "$root/launches" | tr -d ' ')" = 3
check waiting grep -q 'Waiting for the running worker' "$root/one" "$root/two"
check kept-running jq -se 'map(select(.state=="running"))|length==1' "$OSRC_HOME"/plans/parallel/tasks/t*.json
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
