#!/usr/bin/env bash
# Offline. Simulate the terminal and the lane registry, keep the actual release and rule gates.
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
scratch="$(mktemp -d "${TMPDIR%/}/.decisions-test.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state" TMPDIR="$scratch"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0 OSRC_SPEND_OK=0
unset CI OSRC_JOB_DIR OSRC_JOB_TOKEN OSRC_LANE OSRC_PLAN_OWNER CLAUDE_CODE_SESSION_ID
mkdir -p "$HOME" "$OSRC_HOME/owners/captain"
cd "$scratch"
. "$S/lib/jq-text.sh"
. "$S/factory-tasks.sh"
. "$S/lib/supervise_dedupe.sh"
die() { echo "$*" >&2; exit 1; }
_mkdir_claim() { mkdir "$1"; }
_pid_start_identity() { echo local; }
_osrc_proof_in_lane() { return 1; }
_osrc_lane_self() { _OL_SELF=captain; _OL_SELF_KIND=orchestrator; }
_rules_terminal() { return 1; }
terminal() (
  unset CODEX_THREAD_ID CLAUDECODE
  _rules_terminal() { return 0; }
  _rules() {
    python3 -I -c '
import runpy, sys
sys.argv.pop(0)
sys.stdin.isatty = sys.stderr.isatty = lambda: True
runpy.run_path(sys.argv[0], run_name="__main__")
' "$_RULES_PY" "$OSRC_HOME" "$@"
  }
  "$@"
)
deny() { if ( "$@" ) </dev/null > refusal 2>&1; then die "unexpected success"; fi; }
use_plan() { echo "$1" > "$OSRC_HOME/plans/current"; }
setup_plan() {
  mkdir -p "$OSRC_HOME/plans/$1/tasks"
  jq -cn --arg name "$1" --arg repo "$2" '{name:$name,repo:$repo}' > "$OSRC_HOME/plans/$1/plan.json"
}
add() { _task_cli_add notes --plan p --hold "$1" 2>add.log; }
reply() { _task_cli_release "$1" --plan p --by person --answer "$2" --said "$3"; }
find_json() { cmd_rules find "$1" --json; }
setup_plan p "$scratch/project"
setup_plan shared "$scratch/project"
setup_plan other "$scratch/other"
setup_plan first ""
setup_plan second ""
use_plan p
db="$OSRC_HOME/rules.sqlite"
python3 -I - "$db" "$S/lib" <<'PY'
import sqlite3, sys
sys.path.insert(0, sys.argv[2])
import decision_memory
class FailIndex(sqlite3.Connection):
    def execute(self, sql, *args):
        if "CREATE UNIQUE INDEX" in sql:
            raise sqlite3.OperationalError("interrupted")
        return super().execute(sql, *args)
with sqlite3.connect(sys.argv[1], factory=FailIndex) as db:
    db.execute("CREATE TABLE rules(id TEXT PRIMARY KEY, data TEXT NOT NULL)")
    assert db.execute("""INSERT INTO rules VALUES ('old','{"state":"learning"}')""").rowcount == 1
try:
    decision_memory.upgrade(db)
except sqlite3.OperationalError as e:
    assert str(e) == "interrupted"
else:
    raise AssertionError("upgrade did not fail")
assert db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall() == [('rules',)]
assert db.execute("SELECT * FROM rules").fetchone() == ('old', '{"state":"learning"}')
db.close()
PY
[ "$(find_json unseen)" = '[]' ]
[ "$(cmd_rules find unseen)" = 'Nothing found.' ]
python3 -I - "$db" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("SELECT * FROM rules").fetchone() == ('old', '{"state":"learning"}')
    assert db.execute("SELECT count(*) FROM decisions").fetchone() == (0,)
PY
echo "PASS: failed upgrade rolls back, next lookup upgrades the original rules in place"

python3 -I - "$S/lib" <<'PY'
import sqlite3, sys
sys.path.insert(0, sys.argv[1])
import decision_memory as memory

same = [
    ("Which notes format?", "What format should we use for notes?"),
    ("Notes format preference?", "Preferred notes format?"),
    ("Which color for the checkout button?", "Checkout button colour?"),
    ("How many days should we keep logs?", "How many days should we retain logs?"),
    ("What is the default export format?", "Default export format?"),
]
different = [
    ("Preferred notes font?", "Preferred notes format?"),
    ("Preferred notes style?", "Preferred notes format?"),
    ("Which notes format?", "Notes?"),
    ("Which notes format?", "Which invoice format?"),
    ("Which notes format?", "Which meeting notes format?"),
    ("Release notes for desktop?", "Release notes for mobile?"),
    ("Copy logs from staging to production?", "Copy logs from production to staging?"),
    ("Keep build logs for 30 days?", "Keep build logs for 90 days?"),
    ("Publish the release notes now?", "Do not publish the release notes now?"),
    ("Who approves the release?", "When is the release approved?"),
    ("Use Markdown or HTML?", "Use Markdown and HTML?"),
    ("Indent width?", "Indent width in docs?"),
]
with sqlite3.connect(":memory:") as db:
    memory.upgrade(db)
    for i, (previous, query) in enumerate(same + different):
        scope = str(i)
        memory.record_decision(db, scope, previous, "Example", "fixture", "")
        rows = memory.find(db, scope, query, current_only=True)
        assert bool(rows) == (i < len(same)), (previous, query, rows)
        if rows:
            assert len(rows) == 1 and rows[0]["match"] == "partial" and not rows[0]["reusable"]
