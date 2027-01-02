#!/usr/bin/env bash
# Offline task, scheduler, verdict and guard integration with a mocked local terminal.
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
scratch="$(mktemp -d "${TMPDIR%/}/.rules-test.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state" TMPDIR="$scratch"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0
export OSRC_SPEND_OK=0
mkdir -p "$HOME" "$OSRC_HOME/plans/p/tasks" "$OSRC_HOME/review/items" "$scratch/project"
echo '{"name":"p","repo":""}' > "$OSRC_HOME/plans/p/plan.json"
cd "$scratch"
python3 -I "$S/tests/hygiene_cases.py" Rules
python3 -I "$S/tests/repeat_cases.py"
python3 -I "$S/tests/terminal_cases.py"
. "$S/lib/jq-text.sh"
. "$S/lib/perm.sh"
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
    unset OSRC_JOB_DIR OSRC_JOB_TOKEN CODEX_THREAD_ID CLAUDECODE CLAUDE_CODE_SESSION_ID CI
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
for edit in '.hold.answer="yes"' '.hold.reason=""' '.hold.reason="different"' '.hold.risk="paid"' '.hold.pending_risk=true' '.title="different"'; do
  deny _task_update p "$t" "$edit"
done
mkdir -p "$OSRC_HOME/hub/decisions"
jq -n --arg id "$t" '[{id:$id,q:"Which format?",revision:"v1",risk:"publish"}]' > "$OSRC_HOME/hub/decisions/p.json"
python3 -I "$S/lib/hub_answers.py" "$OSRC_HOME" answer captain no p "$t" --revision v1 --note yes --said yes
hub_answer="$(jq -er '.note' "$OSRC_HOME/hub/answers/p--$t.json")"
confirmed_release="p/$t" CI=1 deny _task_update p "$t" '.state="todo" | .hold.answer=$a | .hold.answered_by="person"' --arg a "$hub_answer"
deny _task_update p "$t" '.state="canceled" | del(.hold)'
deny _task_update p "$t" '.state="todo" | .hold.answer="yes" | .hold.answered_by="person"'
deny _task_cli_release "$t" --plan p --answer yes --by person
deny _task_cli_release "$t" --plan p --answer yes
_task_cli_cancel "$t" --plan p
for state in done verifying running failed; do
  deny _task_update p "$t" '.state=$s | del(.hold)' --arg s "$state"
done
_task_update p "$t" '.state="failed"'
deny _task_update p "$t" '.state="running"'
_task_cli_retry "$t" --plan p
check "$t" '.state=="held" and .hold.person_only'
deny _task_cli_release "$t" --plan p --answer yes
person _task_cli_release "$t" --plan p --answer no --done <<<"$t"
check "$t" '.state=="done" and .hold.answered_by=="person" and .result=="no"'
staged="$(_task_new p '{"title":"legacy","state":"held","hold":{"reason":"Which format?","answer":"","pending_risk":true,"learn":false}}')"
check "$staged" '.state=="held" and .hold.pending_risk'
for edit in '.state="running"' '.state="canceled" | del(.hold)' '.hold.pending_risk=false' '.hold.reason="different"'; do
  deny _task_update p "$staged" "$edit"
done
deny _task_cli_release "$staged" --plan p --answer yes
deny _task_cli_hold "$staged" --plan p --reason "$q" --risk reversible
deny _task_cli_hold "$staged" --plan p --reason "$q" --risk paid
answer "$staged" no
check "$staged" '.state=="todo" and .hold.answered_by=="person" and (.hold.pending_risk|not)'
(
  . "$S/lib/factory-start.sh"
  _osrc_fp_jq() { _ft_jq "$@"; }
  _osrc_fp_check() { :; }
  _osrc_fp_max_parallel() { echo 1; }
  _plan_price_notice() { :; }
  _osrc_fo_report() { :; }
  cmd_plan_run() { :; }
  mkdir -p "$OSRC_HOME/plans/setup/tasks"
  echo '{"name":"setup","repo":""}' > "$OSRC_HOME/plans/setup/plan.json"
  echo "notes | write notes | hold=$q | risk=paid | default=yes | until=+1h" > "$scratch/plan"
  _task_cli_hold() { die "plan wrote an incomplete hold"; }
  cmd_plan_start setup "$scratch/plan" --max-parallel 1
  cmd_plan_start setup "$scratch/plan" --max-parallel 1
  _task_list setup | jq -e 'length==1 and (.[0].hold | .person_only and .risk=="paid" and .default=="yes")' >/dev/null
)
staged="$(_task_cli_add notes --plan p 2>/dev/null)"
_task_cli_hold "$staged" --plan p --reason "$q" --risk paid --default yes --until +1h >/dev/null
check "$staged" '.state=="held" and .hold.risk=="paid" and .hold.person_only'
for reason in 'Pay now?' 'Delete backups?' 'Grant access?' 'Post publicly?'; do
  t="$(add "$reason")"
  check "$t" '.state=="held" and (.hold.person_only|not)'
  _task_cli_release "$t" --plan p --answer yes --by agent
