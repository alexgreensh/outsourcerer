#!/usr/bin/env bash
# Exercise the export and the live projection against the same private fixture.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eo pipefail
S="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-facts.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_JOBS="$TMP/osrc/jobs" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$OSRC_HOME/hub/decisions" "$OSRC_JOBS"
. "$S/lib/hub.sh"
. "$S/lib/hub-perf.sh"
. "$S/lib/hub-history.sh"
. "$S/lib/hub_board.sh"
. "$S/lib/hub-limits.sh"
git init -q "$TMP/checkout"
git -C "$TMP/checkout" remote add origin https://example:fake@github.com/Team/Sample.git
repo="$(_osrc_hub_dir_repo "$TMP/checkout")"
test "$repo" = team/sample
test "$(_osrc_hub_gh_slug git@github.com:Team/Sample.git remote)" = team/sample
for value in https://examplegithub.com/team/sample /local/github.com/team/sample local/tree https://other.org/team/sample; do
  test -z "$(_osrc_hub_gh_slug "$value" remote)"
done
echo 'PASS: only GitHub origins yield repository links'

_osrc_hub_tmux_row() { echo '10 75'; }
_osrc_disk_target_paused() { return 1; }
_osrc_hub_done_state() { echo pending; }
_sv_target_screen() { printf 'approval\nAllow writing the report? [command] extra text\n'; }
held="$(_osrc_hub_lane_live_fields '{"id":"h","session":"h","note":"interactive session"}' h)"
project="$(jq -cn --arg repo "$repo" --argjson held "$held" '{
  id:"p", name:"Sample", history:{repo:$repo}, status:"shipped", shippedAt:60,
  reportedAt:"1970-01-01T00:00:50Z", eta:"about 2h",
  lanes:[$held,{id:"j",state:"question",activeAt:72,note:"Pick a date. More.\",\"phase\":\"final_answer\"}}"},
    {id:"s",state:"idle",activeAt:49},{id:"r",reviewNeedsYou:{item:"r"}},
    {id:"l",state:"limit"},{id:"f",proof:{stopped:true}}],
  alerts:[{lane:"s",kind:"stalled",since:55}], decisions:[{id:"D1",q:"Publish?",status:"wait",askedAt:45}]
}')"
board='{"board":{"tasks":[{"short":"To opus56 schemas","task":"Check the schema. Then record it.","status":"Building"},
  {"short":"To opus56 fixes","status":"Queued"},{"short":"Report","status":"Review"},
  {"short":"Split","status":"Done"},{"short":"Split","status":"Done"}]}}'
doc="$(_osrc_hub_truth "$(_osrc_hub_apply_board "$project" "$board")" 7250)"
jq -cn --argjson p "$doc" '{projects:[$p],generated_at:7250}' \
  | python3 -IB "$S/lib/hub_facts.py" "$OSRC_HOME" > "$TMP/export"
jq -e '.projects[0] | .counts == {decide:2,stuck:5,working:0,finished:1,inProgress:2,notStarted:1,total:4}
  and .reopened and (.active|not) and .etaPast and .etaSaid == 50 and .repo == "team/sample"
  and all(.lanes[]; .repo == "team/sample" and (has("_task")|not))
  and .lanes[0].short == "Check the schema." and .lanes[1].short == "Fixes"
  and any(.jobsWaiting[]; .ask == "owner" and .why == "Allow writing the report?" and .since == 75)
  and any(.jobsWaiting[]; .ask == "lead" and .why == "Pick a date." and .since == 72 and .note == "Pick a date. More.")
  and all(.jobsWaiting[]; .why and (.why|length) <= 160 and (.why|contains("phase")|not))' "$TMP/export" >/dev/null
echo 'PASS: one count per displayed task, owner prompts separate from stopped work'
have() { command -v "$1" >/dev/null; }
_osrc_hub_limits_cached() { echo '[{"cap":"weekly<=80","window":"demo7d","used":58}]'; }
cmd_hub_limits | jq -e '.limits[0] | .usable == 22 and .cap == 80' >/dev/null
echo 'PASS: the fast plans refresh keeps the cap'