print("PASS: reworded questions match, changes of subject, scope, direction or intent do not")
PY

q="Which notes format?"
t="$(add "$q")"
_task_update p "$t" '.hold.options=["Markdown","HTML"]'
words='  Markdown "only" `touch RAN`  '
reply "$t" md "$words"
find_json "$q" | jq -e --arg w "$words" --arg src "p/$t" '
  length==1 and (.[0] | .said==$w and .source==$src and .relayed_by=="captain" and .date!=null
  and .options==["Markdown","HTML"] and .match=="exact" and .state=="current")'
old="$(find_json "$q" | jq -r '.[0].id')"
[ -z "$(cmd_rules list)" ]
_task_cli_release "$(add "$q")" --plan p --by agent --answer skipped
_task_update p "$(add "$q")" '.state="todo" | .hold += {answered_by:"default",defaulted:true,answer:"html"}'
[ "$(find_json "$q" | jq length)" = 1 ]
use_plan shared
find_json 'notes format preference?' | jq -e --arg id "$old" '.[0].id==$id and .[0].match=="partial"'
use_plan other
[ "$(find_json "$q")" = '[]' ]
deny cmd_rules forget "$old" --said forget
use_plan first
terminal cmd_rules decide "$q" --said "Plain text" <<<decide
use_plan second
[ "$(find_json "$q")" = '[]' ]
use_plan p
echo "PASS: exact personal words once, agent and deadline excluded, repository and plan boundaries"

deny terminal cmd_rules decide "$q" --said nope
deny cmd_rules decide "$q" --said " "
deny cmd_rules decide "$q"
bad_lane() ( export OSRC_LANE=worker; "$@"; )
deny bad_lane cmd_rules decide "$q" --said nope
deny bad_lane cmd_rules forget "$old" --said forget
unregistered() ( _osrc_lane_self() { _OL_SELF=gone; _OL_SELF_KIND=orchestrator; }; "$@"; )
deny unregistered cmd_rules decide "$q" --said nope
secret="sk-$(printf '%020d' 0)"
long="$(printf '%0501d' 1)"
export OSRC_SECRET_ALLOW_VALUE=1
deny cmd_rules decide "$q" --said "$long $secret"
deny terminal cmd_rules decide "$q" --said "$secret"
deny reply "$(add "$q")" "$secret" "plain"
deny reply "$(add "$q")" "plain" "$secret"
[ "$(find_json "$q" | jq length)" = 1 ]
cmd_rules decide '  WHICH   notes format' --said html
find_json "$q" | jq -e --arg id "$old" '
  length==2 and .[0].said=="html" and .[0].replaces==$id and .[1].state=="superseded"'
cmd_rules find "$q" > shown
grep -Fq "replaces $old" shown
grep -Fq '`touch RAN`' shown
[ ! -e RAN ]
deny terminal cmd_rules forget "$old"
terminal cmd_rules forget "$old" <<<"$old"
[ "$(find_json "$q" | jq length)" = 1 ]
python3 -I - "$db" "$old" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("SELECT state,data FROM decisions WHERE id=?", (sys.argv[2],)).fetchone() == ("forgotten","{}")
    assert not any("touch RAN" in row[0] for row in db.execute("SELECT data FROM rules"))
PY
cmd_rules decide "Long sample?" --said "$long"
find_json "Long sample?" | jq -e '.[0] | (.said|length)==500 and (.reusable|not)'
echo "PASS: confirmation, registered relay, full secret scan, supersession and permanent removal"

for w in 'for now' maybe 'I guess' probably 'just this once' 'this time' 'go ahead' yes; do
  cmd_rules decide 'Accent color?' --said "$w"
done
find_json 'Accent color?' | jq -e 'length==8 and all(.[]; .reason!="" and (.reusable|not))'
for w in 'maybe blue' 'maybe blue'; do reply "$(add 'Color scheme?')" blue "$w"; done
for w in 'Pay now?' 'Delete it?' 'Grant access?' 'Publish it?'; do
  cmd_rules decide "$w" --said agreed
  find_json "$w" | jq -e '.[0].reason=="risk or nonlocal action"'
