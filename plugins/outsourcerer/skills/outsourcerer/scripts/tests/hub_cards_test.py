"""Check the same question records through the report, CLI and page paths."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(LIB))
import hub_cards as cards
import hub_server as server

ASK = "Should we move the weekly meeting to Friday?"
REPEAT = "Move the weekly meeting to Friday instead?"
NOW = 1800000000


class Questions(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(dir=Path.cwd(), prefix=".hub-cards-")
        self.addCleanup(work.cleanup)
        self.home = Path(work.name)
        self.cards = cards.Cards(self.home)
        (self.home / "hub/decisions").mkdir(parents=True)
        self.hub = server.Hub(str(self.home), "unused", str(LIB / "hub.html"), "fixture")

    def run_cli(self, *args, owner="writer"):
        # The only stand-in is the unrelated lane and limits export.
        script = r"""
set -eo pipefail
have() { command -v "$1" >/dev/null; }
die() { echo "$*" >&2; exit 1; }
. "$LIB/hub-report.sh"
. "$LIB/hub.sh"
cmd_hub_export() { jq '{projects:[{id:"writer",decisions:.}]}' "$OSRC_HOME/hub/decisions/writer.json"; }
cmd_hub "$@"
"""
        env = dict(HOME=str(self.home), PATH=os.environ["PATH"], OSRC_HOME=str(self.home),
                   LIB=str(LIB), CLAUDE_CODE_SESSION_ID=owner)
        return subprocess.check_output(["bash", "-c", script, "hub", *args], env=env, text=True)

    def ask(self, q=ASK):
        return self.run_cli("report", "--ask", q, "--why", "Several people have a conflict on the usual meeting day.",
                            "--rec", "Move it to Friday.", "--option", "Move it", "--option", "Keep it")

    def current(self):
        return json.loads(self.run_cli("cards", "list"))

    def post(self, **extra):
        handler = object.__new__(server.make_handler(self.hub))
        handler.path = "/api/cards"
        payload = json.dumps(dict(owner="writer", id="D1", q=ASK, revision=None, **extra)).encode()
        handler.headers = {"Content-Length": str(len(payload)), "Host": "localhost:8788", "X-Hub-Token": "fixture"}
        handler.server = unittest.mock.Mock(server_address=("localhost", 8788))
        handler.rfile = io.BytesIO(payload)
        handler._send_json = lambda body, code=200: code
        return handler.do_POST()

    def test_open_recent_and_older(self):
        self.ask()
        self.ask(REPEAT)
        row, = self.current()
        self.assertEqual((row["id"], row["q"], row["history"][0]["q"]), ("D1", REPEAT, ASK))
        self.run_cli("report", "--done-ask", "D1")
        self.ask()
        row, = self.current()
        self.assertEqual((row["status"], row["history"][-1]["status"]), ("wait", "done"))
        self.assertTrue(row["history"][-1]["doneAt"])
        with patch("hub_cards.time.time", return_value=NOW):
            self.cards.report("writer", "D1", None)
        with patch("hub_cards.time.time", return_value=NOW + 301):
            self.assertEqual(self.cards.report("writer", "", {"q": ASK}), "D2")
        self.assertEqual(len(self.current()), 2)

    def test_closed_answer_is_history_never_permission(self):
        self.ask()
        request = dict(id="writer--D1", project="writer", decision="D1", question=ASK,
                       revision=None, choice="Move it", note="Only this week")
        self.assertIsNone(self.hub.write_answer(request)[1])
        self.ask()
        row, = self.current()
        self.assertEqual((row["status"], row["history"][0]["note"]), ("wait", "Only this week"))
        self.assertIsNotNone(self.hub.write_answer(request)[1])
        request.update(revision=row["revision"], choice="Keep it")
        self.assertIsNone(self.hub.write_answer(request)[1])
        self.assertEqual(self.current()[0]["answer"], "Keep it")

    def test_project_scope_and_ownership(self):
        older = dict(id="D1", owner="writer", q=ASK, askedAt=cards.stamp(NOW))
        newer = dict(older, owner="other", q=REPEAT, askedAt=cards.stamp(NOW + 1))
        doc = {"projects": [dict(id="one", members=["writer", "other"], decisions=[older, newer]),
                            dict(id="two", members=["writer", "third"], decisions=[older])]}
        one, two = self.cards.deck(doc)["projects"]
        row, = one["decisions"]
        self.assertEqual((row["owner"], row["history"][0]["owner"]), ("other", "writer"))
        self.assertEqual(two["decisions"], [older])
        self.assertNotIn("history", newer)
        self.assertFalse(cards.similarity("Approve change 11?", "Approve change 12?"))
        self.assertFalse(cards.similarity("Move the meeting?", "Do not move the meeting?"))
        self.assertFalse(cards.similarity(ASK, "Which chart shows sales?"))
        for a, b in (("Deploy to staging?", "Deploy to production?"),
                     ("Should I send the draft to Dana?", "Should I send the draft to Noy?"),
                     ("Merge the wait build?", "Merge the proof build?"), ("Can I do it?", "Should we do this?")):
            self.assertFalse(cards.similarity(a, b), (a, b))
        self.assertTrue(cards.similarity("Can I merge this now?", "Can I merge this?"))

    def test_reassigned_session_keeps_project_questions_separate(self):
        self.run_cli("report", "--project", "one")
        self.ask()
        self.run_cli("report", "--project", "two")
        self.ask()
        self.assertEqual([r["id"] for r in self.current()], ["D1", "D2"])

    def test_another_writer_cannot_bypass_a_snooze(self):
        self.ask()
        self.run_cli("cards", "snooze", "writer", "D1", "report")
        original = dict(self.cards.lookup("writer", "D1"), owner="writer")
        newer = dict(id="D1", owner="second", q=REPEAT, askedAt=cards.stamp(cards.epoch(original["askedAt"]) + 1))
        doc = dict(projects=[dict(id="project", members=["writer", "second"], decisions=[original, newer])])
        asleep, = self.cards.deck(doc)["projects"][0]["decisions"]
        self.assertEqual(asleep["owner"], "writer")
        self.assertIn("snooze", asleep)
        self.run_cli("cards", "wake", asleep["owner"], asleep["id"])
        awake, = self.cards.deck(doc)["projects"][0]["decisions"]
        self.assertNotIn("snooze", awake)
        self.assertEqual(awake["owner"], "second")

    def test_feedback_delivery_and_event(self):
        self.ask()
        self.assertEqual(self.post(action="snooze", value="report"), 200)
        self.assertTrue(self.current()[0]["snooze"]["event"])
        self.run_cli("cards", "feedback", "writer", "D1", "shorter")
        self.assertEqual(self.post(action="feedback", value="explain"), 200)
        self.assertEqual(self.post(action="feedback", value="less often"), 200)
        self.assertEqual(self.hub.answers(), {})
        self.assertNotIn("shorter", self.run_cli("report", "--pct", "25", owner="other"))
        self.assertIn("snooze", self.current()[0])
        for n in ("25", "26"):
            msg = self.run_cli("report", "--pct", n)
            for note in ("shorter", "explain", "less often"):
                self.assertIn(note, msg)
        self.assertNotIn("snooze", self.current()[0])
        self.assertEqual(len(json.loads(self.run_cli("cards", "preferences"))), 3)
        self.assertEqual(json.loads(self.run_cli("cards", "preferences", owner="other")), [])

    def test_restart_timeout_and_manual_wake(self):
        self.cards.report("writer", "", {"q": ASK})
        for value, wait in [(cards.stamp(NOW + 60), 60), ("report", 86400)]:
            with patch("hub_cards.time.time", return_value=NOW):
                self.assertEqual(self.post(action="snooze", value=value), 200)
            raw = dict(projects=[dict(id="writer", decisions=[self.cards.lookup("writer", "D1")])])
            self.hub._projects_snapshot = lambda: (raw, "")
            with patch("hub_cards.time.time", return_value=NOW + wait - 1):
                self.assertIn("snooze", self.hub.projects_payload()[0]["projects"][0]["decisions"][0])
            with patch("hub_cards.time.time", return_value=NOW + wait):
                self.assertNotIn("snooze", cards.Cards(self.home).deck(raw)["projects"][0]["decisions"][0])
        self.run_cli("cards", "snooze", "writer", "D1", "2099-01-01T00:00:00Z")
        self.ask(REPEAT)
        self.assertIn("snooze", self.current()[0])
        self.run_cli("cards", "wake", "writer", "D1")
        self.assertNotIn("snooze", self.current()[0])

    def test_supervisor_wakes_only_the_writer_once(self):
        self.ask()
        self.assertEqual(self.post(action="feedback", value="A private suggestion"), 200)
        script = r"""
