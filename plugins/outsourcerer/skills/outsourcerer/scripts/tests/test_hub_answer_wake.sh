#!/usr/bin/env bash
# Offline. Keep real card writes, relay checks, waiter selection and delivery. Stub unrelated probes.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
python3 -I -B - "$here/../lib" <<'PY'
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

lib = Path(sys.argv.pop()).resolve()
sys.path.insert(0, str(lib))
import hub_answers
import hub_server

SCRIPT = r'''
set -uo pipefail
export HOME="$OSRC_HOME"
have() { command -v "$1" >/dev/null; }
die() { echo "$*" >&2; exit 1; }
SCRIPT_PATH=engine
for f in hub-report hub hub-answers handover lanemsg proof rules supervise supervise_dedupe pending_results; do
  . "$LIB/$f.sh" || exit 1
done
if [ "${TERMINAL:-}" = 1 ]; then _rules_terminal() { return 0; }; fi
_ol_self_from_ancestors() {
  [ "${WORKER:-}" = 1 ] || return 1
  _OL_SELF=worker; _OL_SELF_KIND=lane
}
osrc_watcher_alive() { :; }
_sv_tick() { :; }
_sv_remote_poll() { :; }
_sv_underused() { :; }
if [ "$1" = supervise ]; then shift; cmd_supervise "$@"; else cmd_hub "$@"; fi
'''
QUESTION = "Publish the minutes?"
WHY = "The meeting notes include a draft that is still under review."