done
t="$(add 'Accent color?')"
_task_cli_hold "$t" --plan p --reason 'Accent color?' --risk paid >/dev/null
reply "$t" blue blue
cmd_rules find 'Accent color?' > shown
grep -Fq 'asks every time' shown
[ -z "$(cmd_rules list)" ]
echo "PASS: hedged relay quotes, approvals, risk words and labels never draft a rule"

cmd_rules decide 'Preferred notes font?' --said $'large\e[31m\nNEXT fake'
cmd_rules decide 'Preferred notes style?' --said casual
t="$(add 'Preferred notes format?')"
_task_cli_show "$t" --plan p > shown
[ "$(grep -c 'You decided before:' shown)" = 1 ]
grep -Fq -- '-> "html" (similar question' shown
if grep -Eq 'Preferred notes (font|style)' shown; then die "unrelated decision shown"; fi
grep -q 'similar question' shown
_task_cli_show "$(add 'Preferred notes style?')" --plan p > exact
[ "$(grep -c 'You decided before: "Preferred notes style?" -> "casual" (20' exact)" = 1 ]
[ "$(grep -c 'You decided before:' exact)" = 1 ]
_plan_cli_show p > card
grep -q 'You decided before:' card
_task_get p "$t" | jq -e '.state=="held" and .hold.answer=="" and (.hold.default // "")=="" and (tostring|contains("You decided before:")|not)'
_sv_lock_try() { return 0; }
_sv_lock_rel() { :; }
_sv_num() { echo 30; }
_sv_now() { echo 100000; }
next="osrc task release $t --plan p --answer '<your answer>'"
row="$(printf '2\t100000\tquestion\tplan.p\tplan p needs you: %s: held: Preferred notes format?\t%s\tid' "$t" "$next")"
_sv_deliver "$scratch/ledger" "$row" batch > event
grep -q '^EVENT question .*You decided before:' event
grep -Fxq "NEXT $next" event
[ -z "$(_rules_event plan.p "$next" "$t: held: Earlier question")" ]
[ "$(wc -l < event)" -eq 2 ]
if grep -q $'\e' event shown || grep -q 'You decided before:' ledger; then die "unsafe display"; fi
echo "PASS: at most two local hints, clean event lines, task and ledger unchanged"

for i in 1 2; do reply "$(add 'Indent width?')" four 'Use four spaces'; done
rid="$(cmd_rules list | awk '$2=="draft"{print $1}')"
cmd_rules accept "$rid" --said 'Use this answer'
_task_get p "$(add 'Indent width?')" | jq -e '.state=="todo" and .hold.answer=="four"'
_task_get p "$(add 'Indent width in docs?')" | jq -e '.state=="held"'
cmd_rules decide 'Indent width?' --said two
_task_get p "$(add 'Indent width?')" | jq -e '.state=="held"'
cmd_rules forget "$(find_json 'Indent width?' | jq -r '.[0].id')" --said 'Forget two'
find_json 'Indent width?' | jq -e 'length==2 and all(.[]; .state=="superseded")'
echo "PASS: only accepted exact rules release, changed or forgotten answers never revive earlier ones"

t="$(add 'Preferred spacing?')"
terminal _task_cli_release "$t" --plan p --answer '  narrow  ' --by person --done <<<"$t"
find_json 'Preferred spacing?' | jq -e '.[0].said=="  narrow  " and .[0].relayed_by==null'
reply "$(add 'Preferred spacing?')" '  narrow  ' 'Use narrow spacing'
cmd_rules forget "$(find_json 'Preferred spacing?' | jq -r '.[0].id')" --said 'Forget that'
[ -z "$(cmd_rules list)" ]
echo "PASS: direct terminal release keeps exact words and forgetting a rule example clears its draft"

python3 -I - "$db" "$S" <<'PY'
import sqlite3, subprocess, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("BEGIN EXCLUSIVE")
    result = subprocess.run(["bash", sys.argv[2]+"/outsourcerer.sh", "rules", "find", "notes"],
                            capture_output=True, text=True, timeout=60)
    assert result.returncode and "decisions are unavailable" in result.stderr, result
PY
find_json "$q" | jq -e '.[0].said=="html"'
export OSRC_HOME="$scratch/damaged"
setup_plan p ""
use_plan p
mkdir -p "$OSRC_HOME/owners/captain"
printf 'damaged database contents' > "$OSRC_HOME/rules.sqlite"
t="$(add "$q")"
grep -i 'decisions are unavailable' add.log
_task_get p "$t" | jq -e '.state=="held"'
reply "$t" local local 2>error
grep -i 'decisions are unavailable' error
_task_get p "$t" | jq -e '.state=="todo" and .hold.answer=="local"'
echo "PASS: lock timeout, retry and damaged store leave the hold and release usable"
