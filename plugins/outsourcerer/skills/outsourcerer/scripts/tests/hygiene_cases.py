"""Deterministic interleavings at the writer boundary, with private stores."""
import contextlib
import io
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import proof_observe as proof
import rules


class Rules(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir=os.environ["HOME"])
        self.addCleanup(folder.cleanup)
        rules.HOME = Path(folder.name)
        self.db = rules.database()
        self.addCleanup(self.db.close)
        self.rid = rules.key("guard", "repo", "incident")
        with self.db:
            rules.save(self.db, dict(id=self.rid, kind="guard", scope="repo", text="incident",
                                     value="foo", source="one", finding="old", state="observe"))
        self.snapshot = rules.get(self.db, self.rid)

    def scan(self, hit=False):
        with self.db:
            rules.record_scan(self.db, [self.snapshot], {self.rid} if hit else set())

    def listing(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            rules.main("list")
        return output.getvalue()

    def retire(self):
        with patch.object(rules, "MIN_EVALUATIONS", 1), patch.object(rules, "MONTH", 0):
            self.scan()
        self.assertIn("retired guard", self.listing())

    def change(self, action, during=lambda: None):
        with patch.object(rules, "require_person"), patch.object(rules, "confirm", side_effect=lambda *_: during()):
            rules.change(action, self.rid)

    def test_confirmation(self):
        self.change("enforce", lambda: self.scan(True))
        self.assertIn("enforce guard", self.listing())
        self.assertIn("evaluated 1, fired 1", self.listing())

    def test_late_hit(self):
        self.retire()
        self.scan(True)
        self.assertIn("observe guard", self.listing())
        self.assertIn("evaluated 2, fired 1", self.listing())

    def test_confirmation_during_retirement(self):
        self.change("enforce", self.retire)
        self.assertIn("enforce guard", self.listing())
        self.assertIn("evaluated 1, fired 0", self.listing())

    def test_inline_counters(self):
        with self.db:
            rules.save(self.db, dict(self.snapshot, evaluations=4, hits=1))
        self.scan()
        self.assertIn("evaluated 5, fired 1", self.listing())
        self.assertEqual(rules.get(self.db, self.rid)["evaluations"], 4)

    def test_stale_scan(self):
        self.retire()
        self.change("observe")
        self.scan(True)
        self.assertIn("evaluated 0, fired 0", self.listing())

    def test_repeat(self):
        self.retire()
        with self.db:
            rules.learn(self.db, "guard", "repo", "incident", "foo", "two", finding="new")
        self.assertIn("observe guard", self.listing())
        self.assertIn("finding 'new'", self.listing())
        self.assertIn("evaluated 0, fired 0", self.listing())

    def verdict(self, source):
        with self.db:
            rules.learn(self.db, "guard", "repo", "incident", "foo", source, finding=source)

    def test_replays(self):
        self.verdict("two")
        self.verdict("three")
        self.retire()
        before = self.db.total_changes
        for source in ("one", "two", "three"):
            with self.subTest(source=source):
                self.verdict(source)
                self.assertEqual(self.db.total_changes, before)
                self.assertIn("retired guard", self.listing())

    def test_learning_replay(self):
        with self.db:
            rules.save(self.db, dict(self.snapshot, state="learning"))
        self.verdict("one")
        self.assertEqual(rules.get(self.db, self.rid), dict(self.snapshot, state="learning"))

    def match_guard(self, busy=False):
        path = rules.HOME / "diff"
        path.write_text("@@ -0,0 +1 @@\n+foo\n", encoding="utf-8")
        def open_diff(*args, **kwargs):
            if busy:
                self.db.execute("BEGIN EXCLUSIVE")
            return open(*args, **kwargs)
        with patch.dict(os.environ, OSRC_GUARD_DIFF=str(path), OSRC_GUARD_MODE_OVERRIDE=""), \
                patch.object(rules, "open", open_diff, create=True), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(rules.guard(["repo"]), 1)
        return out.getvalue()

    def test_busy_guard(self):
        with contextlib.redirect_stderr(io.StringIO()) as err:
            output = self.match_guard(busy=True)
        self.assertIn("MODE: observe", output)
        self.assertIn("WHAT:", output)
        self.assertNotIn("fired 0", output)
        self.assertIn("Could not save guard counts", err.getvalue())

    def test_current_hit(self):
        self.change("enforce")
        with patch.object(rules.time, "time", return_value=1):
            for _ in range(30):
                self.scan()
        output = self.match_guard()
        self.assertIn("evaluated 31, fired 1", output)
        self.assertNotIn("consider retirement", output)
        self.assertIn("MODE: enforce", output)

    def test_job_terminal(self):
        import team
        job = rules.HOME / "jobs/a"
        job.mkdir(parents=True)
        table = ({os.getpid(): 42, 42: 1}, {42: "start"})
        with patch.dict(os.environ, {"PATH": os.environ["PATH"]}, clear=True), \
                patch.object(team, "process_table", return_value=table), \
                patch.object(team.guard, "identity", return_value="start"), \
                patch.object(sys.stdin, "isatty", return_value=True), \
                patch.object(sys.stderr, "isatty", return_value=True):
            rules.require_person(None)
            (job / "supervisor_pid").write_text("42", encoding="utf-8")
            with self.assertRaises(ValueError):
                rules.require_person(None)
            (job / "supervisor_pid").write_text("99", encoding="utf-8")
            if os.name != "nt":
                pane = rules.HOME / "tmux"
                pane.write_text("#!/bin/sh\necho '42 managed'\n", encoding="utf-8")
                pane.chmod(0o700)
                (rules.HOME / "sessions").mkdir()
                (rules.HOME / "sessions/registry.jsonl").write_text(
                    '{"event":"start","session_id":"managed"}\n', encoding="utf-8")
                with patch.dict(os.environ, PATH=str(rules.HOME) + os.pathsep + os.environ["PATH"]), \
                        self.assertRaises(ValueError):
                    rules.require_person(None)
            (rules.HOME / "delegates").mkdir()
            (rules.HOME / "delegates/42").write_text('[42,"start"]', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "delegate"):
                rules.require_person(None)

    def test_finding_scan(self):
        words = "- Avoid `sk-" + "0"*20 + "`\n"
        with patch.object(sys, "stdin", io.StringIO(words)), contextlib.redirect_stderr(io.StringIO()) as err:
            rules.review(dict(state="verdict", url="repo", head="two", finding="new"))
        self.assertIn("left out", err.getvalue())
        self.assertEqual(self.db.execute("SELECT count(*) FROM rules").fetchone(), (1,))
        # A value beside a name looks like any other word, so the name alone keeps a finding out.
        for words in ("- OPENROUTER_API_KEY is plainwords\n", "- Clean finding\n"):
            with patch.object(sys, "stdin", io.StringIO(words)), contextlib.redirect_stderr(io.StringIO()):
                rules.review(dict(state="verdict", url="repo", head="two", finding="named"))
        self.assertEqual(self.db.execute("SELECT count(*) FROM rules").fetchone(), (2,))

    def test_person_gate(self):
        old = dict(plan="p", id="t1", state="held", hold=dict(risk="paid", reason="Q", answer=""))
        answer = dict(old["hold"], answered_by="person", answer="yes")
        with self.subTest("CI"), patch.dict(os.environ, CI="1"), self.assertRaisesRegex(ValueError, "local terminal"):
            rules.transition(old, dict(old, state="todo", hold=answer), "@release-person")
        forged = dict(answer, relayed_by="unknown", said="yes")
        with self.subTest("relay"), patch.dict(os.environ, clear=True), self.assertRaisesRegex(ValueError, "invalid orchestrator relay"):
            rules.transition(old, dict(old, state="todo", hold=forged), "@release-person")

    def test_report(self):
        folder = rules.HOME / "plans/p/tasks"
        folder.mkdir(parents=True)
        for i, data in enumerate([{"title": "Publish it"}, {"hold": {"default": "delete"}},
                                  {"options": ["pay"]}, {"deliver": "pr"}]):
            data.setdefault("hold", {})["reason"] = "Proceed?"
            (folder / str(i)).with_suffix(".json").write_text(json.dumps(data), encoding="utf-8")
        with contextlib.redirect_stdout(io.StringIO()) as output:
            rules.main("risk-report")
        self.assertIn("3/4", output.getvalue())

    def test_pending(self):
        for hold in [dict(risk="paid"), dict(pending_risk=True)]:
            old = dict(plan="p", id="t1", state="held", hold=dict(hold, reason="Q", answer=""))
            for update in [dict(answer="yes"), dict(reason=""), dict(pending_risk=False), dict(risk="access")]:
                with self.subTest(hold=hold, update=update), self.assertRaises(ValueError):
                    rules.transition(old, dict(old, hold=dict(old["hold"], **update)))
            for state in ["running", "canceled"]:
                with self.subTest(hold=hold, state=state), self.assertRaises(ValueError):
                    rules.transition(old, dict(old, state=state, hold={}))


class Proof(unittest.TestCase):
    def test_migration_and_late_hit(self):
        with tempfile.TemporaryDirectory(dir=os.environ["HOME"]) as home:
            root = Path(home) / "proof"
            root.mkdir()
            db = sqlite3.connect(root / "observations.sqlite3")
            db.execute("CREATE TABLE hits(rule TEXT,head TEXT,fired INTEGER,PRIMARY KEY(rule,head))")
            db.executemany("INSERT INTO hits VALUES('key',?,0)", [(str(i),) for i in range(30)])
            db.commit()
            db.close()
            start = int(time.time())
            db = proof.history(home)
            try:
                migrated = db.execute("SELECT count(*),sum(fired) FROM hits WHERE evaluated_at>=?", (start,))
                self.assertEqual(tuple(migrated.fetchone()), (30, 0))
                self.assertFalse(proof.retired(db, "key"))
                def finish(*args):
                    with db:
                        db.execute("UPDATE hits SET evaluated_at=0")
                    self.assertTrue(proof.retired(db, "key"))
                    return [("key", dict(incident="again", check="changed:tests"), True, True)]
                with patch.object(proof, "evaluate", finish):
                    proof.record(db, "ship", "test", home, "a"*40, "b"*40, "0")
                self.assertEqual(db.execute("SELECT verdict FROM observations").fetchone()[0], "flagged")
                self.assertFalse(proof.retired(db, "key"))
                self.assertEqual(db.execute("SELECT sum(fired) FROM hits").fetchone()[0], 1)
            finally:
                db.close()


if __name__ == "__main__":
    unittest.main()