# Exercise visibility, grouping and the final Python pass with no live processes or network.
(
  export OSRC_HOME="$TMP/old" OSRC_JOBS="$TMP/old/jobs" OSRC_CLAUDE_SESSIONS_DIR="$TMP/registry"
  h="$OSRC_HOME/hub"
  mkdir -p "$h/projects" "$h/history" "$h/status" "$OSRC_JOBS" "$OSRC_CLAUDE_SESSIONS_DIR"
  _osrc_hub_memo_begin() { _OSRC_HUB_MEMO="$h/memo"; mkdir -p "$_OSRC_HUB_MEMO"; }
  _osrc_hub_memo_end() { :; }
  _osrc_hub_cc_rows() { :; }
  _osrc_hub_unowned_project() { :; }
  _osrc_hub_name_finish() { command cat; }
  _osrc_hub_also() { echo '[]'; }
  _osrc_inventory() { :; }
  _survival_export() { echo null; }
  _osrc_hub_build_project() {
    local raw
    raw="$(jq -c "$_OSRC_HUB_DERIVE_JQ"' .derived = (.lanes | dcount + {evidenceAt:0})' "$h/projects/$1.json")"
    _osrc_hub_status_override "$1" "$(_osrc_hub_apply_board "$raw" "$board")"
  }
  _osrc_hub_orch_state() {
    echo "$1" >> "$TMP/checked"
    jq -cn --arg id "$1" '{id:$id,state:(if $id=="fresh" then "idle" else "gone" end),lastAt:0}'
  }
  _osrc_hub_history_cands_fast() { printf '%s\n' 'taken|registry|100|200|done||demo|/fixture' 'free|registry|100|200|done||demo|/fixture'; }
  _osrc_hub_lane_name() { echo "$1"; }
  _osrc_hub_dir_repo() { echo demo/repo; }
  _osrc_hub_history() { _osrc_hub_history_lanes "$1" demo/repo 0 | jq -c '{items:.}'; }
  cat() {
    case "${1:-}" in *.lanes) echo "$1" >> "$TMP/reads" ;; esac
    command cat "$@"
  }
  for sid in first second third; do
    echo "lane-$sid" > "$h/history/$sid.lanes"
    jq -cn --arg id "$sid" '{id:$id,name:$id,reportedAt:(now-172800|todate),lanes:[]}' > "$h/projects/$sid.json"
  done
  echo taken >> "$h/history/first.lanes"
  jq -cn '{id:"held",name:"Held",reportedAt:(now-864000|todate),lanes:[
    {id:"a",state:"approval",session:"a",prompt:"Continue?",activeAt:(now-700000)}]}' > "$h/projects/held.json"
  jq -cn '{id:"back",name:"Back",reportedAt:(now-691200|todate),status:"building",lanes:[]}' > "$h/projects/back.json"
  jq -cn '{restoredBy:"user",restoredAt:(now-86400|todate),prevStatus:"building",cardStatus:"building"}' > "$h/status/back.json"
  jq -c '.id="expired" | .name="Expired"' "$h/projects/back.json" > "$h/projects/expired.json"
  jq -c '.restoredAt=(now-691200|todate)' "$h/status/back.json" > "$h/status/expired.json"
  jq -c '.id="cleared" | .name="Cleared" | .lanes[0] += {ended:true,proof:{stopped:true}}' "$h/projects/held.json" > "$h/projects/cleared.json"
  python3 -IB - "$h/projects" <<'PY'
import os, sys, time
for name in os.listdir(sys.argv[1]):
    at = time.time() - (2 if name in ("first.json", "second.json", "third.json") else 8) * 86400
    os.utime(os.path.join(sys.argv[1], name), (at, at))
PY
  jq -cn '{id:"prior",name:"Prior",projectKey:"shared",status:"shipped",reported:{status:"shipped"},
    reportedAt:(now-172800|todate),shippedAt:(now-172800|todate),liveLanes:1,
    lanes:[{id:"w",state:"working"},{id:"v",state:"working"},{id:"paused",state:"idle"},
           {id:"old",state:"approval",session:"old",prompt:"Continue?",activeAt:(now-259200)}]}' > "$h/projects/prior.json"
  echo '{}' > "$h/status/prior.json"
  echo '{"id":"fresh","name":"Fresh","projectKey":"shared","liveLanes":1,"lanes":[{"id":"z","state":"working"}]}' > "$h/projects/fresh.json"
  jq -cn '{sessionId:"fresh",name:"Fresh",startedAt:(now-3600)}' > "$OSRC_CLAUDE_SESSIONS_DIR/fresh.json"
  _osrc_hub_export_run > "$TMP/cards"
  failed=0
  check() {
    if "$@"; then echo "PASS: $label"; else echo "FAIL: $label"; failed=1; fi
  }
  has_card() { jq -e ".projects | any(.[]; $1)" "$TMP/cards" >/dev/null; }
  label="an old board keeps a hidden approval" check has_card '.id=="held" and .life=="closed" and .counts.decide==1 and .jobsWaiting[0].ask=="owner"'
  label="a recent restore survives export" check has_card '.id=="back" and .status=="building"'
  label="an expired restore and a cleared prompt both age out" check jq -e 'all(.projects[]; .id!="expired" and .id!="cleared")' "$TMP/cards"
  label="the original board keeps both workers" check has_card '.id=="prior" and .sessionsNow==2 and .counts.working==2 and .status=="building" and .liveLanes==1'
  label="new work leaves an older board approval settled" check has_card '.id=="prior" and .counts.decide==0 and .jobsWaiting[0].ask=="lead"'
  label="the new card gets only its own worker" check has_card '.id=="fresh" and .sessionsNow==1 and .counts.working==1'
  label="a claimed lane belongs to its owner" check has_card '.id=="first" and (.history.items|map(.title)|sort)==["free","taken"]'
  label="only unclaimed lanes can join by repository" check has_card '.id=="second" and (.history.items|map(.title))==["free"]'
  label="one liveness check per retained session" check test "$(grep -c '^first$' "$TMP/checked")" -eq 1
  label="ledger read once for ownership and once for its own update" check test "$(grep -c '/first.lanes$' "$TMP/reads")" -eq 2
  exit "$failed"
)

