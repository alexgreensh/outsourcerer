"""Exercise the real routing and guards with a fixture engine, without a listener."""
import io
import json
import os
from pathlib import Path
import sys
from types import SimpleNamespace
from unittest.mock import patch

lib = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(lib))
import hub_server
import hub_answers

home = Path(os.environ["OSRC_HOME"])
engine = home / "fixture"
fixture = Path("hub_choices.json").read_text(encoding="utf-8")
(home / "list").write_text(fixture, encoding="utf-8")
engine.write_text("""#!/bin/bash
cd "$OSRC_HOME" || exit 2
if [ "$*" = 'choice list --json --since-review' ]; then cat list; exit; fi
echo ok >sent
exit 1
""", encoding="utf-8")
engine.chmod(0o700)
hub = hub_server.Hub(str(home), str(engine), str(lib / "hub.html"), "key")
Handler = hub_server.make_handler(hub)


def call(status, body=None, key="key", origin="http://localhost:1234"):
    h = object.__new__(Handler)
    h.path = "/api/choices"
    h.server = SimpleNamespace(server_address=("localhost", 1234))
    data = json.dumps(body).encode()
    h.headers = {"Host": "localhost:1234", "Origin": origin, "X-Hub-Token": key,
                 "Content-Length": str(len(data))}
    h.rfile = io.BytesIO(data)
    h.command = "GET" if body is None else "POST"
    result = []
    h._send_json = lambda value, code=200: result.append((value, code))
    getattr(h, "do_" + h.command)()
    value, code = result[0]
    assert code == status, (code, value)
    return value


stamp = home / "delivered.json"
item = ({"id":"q", "q":"When?"}, "answered", {"choice":"Now"}, stamp)
with patch.object(hub_answers, "items", return_value=[item]), \
        patch.object(hub_answers, "deliver_choices", side_effect=OSError("locked")):
    assert hub_answers.deliver(hub.cards, "captain", str(engine), "yes") == 0
assert json.loads(stamp.read_text(encoding="utf-8"))["deliveredAt"]

reply = {"seen": "snapshot-a", "answered": ["b"], "flags": [{"id": "b", "words": 'keep "this"'}]}
assert call(200) == json.loads(fixture)
broken = json.loads(fixture)
broken["blocking"].append(dict(broken["blocking"][0], id="error-" + "a"*32, job="broken"))
(home / "list").write_text(json.dumps(broken), encoding="utf-8")
view = call(200)
assert "broken" in view["importErrors"][0] and "choice-pending" in view["importErrors"][0]
assert view["blocking"] == json.loads(fixture)["blocking"]
assert hub.choice_views[view["token"]] == {"a", "b"}
assert "import" in str(call(400, dict(reply, answered=["b", "error-" + "a"*32]))).lower()
(home / "list").write_text(fixture, encoding="utf-8")
call(400, {"seen":"snapshot-a", "flags":[]})  # A cached old page cannot approve the entire list.
call(403, key="")
call(403, reply, key="")
call(403, reply, origin="https://elsewhere.invalid")
for invalid in ([], ["b", "b"], "b", [None], list("123456789")):
    call(400, dict(reply, answered=invalid))
call(400, dict(reply, answered=["a"]))
call(409, dict(reply, answered=["other"], flags=[]))
call(400, dict(reply, answered_by="person"))
call(400, dict(reply, seen=""))
call(400, dict(reply, flags=[{"id": "b", "words": " "}]))
call(400, dict(reply, flags=reply["flags"] * 2))
call(400, dict(reply, flags=[{"id": "b", "words": "x"*501}]))
assert not (home / "sent").exists()
call(400, dict(reply, flags=[{"id":"b", "words":"sk-" + "0"*20}]))
call(409, dict(reply, seen="unknown"))
call(400, dict(reply, flags=[dict(id="other", words="wait")]))
call(400, dict(reply, seen="x"*hub_server.CHOICES_MAX))
assert call(200, reply)["ok"] and call(200, reply)["ok"]
assert not (home / "sent").exists()
assert call(200)["reply"] == "waiting"
call(409, dict(reply, flags=[]))
path = home / "hub/answers/choices.json"
saved = json.loads(path.read_text(encoding="utf-8"))
assert saved["ids"] == ["b"]
call(409, dict(reply, answered=["a","b"]))
assert saved["said"] == 'keep "this"'
call(409, {"cancel":"old"})
# The relay must use the original view even when the caller has another home.
owned = dict(saved, owner="captain", deliveredAt="2027-01-01T00:00:00Z")
with patch.object(hub_answers, "saved_reply", return_value=owned), patch.object(hub_answers, "write"), \
        patch.dict(os.environ, OSRC_HOME=str(home / "other")), \
        patch.object(hub_answers.subprocess, "run", return_value=SimpleNamespace(returncode=0)) as command:
    assert hub_answers.relay_choices(hub.cards, "captain", str(engine), saved["id"]) == 0
    (args,), opts = command.call_args
    assert opts.get("env", {}).get("OSRC_HOME") == str(home), "relay used caller home"
    assert opts["env"]["OSRC_CHOICE_REPLY"] == saved["id"]
    assert args == [str(engine), "choice", "review", "--seen", saved["seen"],
                    "--answered", "b", "--flags-stdin", "--said", saved["said"]]
    assert json.loads(opts["input"]) == saved["notes"]
    assert owned["state"] == "recorded"
call(200, {"cancel":saved["id"]})
assert call(200)["reply"] == "cancelled"
assert call(200)["notes"] == {"b": 'keep "this"'}
assert call(200, dict(reply, flags=[]))["ok"]
assert json.loads(path.read_text(encoding="utf-8"))["said"] == "Send one reply"
call(200, {"cancel":call(200)["replyId"]})
large = json.loads(fixture)
large["token"] = "snapshot-b"
for count in (0, 1, 8, 9):
    ids = [str(i) for i in range(count)]
    batch = dict(large, token="page-" + str(count), blocking=[],
                 open=[dict(large["open"][0], scope="<img>", id=i) for i in ids])
    (home / "list").write_text(json.dumps(batch), encoding="utf-8")
    assert call(200)["open"] == batch["open"]
    body = dict(seen=batch["token"], answered=ids, flags=[])
    if count in (0, 9):
        call(400, body)
    if count:
        call(200, dict(body, answered=ids[:8]))
        assert call(200)["pendingIds"] == ids[:8]
        call(200, {"cancel":call(200)["replyId"]})
from hub_choices import _snapshot
flagged = dict(large["blocking"][0], state="flagged", flag="wait")
only = dict(large, blocking=[], open=[], flagged=[flagged], token=None)
assert _snapshot(json.dumps(only)) == only
for broken in [dict(only, blocking=[flagged], flagged=[]), dict(only, flagged=large["open"])]:
    try:
        _snapshot(json.dumps(broken))
    except ValueError:
        continue
    raise AssertionError("accepted a state in the wrong bucket")
(home / "list").write_text("{}", encoding="utf-8")
call(503)
print("PASS choices routing, proof boundaries, command arguments, stale reply and damaged list")