done
cmd_rules list --risk-report | grep -F 'Risk words in 4/'
t="$(_task_cli_add 'Publish the report' --plan p --hold "$q" 2>/dev/null)"
cmd_rules list --risk-report | grep -F 'Risk words in 5/'
_rules_help | grep -F -- '--risk-report'
check "$t" '.state=="held" and (.hold.person_only|not)'
for delivery in branch pr; do
  t="$(_task_cli_add notes --plan p --deliver "$delivery" --hold "$q" 2>/dev/null)"
  check "$t" '.state=="held" and (.hold.person_only|not)'
  _task_cli_release "$t" --plan p --answer yes --by agent
done
coding() { _task_cli_add notes --plan p --prompt 'remove the unused token helper, then merge' --hold "$1" 2>/dev/null; }
# A copy with the old word gate restored must fail the very same assertion.
cp "$S"/lib/decision_*.py "$S/lib/rules_history.py" "$S/lib/native_path.py" "$scratch/"
sed 's/h\["person_only"\] = person_only(task)/h["person_only"] = risky(task)/' "$_RULES_PY" > "$scratch/broken.py"
broken="$(_RULES_PY="$scratch/broken.py" coding "$q")"
ordinary_check() { jq -e '.state=="held" and .hold.person_only==false' "$(_task_file p "$1")" >/dev/null; }
deny ordinary_check "$broken"
jq -e '.hold.person_only==true' "$(_task_file p "$broken")" >/dev/null
ordinary="$(coding "$q")"
ordinary_check "$ordinary"
_task_cli_release "$ordinary" --plan p --answer merge --by agent
check "$ordinary" '.state=="todo" and .hold.answered_by=="agent"'
answer "$(coding 'Which theme?')" blue
answer "$(coding 'Which theme?')" blue
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 1 ]
echo "PASS: coding words and delivery targets exclude rules without requiring a person"
_task_cli_hold "$d" --plan p --reason "choose color" --default blue --until +1h >/dev/null
_task_update p "$d" '.hold.until_epoch=1'
due="$(coding "$q")"
_task_cli_hold "$due" --plan p --reason "$q" --default html --until +1h >/dev/null
check "$due" '.state=="held" and .hold.person_only==false'
_task_update p "$due" '.hold.until_epoch=1'
legacy="$(coding "$q")"
_factory_write_json "$(_task_file p "$legacy")" "$(_task_get p "$legacy" | jq '.hold.default="html" | .hold.until_epoch=2 | .hold.person_only=true')"
check "$legacy" '.hold.person_only==false'
_factory_write_json "$(_task_file p "$staged")" "$(_task_get p "$staged" | jq '.hold.until_epoch=1')"
deny _task_cli_release "$staged" --plan p --answer yes --by agent
_ff_apply_defaults p
check "$d" '.hold.defaulted and .hold.answered_by=="default" and .hold.answer=="blue"'
check "$due" '.hold.defaulted and .hold.answered_by=="default" and .hold.answer=="html"'
check "$legacy" '.hold.defaulted and .hold.answered_by=="default" and .hold.answer=="html"'
check "$staged" '.state=="held" and .hold.answer=="" and .hold.person_only'
[ -z "$(_ff_next_default p)" ]
echo "PASS: explicit paid risk blocks defaults and agents, ordinary and legacy holds use defaults"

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
grep -q "$rid draft" <<<"$(cmd_rules list)"
echo "PASS: 30-day deletion cooldown, two fresh answers needed after expiry"