python3 -IB - "$S/lib" "$TMP/export" <<'PY'
import io
import json
import os
from pathlib import Path
import sys
from types import SimpleNamespace

sys.path.insert(0, sys.argv[1])
from hub_facts import facts, plan, sentence
from hub_server import Hub, make_handler

p = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))["projects"][0]
def view(source, now=7249):
    return facts({"projects": [source]}, now)["projects"][0]

assert not view(p)["etaPast"]
assert not view(dict(p, eta="after review"), 86449)["etaPast"]
assert view(dict(p, eta="after review"), 86450)["etaPast"]
assert len(sentence("word " * 99)) <= 160
assert plan(dict(used=90, cap=80))["usable"] == 0
assert plan(dict(used=20, window="x5h", cap="weekly<=80; 5h<=90", windows={"xwk":{"used":65}}))["usable"] == 15
assert "usable" not in plan(dict(cap="weekly<=80", used=None))
print("PASS: estimate boundaries and usable plan windows")

marked = dict(p, shippedBy="user", shippedAt=80)
assert not view(marked)["alerts"] and view(marked)["counts"]["stuck"] == 4
assert "reopened" not in view(marked)
named = view(dict(jobsWaiting=[dict(id="20261227-201840-6a02595f0236", short="cx edit 6a02595f0236", attention="failed"),
    dict(id="x", short="To opus56 orch", attention="stalled"), dict(id="y", short="To opus56", attention="failed")]))["jobsWaiting"]
assert [r["short"] for r in named] == ["Edit run from 27 Dec, 20:18", "Coordination", "Unnamed task"], named
late = view(dict(alerts=[dict(kind="stalled", lane="w", since=30)], jobsWaiting=[dict(id="w", attention="stalled", activeAt=90)]))
assert late["jobsWaiting"][0]["since"] == 30, "a heartbeat after the stop must not move the stop time"
assert "reopened" not in view(dict(marked, jobsWaiting=[dict(attention="limit", activeAt=81)]))
assert view(dict(marked, liveLanes=1))["active"]
assert view(dict(marked, orchestrators=[dict(state="working")]))["reopened"]
assert view(dict(marked, decisions=[dict(id="Q", q="Send?", askedAt=81)]))["reopened"]
assert view(dict(marked, shippedBy="session", jobsWaiting=[dict(attention="limit", activeAt=81)]))["reopened"]
other = dict(project="Sample", state="working")
one = facts(dict(projects=[marked], also=[other]), 99)
assert one["also"][0]["projectId"] == "p" and one["projects"][0]["counts"]["working"] == 1
assert "projectId" not in facts(dict(projects=[p, dict(p, id="b")], also=[other]), 99)["also"][0]
assert "projectId" not in other and p["alerts"]
gone = dict(p, orchestrators=[{"id": "p", "state": "gone", "lastAt": 99}])
later = facts(dict(projects=[gone], also=[other]), 99 + 2 * 86400)
assert later["projects"][0]["life"] == "closed" and later["projects"][0]["counts"]["decide"] == 1, "a prompt nobody answered went away"
later = facts(dict(projects=[dict(gone, lanes=[], jobsWaiting=[])], also=[other]), 99 + 2 * 86400)
assert later["projects"][0]["life"] == "left" and not later["projects"][0]["active"] and "projectId" not in later["also"][0]
held = lambda at: view(dict(marked, decisions=[], jobsWaiting=[dict(id="h", attention="approval", ask="owner", activeAt=at)]))
assert [(held(at)["counts"]["decide"], held(at)["jobsWaiting"][0]["ask"]) for at in (79, 81)] == [(0, "lead"), (1, "owner")]
print("PASS: ship time, owner override, unique matches and unchanged source snapshot")

