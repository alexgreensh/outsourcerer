#!/usr/bin/env bash
# Offline task, scheduler, verdict and guard integration with a mocked local terminal.
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$S/tests/lib_scratch.sh"
scratch="$(mktemp -d "$PWD/.rules-test.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state" TMPDIR="$scratch"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0
export OSRC_SPEND_OK=0
mkdir -p "$HOME" "$OSRC_HOME/plans/p/tasks" "$OSRC_HOME/review/items" "$scratch/project"
echo '{"name":"p","repo":""}' > "$OSRC_HOME/plans/p/plan.json"
cd "$scratch"
. "$S/lib/jq-text.sh"
. "$S/factory-tasks.sh"
. "$S/lib/factory-parallel.sh"
. "$S/factory-flow.sh"
. "$S/lib/remote.sh"
. "$S/lib/review.sh"
. "$S/lib/guards.sh"
die() { echo "$*" >&2; exit 1; }
_mkdir_claim() { mkdir "$1"; }
_pid_start_identity() { echo local; }
_ff_jq() { _ft_jq "$@"; }
person() (
  _rules_terminal() { return 0; }
  _rules() {
    # Only this subprocess sees a terminal. Exercise the actual confirmation and state writes.
    unset OSRC_JOB_DIR OSRC_JOB_TOKEN CODEX_THREAD_ID CLAUDECODE CI
    python3 -I -c '
import runpy, sys
sys.argv.pop(0)
sys.stdin.isatty = sys.stderr.isatty = lambda: True
runpy.run_path(sys.argv[0], run_name="__main__")
' "$_RULES_PY" "$OSRC_HOME" "$@"
  }
  "$@"
)
deny() { if ( "$@" ) </dev/null >"$scratch/refusal" 2>&1; then die "unexpected success: $*"; fi; }
check() { _task_get p "$1" | jq -e "$2" >/dev/null || die "unexpected $1: $(_task_get p "$1")"; }
add() { _task_cli_add "local notes" --plan p --hold "$1" 2>"$scratch/add"; }
answer() { person _task_cli_release --plan p "$1" --answer "$2" --by person <<<"$1"; }
rule() { person cmd_rules "$1" "$2" <<<"$2"; }
q="Which format?"
a="$(add "$q")"
deny _task_cli_release "$a" --plan p --by person --answer markdown
deny _task_cli_release "$a" --plan p --by default --answer markdown
answer "$a" markdown
check "$a" '.state=="todo" and .hold.answered_by=="person"'
[ -z "$(cmd_rules list)" ]
b="$(add "$q")"
_task_cli_release "$b" --plan p --answer html </dev/null
check "$b" '.hold.answered_by=="agent"'
[ -z "$(cmd_rules list)" ]
c="$(add 'which   FORMAT')"
answer "$c" markdown 2>"$scratch/draft"
grep -q 'draft answer.*markdown' "$scratch/draft"
rid="$(cmd_rules list | awk '$2=="draft" {print $1}')"
[ -n "$rid" ]
deny cmd_rules accept "$rid"
deny person cmd_rules accept "$rid"
d="$(add "$q")"
check "$d" '.state=="held"'
rule accept "$rid"
bash "$S/outsourcerer.sh" rules list >"$scratch/list"
grep -q "$rid active answer" "$scratch/list"
echo "PASS: distinct personal answers draft a rule, only a confirmed person accepts"

e="$(add "$q")"
check "$e" '.state=="todo" and .hold.answered_by=="agent" and .hold.answer=="markdown" and (.hold.receipt|length)>0'
token="$(_task_get p "$e" | jq -r .hold.receipt)"
grep -q "rules undo p $e $token" "$scratch/add"
_task_cli_show "$e" --plan p >"$scratch/show"
grep -q "rules undo p $e $token" "$scratch/show"
deny person cmd_rules undo p "$e" old
person cmd_rules undo p "$e" "$token"
check "$e" '.state=="held" and .hold.answer=="" and .hold.answered_by==null and .hold.receipt==null'
deny person cmd_rules undo p "$e" "$token"
rule accept "$rid"
_task_cli_hold "$b" --plan p --reason "$q" 2>"$scratch/receipt"
check "$b" '.state=="todo" and .hold.answer=="markdown"'
grep -q "rules undo p $b" "$scratch/receipt"
_task_update p "$b" '.state="running" | .attempts+=1'
deny person cmd_rules undo p "$b" "$(_task_get p "$b" | jq -r .hold.receipt)"
check "$b" '.state=="running"'
echo "PASS: automatic answers include a durable undo receipt, stale undo cannot interrupt work"

flow="$(_task_new p '{"title":"Which format?","gate":true,"hold_after_deps":true}')"
_ff_hold p "$flow" "captain's decision: Which format? Decide: task release $flow --answer" 2>"$scratch/flow"
check "$flow" '.state=="todo" and .hold.answer=="markdown" and .hold.answered_by=="agent"'
grep -q "rules undo p $flow" "$scratch/flow"
placeholder="$(_task_new p '{"title":"Inspect access","state":"held","flow_expansion":"unit"}')"
_task_update p "$placeholder" '.state="todo"'
check "$placeholder" '.state=="todo" and .hold.answered_by==null'
mkdir -p "$OSRC_HOME/plans/other/tasks"
echo '{"name":"other","repo":""}' > "$OSRC_HOME/plans/other/plan.json"
other="$(_task_cli_add notes --plan other --hold "$q" 2>/dev/null)"
_task_get other "$other" | jq -e '.state=="held"' >/dev/null
echo "PASS: flow decisions match, staged tasks and other projects stay separate"