. "$S/lib/handover.sh"
. "$S/lib/lanemsg.sh"
. "$S/lib/proof.sh"
export OSRC_JOBS="$OSRC_HOME/jobs"
mkdir -p "$OSRC_HOME/owners/captain" "$OSRC_JOBS/worker" "$scratch/bin"
printf '#!/usr/bin/env bash\nexit 1\n' > "$scratch/bin/tmux"
chmod +x "$scratch/bin/tmux"
chat() (
  unset OSRC_JOB_DIR OSRC_JOB_TOKEN CI OSRC_LANE TMUX
  export CLAUDE_CODE_SESSION_ID=captain CLAUDECODE=1 CLAUDE_CODE_CHILD_SESSION=1 CODEX_THREAD_ID=chat
  export PATH="$scratch/bin:$PATH"
  have() { [ "$1" != tmux ] && command -v "$1" >/dev/null; }
  "$@"
)
worker() (
  _osrc_lane_ancestors() { echo 12345; }
  echo 12345 > "$OSRC_JOBS/worker/pid"
  "$@"
)
relay_answer() { _task_cli_release "$staged" --plan p --answer no --by person --said "$1"; }
deny chat worker relay_answer "No thanks"
deny chat worker cmd_rules accept "$rid" --said "Use it"
: > "$OSRC_JOBS/worker/pid"
for marker in OSRC_LANE=lane OSRC_JOB_DIR=job OSRC_JOB_TOKEN=job CI=1 CLAUDE_CODE_SESSION_ID=unknown; do
  blocked() ( export "$marker"; "$@"; )
  deny chat blocked relay_answer "No thanks"
  deny chat blocked cmd_rules accept "$rid" --said "Use it"
done
deny chat relay_answer ""
grep -q -- '--said needs' "$scratch/refusal"
[ "$(wc -l < "$scratch/refusal")" -eq 1 ]
deny chat cmd_rules accept "$rid" --said '   '
grep -q -- '--said needs' "$scratch/refusal"
deny chat cmd_rules accept "$rid" --said
deny chat _task_cli_release "$staged" --plan p --answer no --by agent --said no
check "$staged" '.state=="held" and .hold.answer==""'
grep -q "$rid draft" <<<"$(cmd_rules list)"
echo "PASS: workers with inherited ownership, lanes, jobs, CI, unknown owners and blank quotes cannot relay"

words=$'  No, "skip it".\nKeep $(false) as text.  '
chat bash "$S/outsourcerer.sh" task release "$staged" --plan p --answer no --by person --said "$words"
_task_get p "$staged" | jq -e --arg words "$words" '
  .state=="todo" and (.hold | .answered_by=="person" and .relayed_by=="captain" and .said==$words)' >/dev/null
jq -es --arg id "$staged" --arg words "$words" '
  any(.[]; .task==$id and .to=="todo" and .answered_by=="person" and .relayed_by=="captain" and .said==$words)' \
  "$OSRC_HOME/plans/p/events.jsonl" >/dev/null
_task_cli_show "$staged" --plan p > "$scratch/show"
grep -Fq 'answer relayed by captain: ' "$scratch/show"
grep -Fq 'Keep $(false) as text.' "$scratch/show"
_task_cli_hold "$staged" --plan p --reason "Another question" >/dev/null
check "$staged" '.hold.relayed_by==null and .hold.said==null'
long="$(python3 -I -c 'print("é"*501)')"
chat _task_cli_release "$staged" --plan p --by person --said "$long" --answer blue --done
check "$staged" '.state=="done" and (.hold.said|length)==500'
echo "PASS: chat replies retain the session and first 500 characters in the task, display and event"

chat bash "$S/outsourcerer.sh" rules accept "$rid" --said "Use markdown"
grep -q "accept relayed by captain: 'Use markdown'" <<<"$(cmd_rules list)"
automatic="$(add "$q")"
check "$automatic" '.hold.answered_by=="agent" and (.hold.rule_receipt | .answered_by=="person" and .relayed_by=="captain" and .said=="Use markdown")'
grep -q 'Acceptance relayed by captain' "$scratch/add"
jq -es --arg id "$automatic" 'any(.[]; .task==$id and .event=="rule" and .rule_receipt.said=="Use markdown")' \
  "$OSRC_HOME/plans/p/events.jsonl" >/dev/null
token="$(_task_get p "$automatic" | jq -r .hold.receipt)"
chat cmd_rules undo p "$automatic" "$token" --said "Ask me again"
check "$automatic" '.state=="held" and .hold.answered_by==null and .hold.undo_receipt.said=="Ask me again"'
jq -es --arg id "$automatic" 'any(.[]; .task==$id and .to=="held" and .relayed_by=="captain" and .said=="Ask me again")' \
  "$OSRC_HOME/plans/p/events.jsonl" >/dev/null