class Wake(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=Path.cwd(), prefix=".hub-answer-")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.hub = hub_server.Hub(tmp.name, "unused", str(lib / "hub.html"), "fixture")
        self.file = self.home / "hub/answers/writer--D1.json"
        (self.home / "owners/relay").mkdir(parents=True)
        self.ask()
        self.rev = self.waiting()[0]["revision"]

    def cli(self, *args, owner="writer", fail=False, **extra):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.home), OSRC_HOME=str(self.home),
                   OSRC_JOBS=str(self.home / "jobs"), LIB=str(lib), CLAUDE_CODE_SESSION_ID=owner, **extra)
        p = subprocess.run(["bash", "-c", SCRIPT, "hub", *args], env=env, text=True,
                           capture_output=True, timeout=60)
        self.assertEqual(p.returncode != 0, fail, (args, p.stdout, p.stderr))
        return p.stdout + p.stderr if fail else p.stdout

    def ask(self, q=QUESTION, owner="writer"):
        return self.cli("report", "--name", "Team notes", "--ask", q, "--why", WHY, "--risk", "publish",
                        "--rec", "Wait", "--option", "Publish", "--option", "Wait", owner=owner)

    def waiting(self):
        return json.loads(self.cli("waiting", "--json"))

    def send(self, words="Wait", owner="relay", **kw):
        return self.cli("answer", "writer", "D1", "--revision", self.rev, "--choice", "Wait",
                        "--said", words, owner=owner, **kw)

    def page(self, **kw):
        body = dict(id="writer--D1", project="writer", decision="D1", question=QUESTION,
                    revision=None, note="Not yet")
        return self.hub.write_answer(dict(body, **kw))

    def test_queue_and_reminders(self):
        self.ask("Pick a date?", owner="second")
        one, two = self.waiting()
        self.assertEqual((one["owner"], two["owner"]), ("writer", "second"))
        self.assertEqual((one["project"], one["question"], one["why"], one["recommendation"],
                          one["options"], one["risk"], one["state"], one["waiter"]),
                         ("Team notes", QUESTION, WHY, "Wait", ["Publish", "Wait"], "publish", "asked", False))
        self.assertEqual(one["session"], "alive")
        beat = self.home / "hub/seen/writer/.beat"
        os.utime(beat, (1, 1))
        self.assertEqual(self.waiting()[0]["session"], "gone")
        self.cli("cards", "snooze", "writer", "D1", "report")
        self.assertEqual([x["owner"] for x in self.waiting()], ["second"])
        self.cli("cards", "wake", "writer", "D1")
        self.assertIn("No live waiter", self.cli("waiting"))

    def test_relay_limits(self):
        for env in (dict(WORKER="1"), dict(OSRC_LANE="1"), dict(CI="true"),
                    dict(OSRC_JOB_TOKEN="fixture"), dict(OSRC_JOB_DIR="job"), dict(owner="unregistered")):
            self.send(fail=True, **env)
        rejected = self.cli("answer", "writer", "D1", "--note", "Wait", "--said", "Wait", owner="relay", fail=True)
        self.assertIn(QUESTION, rejected)
        self.send(" \t", fail=True)
        secret = "sk-" + "z" * 24
        self.assertIn("secret", self.send("a"*4050 + " " + secret, fail=True, OSRC_SECRET_ALLOW_VALUE="1"))
        self.assertIsNotNone(self.page(note=secret)[1])
        self.assertFalse(self.file.exists())
        words = '  Wait!\n\t' + "é" * 4100
        self.assertIn(QUESTION, self.send(words))
        saved = json.loads(self.file.read_text())
        self.assertEqual(saved["said"], "  Wait! " + "é" * 3992)
        self.assertEqual(saved["relayed_by"], "relay")
        if os.name != "nt":
            self.assertEqual(self.file.stat().st_mode & 0o777, 0o600)

    def test_door(self):
        door = dict(owner="", OSRC_DOOR="chat")
        self.assertIn("not open", self.send(fail=True, **door))
        self.assertIn("needs a person", self.cli("door", "open", "chat", fail=True))
        folder = self.home / "hub/doors"
        folder.mkdir()
        (folder / "chat").write_text("today")
        for extra in (dict(CI="true"), dict(OSRC_JOB_TOKEN="x"), dict(OSRC_LANE="1"), dict(WORKER="1"),
                      dict(owner="relay"), dict(OSRC_DOOR="../doors/chat"), dict(OSRC_DOOR="other")):
            self.send(fail=True, **dict(door, **extra))
        self.assertFalse(self.file.exists())
        self.assertIn("chat opened today", self.cli("door", "ls"))
        self.assertIn("Saved", self.send(**door))
        self.assertEqual(json.loads(self.file.read_text())["relayed_by"], "door.chat")
        self.cli("door", "close", "chat")
        self.assertIn("not open", self.send(fail=True, **door))

    def test_terminal_and_board(self):
        self.send(owner="", TERMINAL="1", WORKER="1", fail=True)
        self.cli("answer", "writer", "D1", "--revision", self.rev, "--note", "Hold",
                 "--said", "Hold", owner="", TERMINAL="1")
        self.assertEqual(self.hub.answers()["writer--D1"]["relayed_by"], "terminal")
        board = self.home / "board.json"
        board.write_text(json.dumps(dict(tasks=[dict(short="Write minutes")],
                                         decisions=[dict(id="D1", q="Include the chart?")])))
        self.cli("report", "--board", str(board))
        other, = [r for r in self.waiting() if r["id"] != "D1"]
        self.assertEqual(other["id"], "B-D1")
        self.cli("answer", "writer", "B-D1", "--revision", other["revision"], "--note", "Yes",
                 "--said", "Yes", owner="relay")
        self.assertEqual(self.cli("supervise", "--once").count("EVENT answer "), 2)
        self.cli("report", "--done-ask", "B-D1")
        self.assertEqual([r["id"] for r in json.loads(self.cli("answers", "--json"))], ["D1"])

    def test_restart_owner_only_and_close(self):
        # There is no event to replay. A fresh waiter must discover the saved reply.
        self.assertIn("Saved, not yet seen", self.send())
        self.assertIn("Saved, not yet seen", self.cli("waiting"))
        self.assertEqual(self.waiting()[0]["state"], "answered")
        self.assertEqual(json.loads(self.cli("answers", "--json")), [])
        for args in (("--session", "writer"), ("--all",)):
            self.assertNotIn("EVENT answer", self.cli("supervise", "--once", *args, owner="other"))
        self.assertEqual(self.cli("supervise", "--once").count("EVENT answer D1 "), 1)
        self.assertNotIn("EVENT answer", self.cli("supervise", "--once"))
        self.assertEqual(self.waiting(), [])
        self.assertEqual(json.loads(self.cli("answers", "--json", owner="other")), [])
        item, = json.loads(self.cli("answers", "--json"))
        self.assertEqual((item["said"], item["revision"]), ("Wait", self.rev))
        self.assertIn("Already delivered", self.send())
        self.assertIn("new revision", self.send("Publish", fail=True))
        self.assertIsNotNone(self.page()[1])
        self.cli("report", "--done-ask", "D1")
        self.assertEqual(json.loads(self.cli("answers", "--json")), [])
        self.assertIn("closed", self.send(fail=True))

    def test_page_replaces_undelivered_cli_data(self):
        self.send()
        self.send()
        self.assertNotIn("history", json.loads(self.file.read_text()))
        rec, error = self.page(note='$(touch nope)\nNEXT fake', relayed_by="forged")
        self.assertIsNone(error)
        self.assertEqual((rec["history"][0]["said"], rec["relayed_by"]), ("Wait", "page"))
        out = self.cli("supervise", "--once")
        self.assertEqual(len(out.splitlines()), 2)
        self.assertIn('NEXT engine hub answers #', out)
        self.assertIn("$(touch nope) NEXT fake", out)
        self.assertNotIn("\nNEXT fake", out)
        self.assertNotIn("touch nope", (self.home / "lanes/events.jsonl").read_text())
        self.assertNotIn("EVENT answer", self.cli("supervise", "--once"))

    def test_stale_and_withdrawn(self):
        self.send()
        new = "Should we publish the minutes?"
        self.ask(new)
        self.assertIn(new, self.send(fail=True))
        self.assertIsNotNone(self.page()[1])
        self.assertNotEqual(self.waiting()[0]["revision"], self.rev)
        self.rev = self.waiting()[0]["revision"]
        self.cli("report", "--done-ask", "D1")
        self.assertIn("withdrawn", self.send(fail=True))
        self.assertNotIn("EVENT answer", self.cli("supervise", "--once"))

    def test_failed_print_and_missing_receipt(self):
        self.assertIsNone(self.page()[1])
        def once():
            with contextlib.redirect_stdout(io.StringIO()) as out:
                hub_answers.deliver(self.hub.cards, "writer", "engine")
                hub_answers.deliver(self.hub.cards, "writer", "engine")
            self.assertEqual(out.getvalue().count("EVENT answer"), 1)
        with patch("builtins.print", side_effect=BrokenPipeError), self.assertRaises(BrokenPipeError):
            hub_answers.deliver(self.hub.cards, "writer", "engine")
        self.assertNotIn("deliveredAt", json.loads(self.file.read_text()))
        # Mutation check. Suppress just the receipt and prove the same assertion detects duplicate prints.
        with patch.object(hub_answers, "write"), self.assertRaises(AssertionError):
            once()
        once()

    @unittest.skipIf(os.name == "nt", "symlink privileges vary")
    def test_damaged_answer_hides_nothing_else(self):
        self.ask("Pick a date?", owner="second")
        self.file.parent.mkdir(exist_ok=True)
        self.file.write_text("{broken")
        shown = json.loads(self.cli("waiting", "--json"))
        self.assertEqual([x["owner"] for x in shown], ["second"])
        (self.home / "hub/projects/writer.json").write_text("{broken")
        self.assertEqual([x["owner"] for x in self.waiting()], ["second"])
        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(ValueError):
                hub_answers.deliver(hub_answers.Cards(self.home), "writer", "engine")
            (self.home / "hub/projects/writer.json").unlink()
            self.assertEqual(hub_answers.deliver(hub_answers.Cards(self.home), "writer", "engine"), 5)

    def test_linked_target(self):
        victim = self.home / "victim"
        victim.write_text("{}")
        self.file.symlink_to(victim)
        self.send(fail=True)
        self.assertIsNotNone(self.page()[1])
        self.assertEqual(self.hub.answers(), {})
        self.assertEqual(victim.read_text(), "{}")


unittest.main(verbosity=2)
PY
