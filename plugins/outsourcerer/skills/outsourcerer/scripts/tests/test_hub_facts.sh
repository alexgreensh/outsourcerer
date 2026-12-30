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