chat cmd_rules accept "$rid" --said "Keep markdown"
chat cmd_rules pause "$rid" --said "Pause markdown"
grep -q "pause relayed by captain: 'Pause markdown'" <<<"$(cmd_rules list)"
for reply in "Use blue" "Blue again"; do
  chat _task_cli_release "$(add 'Which accent?')" --plan p --by person --answer blue --said "$reply"
done
accent="$(cmd_rules list | awk '/Use blue/ && /Blue again/ {print $1}')"
[ -n "$accent" ]
chat cmd_rules delete "$accent" --said "Forget blue"
python3 -I - "$OSRC_HOME/rules.sqlite" "$accent" <<'PY'
import json, sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    rule = json.loads(db.execute("select data from rules where id=?", (sys.argv[2],)).fetchone()[0])
    assert rule["state"] == "deleted" and rule["receipt"] == dict(
        answered_by="person", relayed_by="captain", said="Forget blue", action="delete")
PY
echo "PASS: rule examples, acceptance, automatic receipts, undo, pause and deletion preserve the relay"
for help in _task_cli_help _rules_help; do
  "$help" > "$scratch/help"
  grep -q 'Pass only words the user really wrote about this question' "$scratch/help"
  grep -q 'Silence, or an earlier answer to something else, is not an answer' "$scratch/help"
done
echo "PASS: both help pages explain what counts as a chat answer"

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
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 2 ]
cmd_rules list | grep -F 'observe guard' | grep -F 'review/items/lane-first.json' | grep -F 'fired 0' >/dev/null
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
cmd_rules list | grep -E 'evaluated 2, fired 2, last fired [0-9]{4}-' >/dev/null
deny person cmd_rules literal "$gid" bad
rule observe "$gid"
person cmd_rules literal "$gid" 'traceDebug(' <<<"$gid"
chat cmd_rules literal "$gid" 'traceDebug(' --said 'Match this prefix'
chat cmd_rules enforce "$gid" --said 'Block that'
chat cmd_rules observe "$gid" --said 'Just warn'
grep -q "observe relayed by captain: 'Just warn'" <<<"$(cmd_rules list)"
cmd_guards run --base comparison --json >"$scratch/reverted" 2>"$scratch/log"
jq -e '.passed' "$scratch/reverted" >/dev/null
jq -e 'any(.failed[]; .mode=="observe" and .guard=="review-rules")' "$scratch/reverted" >/dev/null
# Age a fresh literal without sleeping. A scan that hits on the boundary must win.
person cmd_rules literal "$gid" 'unused()' <<<"$gid"
age_guard() {
  python3 -I - "$OSRC_HOME/rules.sqlite" "$gid" "$1" "$2" <<'PY'
import json, sqlite3, sys, time
with sqlite3.connect(sys.argv[1]) as db:
    r = dict(first_evaluation=int(time.time())-int(sys.argv[3])*86400, evaluations=int(sys.argv[4]))
    assert db.execute("INSERT OR REPLACE INTO guard_stats VALUES(?,?)", (sys.argv[2], json.dumps(r))).rowcount == 1
    assert json.loads(db.execute("SELECT data FROM guard_stats WHERE id=?", (sys.argv[2],)).fetchone()[0]) == r
PY
}
scan_guard() { OSRC_GUARD_DIFF="$scratch/diff" _rules guard "$scratch/project"; }
printf '@@ -0,0 +1 @@\n+clean\n' > "$scratch/diff"
age_guard 29 29
scan_guard
cmd_rules list | grep 'observe guard.*evaluated 30, fired 0' >/dev/null
age_guard 30 28
scan_guard
cmd_rules list | grep 'observe guard.*evaluated 29, fired 0' >/dev/null
rule enforce "$gid"
scan_guard
cmd_rules list | grep 'enforce guard.*consider retirement' >/dev/null
rule observe "$gid"
scan_guard
cmd_rules list | grep 'retired guard.*No hits' >/dev/null
printf '@@ -0,0 +1 @@\n+unused()\n' > "$scratch/diff"
scan_guard
cmd_rules list | grep 'retired guard.*evaluated 31, fired 0' >/dev/null
review replay
cmd_rules list | grep 'observe guard.*replay.*evaluated 0, fired 0' >/dev/null
age_guard 30 29
deny scan_guard
cmd_rules list | grep 'observe guard.*evaluated 30, fired 1' >/dev/null
# The open guard recorded HEAD. Its fix must come later.
deny person cmd_rules fix "$gid" "$(git rev-parse HEAD)" guard
grep -q 'choose a fix after' "$scratch/refusal"
echo 'clean' > demo.txt
git add demo.txt
git -c user.name=test -c user.email=test@example.invalid commit -qm fix
sha="$(git rev-parse HEAD)"
OSRC_LANE=worker deny person cmd_rules fix "$gid" "$sha" guard
grep -q 'local terminal' "$scratch/refusal"
deny env OSRC_JOB_DIR=worker bash "$S/outsourcerer.sh" rules fix "$gid" "$sha" guard
grep -q 'local terminal' "$scratch/refusal"
deny bash "$S/outsourcerer.sh" rules fix "$gid" "$sha" guard --said yes
grep -q 'Use rules fix' "$scratch/refusal"
deny bash "$S/outsourcerer.sh" rules fix "$gid" "$sha" guard
grep -q 'local terminal' "$scratch/refusal"
person cmd_rules fix "$gid" "$sha" guard <<<"$gid"
rule enforce "$gid"
echo 'unused()' > demo.txt
git add demo.txt
git -c user.name=test -c user.email=test@example.invalid commit -qm regression
python3 -I - "$OSRC_HOME/rules.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("INSERT INTO rules VALUES('broken','{}')").rowcount == 1
    assert db.execute("SELECT data FROM rules WHERE id='broken'").fetchone() == ('{}',)
