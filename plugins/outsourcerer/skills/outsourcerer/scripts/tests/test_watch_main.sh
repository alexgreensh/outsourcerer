#!/usr/bin/env bash
# Offline: feed the installed hook commands, then read the real local hub records.
set -eu
. "$(dirname "$0")/lib_scratch.sh"
here="$(cd "$(dirname "$0")" && pwd)"
export HOME="$(mktemp -d)"; trap 'rm -rf "$HOME"' EXIT
# Every lib/*.sh is loaded at startup. One that exits ends every command in silence.
load_log="$(mktemp)"
( set +eu; HOME="$load_log.none"; OSRC_HOME="$HOME/o"
  for _load_lib in "$here"/../lib/*.sh; do echo "$_load_lib" > "$load_log"; . "$_load_lib"; done
  echo loaded > "$load_log" ) >/dev/null 2>&1 </dev/null || true
last="$(cat "$load_log")"; rm -f "$load_log"
[ "$last" = loaded ] || { echo "FAIL: loading $last ends the shell"; exit 1; }
python3 -I -B - "$here/../lib" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

lib = Path(sys.argv.pop()).resolve()
sys.path.insert(0, str(lib))
from hub_cards import ANSWER_ID, Cards
from hub_answers import waiting

plugin = lib.parents[3]
hooks = json.loads((plugin / "hooks/hooks.json").read_text())["hooks"]


class MainWait(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=Path.cwd(), prefix=".watch-main-")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.cards = Cards(self.home)
        self.root = self.home / "watchsvc"
        self.root.mkdir()
        self.flag = self.root / "installed"
        self.flag.write_text("fallback\n")
        self.registry = self.home / "cc"
        self.registry.mkdir()
        self.env = dict(HOME=tmp.name, OSRC_HOME=tmp.name, OSRC_CLAUDE_SESSIONS_DIR=str(self.registry),
                        PATH=os.environ["PATH"], CLAUDE_PLUGIN_ROOT=str(plugin), OSRC_NOW="1000")
        self.session()

    def session(self, status="waiting", **data):
        (self.registry / "one.json").write_text(json.dumps(
            dict(sessionId="lead", status=status, pid=os.getpid(), **data)))

    def hook(self, name, **event):
        cmd = hooks[name][0]["hooks"][-1]["command"]
        data = dict(session_id="lead", hook_event_name=name)
        data.update(event)
        out = subprocess.run(["bash", "-c", cmd], env=self.env, input=json.dumps(data),
                             capture_output=True, text=True, check=True, timeout=60)
        self.assertEqual((out.stdout, out.stderr), ("", ""))

    def tick(self, now=1300, action="tick", rc=0):
        p = subprocess.run(["python3", "-I", "-B", str(lib / "watch_main.py"), action, self.home],
                           env=dict(self.env, OSRC_NOW=str(now)), timeout=60)
        self.assertEqual(p.returncode, rc)
        return waiting(self.cards)

    def test_permission_once_private_and_read_only(self):
        secret = "sk-" + "x" * 24
        self.hook("PermissionRequest", tool_name="Bash", tool_use_id="one",
                  tool_input={"command": "do-private-work " + secret})
        self.assertEqual(self.tick(1299), [])
        self.env["OSRC_NOW"] = "1299"
        self.hook("Notification", notification_type="permission_prompt", message=secret)
        row, = self.tick()
        self.assertEqual(row["mainWait"], "permission")
        self.assertIn("lead", row["question"])
        self.assertEqual(self.tick(9000), [row])
        for path in self.home.rglob("*"):
            if path.is_file():
                self.assertNotIn(secret.encode(), path.read_bytes())
                self.assertNotIn(b"do-private-work", path.read_bytes())
        body = dict(id="lead--" + row["id"], revision=row["revision"], choice="Approve",
                    said="Approve", question=row["question"])
        for relay in (None, "door.desk"):
            rec, error = self.cards.write_answer(body, ANSWER_ID, self.fail, relay)
            self.assertIsNone(rec)
            self.assertIn("read-only", error)
        self.hook("PostToolUse", tool_use_id="other")
        self.assertEqual(waiting(self.cards), [row])
        cached = dict(projects=[dict(id="lead", decisions=list(self.cards.questions("lead").values()))])
        self.assertEqual(len(self.cards.deck(cached)["projects"][0]["decisions"]), 1)
        self.hook("PostToolUse", tool_use_id="one")
        self.assertEqual(waiting(self.cards), [])
        self.assertEqual(self.cards.deck(cached)["projects"][0]["decisions"], [])
        self.hook("PermissionRequest", tool_use_id="one")
        self.assertEqual(self.tick(9100), [])

    def test_question_clears_without_disturbing_neighbors(self):
        self.env["OSRC_WATCH_GRACE"] = "2"
        self.cards.path("decisions", "lead").parent.mkdir(parents=True, exist_ok=True)   # hub report makes it
        self.cards.report("lead", "", dict(q="Keep this card?", options=["Yes", "No"]))
        before = waiting(self.cards)
        self.hook("PreToolUse", tool_name="AskUserQuestion", tool_input={"questions": ["private"]})
        self.assertEqual(self.tick(1001), before)
        self.assertEqual([x.get("mainWait") for x in self.tick(1002) if "mainWait" in x], ["question"])
        command = '. "$1/card_fresh.sh"; . "$1/hub.sh"; _osrc_hub_decisions lead'
        result = subprocess.check_output(["bash", "-c", command, "fixture", lib], env=self.env)
        self.assertEqual(json.loads(result)[-1]["mainWait"], "question")
        self.hook("PostToolUseFailure")
        self.assertEqual(self.tick(), before)
        self.hook("PermissionRequest")
        self.assertEqual(len(self.tick()), 2)
        self.hook("UserPromptSubmit")
        self.assertEqual(waiting(self.cards), before)

    def test_idle_requires_explicit_wait_and_activity_clears(self):
        for status in ("idle", "busy", "working", "waiting"):
            self.session(status)
            self.hook("Notification", notification_type="idle_prompt")
            self.assertEqual(self.tick(), [])
        self.session(waitingFor="input")
        self.hook("Notification", notification_type="idle_prompt")
        self.assertEqual(self.tick()[0]["mainWait"], "idle")
        self.session("working", statusUpdatedAt=1200000)
        self.assertEqual(self.tick(), [])

    def test_status_clears_only_when_it_changed_after_the_prompt(self):
        for status in ("busy", "idle"):
            for stamp in ({}, dict(statusUpdatedAt=990000), dict(statusUpdatedAt=1001500)):
                self.session(status, **stamp)
                self.hook("PermissionRequest")
                self.assertEqual(len(self.tick()), 1, (status, stamp))
            self.session(status, statusUpdatedAt=1290000)
            self.assertEqual(self.tick(), [])

    def test_notice_names_the_session_but_never_a_secret(self):
        self.session(name="Garden\n plan")
        self.hook("PermissionRequest")
        self.assertIn('"Garden plan" (lead)', self.tick()[0]["question"])
        self.hook("Stop")
        self.session(name="sk-" + "x" * 24)
        self.hook("PermissionRequest")
        self.assertEqual(self.tick()[0]["question"], "Permission needed. Open Claude session lead.")

    def test_jobs_subagents_and_uninstalled_sessions_are_silent(self):
        self.hook("PermissionRequest", agent_id="child")
        self.hook("PermissionRequest", session_id="sk-" + "x" * 24)
        self.env["OUTSOURCERER_DEPTH"] = "1"
        self.hook("PermissionRequest")
        del self.env["OUTSOURCERER_DEPTH"]
        self.session(jobId="job")
        self.hook("PermissionRequest")
        (self.home / "sessions").mkdir()
        (self.home / "sessions/registry.jsonl").write_text('{"event":"start","cc_session_id":"lane"}\n')
        self.hook("PermissionRequest", session_id="lane")
        self.session()
        self.flag.unlink()
        self.hook("PermissionRequest")
        self.assertEqual(self.tick(), [])
        self.assertFalse(list((self.root / ".main").glob("*.json")))

    def test_end_stop_disappearance_and_uninstall(self):
        for action in ("Stop", "SessionEnd", "lost", "uninstall"):
            self.session()
            self.hook("PermissionRequest")
            self.assertEqual(len(self.tick()), 1)
            if action == "lost":
                (self.registry / "one.json").unlink()
                self.tick()
            elif action == "uninstall":
                self.tick(action=action)
            else:
                self.hook(action)
            self.assertEqual(waiting(self.cards), [])

    def test_clock_correction_and_retry(self):
        self.hook("PermissionRequest")
        self.assertEqual(self.tick(600), [])
        self.assertEqual(self.tick(899), [])
        path = self.cards.path("decisions", "lead")
        path.parent.mkdir()
        path.write_text("damaged")
        self.tick(900, rc=1)
        self.assertEqual(path.read_text(), "damaged")
        path.write_text("[]")
        self.assertEqual(len(self.tick(901)), 1)
        self.assertEqual(len(self.tick(9800)), 1)


unittest.main()
PY
