#!/usr/bin/env bash
# Exercise the real task store and scheduler with an isolated, local launch stub.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
cd "$(dirname "$0")/.." || exit 1
export OSRC_JOBS_FORCE=1
scratch="$(mktemp -d "${TMPDIR%/}/dispatch.XXXXXXXX")" || exit 1
trap 'rm -rf "$scratch"' EXIT
export OSRC_HOME="$scratch"
export HOME="$OSRC_HOME" OSRC_HEARTBEAT_DISABLED=1
OSRC_SOURCED=1 . ./outsourcerer.sh || exit 1
git init -q -b fixture "$scratch/repo" && cd "$scratch/repo" || exit 1
git -c user.email=test@example.com -c user.name=test commit -qm base --allow-empty || exit 1
git branch pinned || exit 1
git -c user.email=test@example.com -c user.name=test commit -qm tip --allow-empty || exit 1
_osrc_disk_gate() { :; }
_task_wake_if_needed() { :; }
_pid_start_identity() { echo fixture; }
_task_brief_lint() { :; }
_task_brief() { echo "$OSRC_HOME/brief.md"; }
_task_worker_prompt() { echo fixture; }
_keycard_task_args() { :; }
_finding_plan_launch() { :; }
_att_task_record() { :; }
_task_bg_launch() {
  printf '%s %s\n' "$OSRC_WORKTREE" "${OSRC_WORKTREE_BASE:-}" >>"$OSRC_HOME/started"
  if [ "${emit_job:-0}" = 1 ]; then echo 20261231-110000-fake; fi
  if [ "${bind_job:-0}" = 1 ]; then
    mkdir -p "$OSRC_JOBS/linked"
    echo "$OSRC_TASK_REF" >"$OSRC_JOBS/linked/task_ref"
    echo "$OSRC_TASK_ATTEMPT" >"$OSRC_JOBS/linked/task_attempt"
  fi
  echo "${failure:-}" >&2
  return 1
}
pass=0 fail=0
check() {
  local name="$1"; shift
  if "$@"; then echo "ok $name"; pass=$((pass+1))
  else echo "FAIL $name"; fail=$((fail+1)); fi
}
pd="$OSRC_HOME/plans/p"
file="$pd/tasks/t1.json"
mkdir -p "$pd/tasks/t1" "$OSRC_JOBS" || exit 1
fixture() {
  : >"$OSRC_HOME/started"
  jq -n --arg repo "$PWD" --arg base "$1" '{repo:$repo,base_branch:$base}' >"$pd/plan.json"
  jq -n --argjson extra "$2" '{id:"t1",state:"todo",title:"test",deps:[],retries:0,attempts:0} + $extra' >"$file"
}
dispatch() { _task_dispatch p t1 >"$pd/out" 2>&1; }
stored() { jq -e "$1" "$file" >/dev/null; }
fixture absent-dispatch-base '{"shape":"ship","verb":"edit"}'
dispatch
check "missing base refuses before launch" test ! -s "$OSRC_HOME/started"
check "missing base is named" grep -q absent-dispatch-base "$pd/out"
(
  git() {
    case " $* " in *" worktree add "*) echo added >>"$OSRC_HOME/started"; return 1;; esac
    command git "$@"
  }
  _osrc_git_exclude_state() { :; }
  : >"$OSRC_HOME/started"
  OSRC_WORKTREE=1 OSRC_WORKTREE_BASE=absent-dispatch-pin _worktree_setup fixture 2>"$pd/out"
)
check "invalid worker pin cannot fall through to HEAD" test ! -s "$OSRC_HOME/started"
fixture '' '{"shape":"ship"}'
dispatch
check "unnamed base permits HEAD" grep -qx "1 $(git rev-parse HEAD)" "$OSRC_HOME/started"
fixture pinned '{"shape":"ship"}'
dispatch
check "named base pins a commit other than HEAD" grep -qx "1 $(git rev-parse pinned)" "$OSRC_HOME/started"
git update-ref refs/remotes/origin/fixture pinned && git tag shared pinned && git branch shared fixture || exit 1
base_is() { [ "$(_task_base_commit "$PWD" "$1")" = "$(git rev-parse "$2")" ]; }
check "a remote branch works as the base" base_is origin/fixture pinned
check "a commit id works as the base" base_is "$(git rev-parse pinned)" pinned
check "a branch wins over a tag of the same name" base_is shared fixture
_plan_cli_new named --base shared --no-use >/dev/null || exit 1
_task_new named '{"title":"build","shape":"ship"}' >/dev/null || exit 1
check "creation remembers the full branch name" jq -e '.base_ref=="refs/heads/shared"' "$OSRC_HOME/plans/named/plan.json"
git branch -D shared >/dev/null || exit 1
: >"$OSRC_HOME/started"
_task_dispatch named t1 >"$pd/out" 2>&1
check "a tag cannot replace a missing branch" grep -q "cannot find base branch 'shared'" "$pd/out"
check "missing branch starts no worker" test ! -s "$OSRC_HOME/started"
fixture '' '{"shape":"scout","verb":"yolo"}'
dispatch
check "stored scout cannot write" test ! -s "$OSRC_HOME/started"
_task_new p '{"shape":"scout","verb":"edit"}' >"$pd/out" 2>&1
check "creation refuses contradictory rights" test "$?" -ne 0
( _task_cli_add "read" --shape scout --verb yolo --plan p ) >"$pd/out" 2>&1
check "task add names the contradiction" grep -q 'scout is report-only' "$pd/out"
stage="$(_ff_flow_expand '{"stages":[{"id":"build","verb":"edit"}]}' '{}')"
check "edit stage gets a worktree" jq -e '.[0].shape=="ship"' <<<"$stage"
mkdir -p "$OSRC_HOME/flows"
echo '{"stages":[{"id":"make","verb":"edit","prompt":"change it"},{"id":"land","land":"make"}]}' >"$OSRC_HOME/flows/build.json"
check "landing can target an inferred build" _ff_flow_run build --plan builder --repo "$PWD"
: >"$OSRC_HOME/started"
_task_dispatch builder t1 >"$pd/out" 2>&1
check "expanded stage launches isolated" grep -qx "1 $(git rev-parse HEAD)" "$OSRC_HOME/started"
echo '{"stages":[{"id":"read","verb":"yolo","shape":"scout","prompt":"look"}]}' >"$OSRC_HOME/flows/bad.json"
( _ff_flow_load bad ) >"$pd/out" 2>&1
check "contradictory stage rejected" grep -q 'scout is report-only' "$pd/out"
fixture '' '{"shape":"scout","verb":"run"}'
failure='bash: fork: Resource temporarily unavailable'
dispatch
check "no process slot returns the only try" stored '.state=="todo" and .attempts==0 and .launch_after>now'
check "scheduler skips during backoff" test -z "$(_task_ready p dispatch)"
dispatch
check "manual start respects backoff" test "$(wc -l <"$OSRC_HOME/started" | tr -d ' ')" = 1
_task_update p t1 '.launch_after=0' || exit 1
failure='posix_spawn: Cannot allocate memory'
dispatch
check "second refusal waits longer" stored '.attempts==0 and .launch_refusals==2 and .launch_after>now+45'
_task_update p t1 '.launch_after=0' || exit 1
failure='spawn: Too many open files'
dispatch
check "third refusal asks for help with budget intact" stored '.attempts==0 and .state=="held" and (.hold.reason|contains("Three launch"))'
fixture '' '{}'
emit_job=1 dispatch
check "job id prevents refund" stored '.state=="failed" and .attempts==1'
fixture '' '{}'
bind_job=1 dispatch
check "job receipt prevents refund" stored '.state=="failed" and .attempts==1'
fixture '' '{}'
failure='worker died: Cannot allocate memory'
dispatch
check "ambiguous pressure still counts" stored '.state=="failed" and .attempts==1'
fixture '' '{}'
failure='worker: fork: Resource temporarily unavailable'
dispatch
check "worker diagnostics cannot refund a launch" stored '.state=="failed" and .attempts==1'
fixture '' '{}'
failure='bash: preflight: Too many open files
ERROR: bg: refusing to launch -- the route preflight returned non-zero (rc=1). Nothing was started.'
dispatch
check "preflight descriptor refusal restores a try" stored '.state=="todo" and .attempts==0'
_task_update p t1 '.state="running" | .attempts=1 | .attempt_token="replacement"' || exit 1
_task_refund_launch p t1 stale 2>/dev/null
check "stale launch cannot refund its replacement" stored '.state=="running" and .attempts==1'
fixture '' '{}'
failure='bash: absent-tool: command not found'
dispatch
check "missing program is named and fails" stored '.state=="failed" and .launch_failed==false and (.result|contains("absent-tool"))'
fixture '' '{"retries":1}'
failure='cat: optional.txt: No such file or directory
ERROR: 429 too many requests'
dispatch
check "an absent file does not rule out retry" stored '.state=="failed" and .launch_failed'
fixture '' '{"state":"running","attempts":1,"retries":1}'
_ff_fail_or_retry p t1 "prompt is too long" || exit 1
check "router choice stops on oversized input" stored '.state=="failed" and .last_fail_class=="fixed_input"'
_task_cli_retry t1 --plan p || exit 1
check "manual retry resets the failure" stored '.state=="todo" and .last_fail_class==null'
dispatch
check "router may run again" test -s "$OSRC_HOME/started"
fixture '' '{"state":"failed","last_fail_class":"fixed_input","jobs":["first"]}'
_task_cli_retry t1 -m larger --plan p || exit 1
check "manual retry can select a model and keeps history" stored '.model=="larger" and .last_fail_class==null and .jobs==["first"]'
fixture '' '{"state":"canceled","model":"small","last_fail_class":"fixed_input"}'
( _task_cli_retry t1 --plan p -m ) >"$pd/out" 2>&1
check "missing retry model refuses without resetting the task" stored '.state=="canceled" and .last_fail_class=="fixed_input"'
( _exclude_refuse() { die "excluded $1"; }; _task_cli_retry t1 --plan p -m disabled ) >"$pd/out" 2>&1
check "retry checks an explicit model against exclusions" grep -q 'excluded disabled' "$pd/out"
_task_cli_retry t1 --plan p --model larger || exit 1
check "canceled tasks accept a new model too" stored '.model=="larger" and .state=="todo" and .last_fail_class==null'
check "fixed input classified separately" test "$(_ff_fail_class 'input prompt is too long')" = fixed_input
check "full conversation can restart" test "$(_ff_fail_class 'conversation filled the context window')" = too_big
check "conversation history is not fixed input" test "$(_ff_fail_class 'context_length_exceeded after 20 turns')" = too_big
echo '{"data":[{"id":"small","context_length":100},{"id":"medium","context_length":150},
  {"id":"cash","context_length":1000},{"id":"skip","context_length":500},{"id":"large","context_length":300}]}' >"$OSRC_MODELS_JSON"