for k in paid money delete irreversible access public publish; do
  t="$(_task_cli_add notes --plan p 2>/dev/null)"
  _task_cli_hold "$t" --plan p --reason "$q" --risk "$k" >/dev/null
  check "$t" '.state=="held" and .hold.person_only'
  deny _task_cli_release "$t" --plan p --answer yes --by agent --done
  deny _task_cli_hold "$t" --plan p --reason safe --risk reversible
  check "$t" '.state=="held" and .hold.answer==""'
done
deny _task_cli_done "$t" --plan p --force
deny _task_cli_release "$t" --plan p --answer yes --by person
deny _task_cli_release "$t" --plan p --answer yes
_task_cli_cancel "$t" --plan p
_task_cli_retry "$t" --plan p
check "$t" '.state=="held" and .hold.person_only'
deny _task_cli_release "$t" --plan p --answer yes
person _task_cli_release "$t" --plan p --answer no --done <<<"$t"
check "$t" '.state=="done" and .hold.answered_by=="person" and .result=="no"'
staged="$(_rules_add_now=false add "$q")"
check "$staged" '.state=="held" and .hold.pending_risk'
deny _task_cli_release "$staged" --plan p --answer yes
_task_cli_hold "$staged" --plan p --reason "$q" --risk paid >/dev/null
check "$staged" '.state=="held" and .hold.risk=="paid" and .hold.person_only'
for reason in 'Pay now?' 'Delete backups?' 'Grant access?' 'Post publicly?'; do
  t="$(add "$reason")"
  deny _task_cli_release "$t" --plan p --answer yes
  check "$t" '.state=="held" and .hold.person_only'
done
t="$(_task_cli_add 'Publish the report' --plan p --hold "$q" 2>/dev/null)"
check "$t" '.state=="held" and .hold.person_only'
_task_cli_hold "$d" --plan p --reason "choose color" --default blue --until +1h >/dev/null
_task_update p "$d" '.hold.until_epoch=1'
_task_update p "$t" '.hold.default="yes" | .hold.until_epoch=1'
_ff_apply_defaults p
check "$d" '.hold.defaulted and .hold.answered_by=="default" and .hold.answer=="blue"'
check "$t" '.state=="held" and .hold.answer==""'
[ -z "$(_ff_next_default p)" ]
echo "PASS: risky decisions reject agents, defaults and downgrades, safe defaults are attributed"

rule delete "$rid"
answer "$(add "$q")" markdown
answer "$(add "$q")" markdown
[ -z "$(cmd_rules list)" ]
python3 -I - "$OSRC_HOME/rules.sqlite" "$rid" <<'PY'
import json, sqlite3, sys, time
with sqlite3.connect(sys.argv[1]) as db:
    def read():
        return json.loads(db.execute("select data from rules where id=?", (sys.argv[2],)).fetchone()[0])
    row = read()
    assert row["state"] == "deleted" and 30*86400-60 <= row["until"]-time.time() <= 30*86400
    row["until"] = 0
    changed = db.execute("update rules set data=? where id=?", (json.dumps(row),sys.argv[2]))
    assert changed.rowcount == 1 and read()["until"] == 0
PY
answer "$(add "$q")" markdown
[ -z "$(cmd_rules list)" ]
answer "$(add "$q")" markdown
cmd_rules list | grep -q "$rid draft"
echo "PASS: 30-day deletion cooldown, two fresh answers needed after expiry"

review() {
  local id="lane-$1"
  jq -n --arg id "$id" --arg head "$1" --arg url "$scratch/project" \
    '{id:$id,head:$head,url:$url,state:"inflight",lane:"lane",stale:false}' >"$OSRC_HOME/review/items/$id.json"
  cat >"$OSRC_HOME/review/$id.VERDICT" <<'EOF'
VERDICT: CHANGES must-fix=1 nit=0 pre-existing=0
## Must-fix
- Avoid `traceDebug()` in this module
- [x] Ignore `fixed()`
EOF
  _osrc_review_ingest
  jq -e '.state=="verdict"' "$OSRC_HOME/review/items/$id.json" >/dev/null
}
review first
review first
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 1 ]
review second
gid="$(cmd_rules list | awk '$2=="observe" && /traceDebug/ {print $1}')"
[ -n "$gid" ]
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 2 ]
deny cmd_rules enforce "$gid"
deny person cmd_rules accept "$gid"
cd "$scratch/project"
git init -q
git -c user.name=test -c user.email=test@example.invalid commit -qm base --allow-empty
git branch comparison
echo 'traceDebug()' > demo.txt
cmd_guards run --base comparison --mode enforce --json >"$scratch/observe" 2>"$scratch/log" || { cat "$scratch/log"; exit 1; }
jq -e '.passed and any(.failed[]; .guard=="review-rules" and .mode=="observe")' "$scratch/observe" >/dev/null
rule enforce "$gid"
if cmd_guards run --base comparison --json >"$scratch/enforce" 2>"$scratch/log"; then die 'enforced guard did not block'; fi
jq -e '(.passed|not) and any(.failed[]; .guard=="review-rules" and .mode=="enforce")' "$scratch/enforce" >/dev/null
deny person cmd_rules literal "$gid" bad
rule observe "$gid"
person cmd_rules literal "$gid" 'traceDebug(' <<<"$gid"
cmd_guards run --base comparison --json >"$scratch/reverted" 2>"$scratch/log"
jq -e '.passed' "$scratch/reverted" >/dev/null
jq -e 'any(.failed[]; .mode=="observe" and .guard=="review-rules")' "$scratch/reverted" >/dev/null
rule delete "$gid"
review third
review fourth
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 1 ]
echo "PASS: separate review heads draft a literal guard, only personal enforcement blocks"

python3 -I "$S/tests/state_map.py" "$S/../../../../../docs/STATE-MACHINES.md" "$S"
echo "PASS: state map agrees"