set -e
. "$LIB/hub-report.sh"
. "$LIB/supervise.sh"
SCRIPT_PATH=engine
_sg_card_nag() { return 1; }
_sv_append() { printf '%s|%s|%s\n' "$6" "$4" "$3"; }
_sv_card_event other
_sv_card_event writer
_sv_card_event writer
"""
        msg = subprocess.check_output(["bash", "-c", script], text=True, env=dict(
            LIB=str(LIB), HOME=str(self.home), OSRC_HOME=str(self.home), PATH=os.environ["PATH"]))
        self.assertEqual(len(msg.splitlines()), 1)
        self.assertIn("writer|engine hub cards preferences|", msg)
        self.assertNotIn("private suggestion", msg)
        self.assertIn("A private suggestion", self.run_cli("cards", "preferences"))

    def test_invalid_or_stale_actions_do_not_hide_questions(self):
        self.ask()
        for value in ("bad", "2000-01-01T00:00:00Z", "never"):
            self.assertEqual(self.post(action="snooze", value=value), 400)
        self.assertEqual(self.post(action="feedback", value=" "), 400)
        self.assertEqual(self.post(action="feedback", value="a" * 501), 400)
        self.assertEqual(self.post(action="delete"), 400)
        self.ask(REPEAT)
        self.assertEqual(self.post(action="snooze", value="report"), 400)
        self.assertNotIn("snooze", self.current()[0])
        with self.assertRaises(ValueError):
            self.cards.change(dict(owner="../other", id="D1", action="wake"))

    def test_board_reused_id_and_file_safety(self):
        path = self.cards.path("projects", "writer")
        path.parent.mkdir()
        cards.write(path, dict(board=dict(decisions=[dict(q=ASK)])))
        self.assertEqual(self.post(action="snooze", value="report"), 200)
        new = dict(id="D1", q="Choose a chart?")
        cards.write(path, dict(board=dict(decisions=[new])))
        self.assertEqual(self.post(action="feedback", value="shorter"), 400)
        self.assertNotIn("snooze", self.cards.deck(dict(projects=[dict(id="writer", decisions=[new])]))["projects"][0]["decisions"][0])
        linked = self.cards.path("cards", "other")
        linked.symlink_to(path)
        with self.assertRaises(ValueError):
            self.cards.preferences("other")
        with patch("hub_cards.os.replace", side_effect=OSError("full")):
            with self.assertRaises(OSError):
                self.cards.change(dict(owner="writer", id="D1", action="feedback", value="shorter"))
        self.assertEqual(self.cards.preferences("writer"), [])

    def test_board_reposts_keep_history_and_unchanged_refreshes_do_not_reopen(self):
        path = self.home / "board.json"
        def publish(q):
            cards.write(path, dict(tasks=[dict(short="Plan meeting")], decisions=[dict(id="D1", q=q)]))
            self.run_cli("report", "--board", str(path))
            return self.cards.lookup("writer", "D1")
        publish(ASK)
        self.assertEqual(self.post(action="snooze", value="report"), 200)
        row = publish(REPEAT)
        self.assertEqual(row["history"][0]["q"], ASK)
        self.assertEqual(row["revision"], publish(REPEAT)["revision"])
        self.assertEqual(len(publish(REPEAT)["history"]), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