_model_excluded() { [ "$1" = skip ]; }
osrc_lane_billing() { if [ "$2" = cash ]; then echo metered; else echo free; fi; }
_osrc_spend_ok() { return 1; }
fixture '' '{"state":"running","model":"small","attempts":1,"retries":1,"fallback":["small","medium","cash","skip","large"]}'
_ff_fail_or_retry p t1 "prompt too long: 200 tokens" || exit 1
check "uses a large enough allowed fallback" stored '.model=="large" and .state=="todo"'
( _model_excluded() { [ "$1" = large ]; }; dispatch )
check "a new exclusion cannot send oversized input back to a smaller model" test ! -s "$OSRC_HOME/started"
fixture '' '{"state":"running","model":"small","attempts":1,"retries":2,"fallback":["cash","skip","unknown"]}'
_ff_fail_or_retry p t1 "context_length_exceeded" || exit 1
check "no approved larger model stops retries" stored '.state=="failed" and (.result|contains("No allowed fallback"))'
fixture '' '{"state":"running","model":"small","attempts":1,"retries":2,"fallback":["cash"],"spend_ok":"cash"}'
_ff_fail_or_retry p t1 "input too long" || exit 1
check "specific consent permits that fallback" stored '.state=="todo" and .model=="cash"'
fixture '' '{"state":"running","model":"small","attempts":1,"retries":1,"fallback":["large"]}'
_ff_fail_or_retry p t1 "conversation filled the context window" || exit 1
check "full conversation restarts on the same model" stored '.state=="todo" and .model=="small"'
fixture '' '{}'
_task_new p '{"title":"ahead"}' >/dev/null || exit 1
_task_new p '{"title":"dependent","deps":["t2"]}' >/dev/null || exit 1
(
  _osrc_fp_gate_can_run() { return 0; }
  _task_bg_launch() { echo 20261231-110000-fake; }
  _ff_dispatch p 1
)
check "one free worker slot goes to the task shown first" jq -e '.state=="running" and .job=="20261231-110000-fake"' "$pd/tasks/t2.json"
check "other work waits for a free slot" stored '.state=="todo" and .attempts==0'
_task_list() { echo '[{"id":"t1","state":"todo"},{"id":"t2","state":"todo"},{"id":"t3","state":"todo","deps":["t2"]}]'; }
check "ready work with dependents starts first" test "$(_task_ready p dispatch)" = "$(printf 't2\nt1')"
check "ready explains the priority" grep -q '^t2.*unblocks 1' <<<"$(_task_cli_ready --plan p | head -1)"
_task_list() {
  jq -cn --argjson age "$age" '[
    {id:"t1",state:"todo",created:((now-$age)|todate)},
    {id:"t2",state:"todo",created:((now-10)|todate)},
    {id:"t3",state:"todo",deps:["t2"]},{id:"t4",state:"todo",deps:["t2"]},
    {id:"t5",state:"held",deps:["t3","t4"]},{id:"t6",state:"canceled",deps:["t2"]},
    {id:"t7",state:"todo",created:((now-20)|todate)}]'
}
age=1
check "oldest breaks ties" test "$(_task_ready p dispatch)" = "$(printf 't2\nt7\nt1')"
check "counts distinct unfinished descendants" grep -q '^t2.*unblocks 3' <<<"$(_task_cli_ready --plan p)"
age=1801
check "a long wait overrides impact" grep -q '^t1.*waiting 30m' <<<"$(_task_cli_ready --plan p | head -1)"
echo "$pass passed, $fail failed"
test "$fail" = 0