PY
deny bash "$S/outsourcerer.sh" guards run --base comparison --json
grep -q 'review-rules' "$scratch/refusal"
cmd_rules list | grep "$gid.*returned, returns 1" >/dev/null
jq -n --arg repo "$scratch/project" '{name:"notice",repo:$repo}' > "$scratch/plan.json"
mkdir -p "$OSRC_HOME/plans/notice/tasks"
cp "$scratch/plan.json" "$OSRC_HOME/plans/notice/plan.json"
for poll in 1 2; do
  bash "$S/outsourcerer.sh" plan show notice >>"$scratch/notices" 2>&1
done
[ "$(grep -c "Mistake returned $gid" "$scratch/notices")" = 1 ]
rule observe "$gid"
rule delete "$gid"
review third
review fourth
[ "$(cmd_rules list | wc -l | tr -d ' ')" = 1 ]
echo "PASS: separate review heads draft a literal guard, only personal enforcement blocks"
_rules finding "$(_task_file p "$staged")" <<'EOF'
- Avoid `factoryDebug()` in this module
EOF
cmd_rules list | grep 'observe guard.*factoryDebug' | grep -F "plans/p/tasks/$staged.json"

python3 -I "$S/tests/state_map.py" "$S/../../../../../docs/STATE-MACHINES.md" "$S"
echo "PASS: state map agrees"

# Keep a refused finding out of both the rule and the next task prompt.
(
  export OSRC_JOBS="$OSRC_HOME/jobs"
  cd "$scratch"
  _plan_lock() { :; }
  _plan_unlock() { :; }
  _ff_pair_recover() { :; }
  _task_get() { echo '{"state":"verifying","deps":[]}'; }
  _ff_guard() { echo true; }
  _review_current_locked() { :; }
  _task_list() { echo '[]'; }
  _ff_cmd() { :; }
  _rules() { cat > learned; }
  _task_update() { printf '%s' "$*" > verdict; }
  _ff_hold() { printf '%s' "$*" > held; }
  secret="sk-$(printf '%020d' 0)"
  _FF_VERDICT_LINE="VERDICT: FAIL - remove $secret" _ff_review_failed p t1 '[]' 2> finding-warning
  test ! -e learned
  grep -q 'left out' verdict
  grep -q 'left out' held
  grep -q 'left out' finding-warning
  if grep -qF "$secret" verdict held finding-warning; then exit 1; fi
  # A secret name may have its value beside it, so the line stays in the review the hold points to.
  _FF_VERDICT_LINE="VERDICT: FAIL - OPENROUTER_API_KEY is plainwords" _ff_review_failed p t1 '[]' 2>/dev/null
  test ! -e learned
  grep -q 'Read the review: ' held
  if grep -q plainwords verdict held; then exit 1; fi
  # The verdict reader already left the line out. That is never learned as a finding, and it still warns.
  _FF_VERDICT_SECRET=1 _FF_VERDICT_LINE="Secret check failed. The line was left out." \
    _ff_review_failed p t1 '[]' 2> finding-warning
  test ! -e learned
  grep -q 'left out' finding-warning
  # The same words from a reviewer are an ordinary finding.
  _FF_VERDICT_LINE="VERDICT: FAIL - Secret check failed. The gate missed a case" _ff_review_failed p t1 '[]'
  grep -q 'The gate missed a case' learned
)