home = Path(os.environ["OSRC_HOME"])
hub = Hub(str(home), "unused", "unused", "fixture")
question = dict(id="D1", q="Publish?", status="wait", revision="one")
path = home / "hub/decisions/p.json"
path.write_text(json.dumps([question]), encoding="utf-8")
snapshot = dict(projects=[dict(p, decisions=[question])])
hub._projects_snapshot = lambda: (snapshot, "")
assert hub.projects_payload()[0]["projects"][0]["counts"]["decide"] == 2
body = dict(id="p--D1", question="Publish?", revision="one", choice="Wait")
saved, err = hub.write_answer(body)
assert not err, err
assert json.loads((home / "hub/answers/p--D1.json").read_text(encoding="utf-8")) == saved
shown = hub.projects_payload()[0]["projects"][0]
assert shown["counts"]["decide"] == 1
assert shown["decisions"][0]["answeredAt"] == saved["at"]
old = dict(question, status="done")
snapshot["projects"][0]["decisions"] = [old, dict(old,id="D2"),dict(old,id="D3",q="Different?")]
closed = hub.projects_payload()[0]["projects"][0]["decisions"]
assert len(closed) == 2 and closed[0]["answer"] == "Wait" and closed[1]["closedBy"] == "session"
assert hub.view(dict(projects=[dict(p, decisions=[dict(old,revision="two")])]))["projects"][0]["decisions"][0]["closedBy"] == "session"
code, result = hub.write_status("p", {"status":"shipped"})
assert code == 200 and not result["project"]["alerts"] and "reopened" not in result["project"]
assert hub.projects_payload()[0]["projects"][0]["counts"]["stuck"] == 4
assert hub.write_status("p", {"status":"restore"})[0] == 200
assert hub.projects_payload()[0]["projects"][0]["alerts"]
now = int(__import__("time").time())
aged = dict(id="aged", name="Aged", status="shipped", shippedAt=now - 2 * 86400, decisions=[], lanes=[],
            orchestrators=[dict(id="aged", state="gone", lastAt=now - 8 * 86400)])
hub._projects_snapshot = lambda: (dict(projects=[aged]), "")
code, result = hub.write_status("aged", {"status": "restore"})
assert code == 200 and result["project"]["status"] == "building", result
assert hub.projects_payload()[0]["projects"], "a card moved back stays on the page"
hub.view = lambda data, real=hub.view, calls=[]: calls.append(1) or (real(data) if len(calls) == 1 else dict(projects=[]))
assert hub.write_status("aged", {"status": "restore"}) [0] == 200, "a saved click is never reported as failed"
del hub.view
hub._projects_snapshot = lambda: (snapshot, "")
print("PASS: save, reload, deduplicate, reject stale replies, mark done and undo")

twice = dict(p, members=["p", "s"], orchestrators=[
    dict(id="p", state="idle", lastAt=now), dict(id="s", state="idle", lastAt=now, saidAt=now - 7200)],
    decisions=[dict(id="A", q="Pick a color?", owner="p", askedAt="1970-01-02T00:00:00Z"),
               dict(id="B", q="Pick a color?", owner="s", askedAt="1970-01-03T00:00:00Z")])
for rows in (twice["decisions"], twice["decisions"][::-1]):
    seen = hub.view(dict(projects=[dict(twice, decisions=rows)]))["projects"][0]
    assert [(d["id"], d.get("ask")) for d in seen["decisions"]] == [("A", "owner")], seen["decisions"]
print("PASS: a copy its session let go never hides the one still waiting")

path.write_text("[]", encoding="utf-8")
handler = make_handler(hub)
req = object.__new__(handler)
req.command, req.path = "POST", "/api/answers"
req.server = SimpleNamespace(server_address=("127.0.0.1", 12345))
raw = json.dumps(body).encode()
req.headers = {"Host":"127.0.0.1:12345", "Content-Length":str(len(raw)), "X-Hub-Token":"fixture"}
req.rfile = io.BytesIO(raw)
sent = []
req._send = lambda data, mime, code: sent.append((json.loads(data), mime, code))
req.do_POST()
payload, mime, code = sent[0]
assert code == 400 and mime == "application/json" and payload["error"]
assert payload["reason"] == "This question was withdrawn. Nothing was sent."
print("PASS: a refused POST carries a plain reason")
PY
