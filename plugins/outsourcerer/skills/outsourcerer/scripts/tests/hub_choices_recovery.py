"""Regression checks for saved Mission Control replies."""
from contextlib import closing
import io
import json
import os
import sqlite3
import subprocess
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import hub_answers as answers
import hub_choices as page
from hub_cards import Cards, read, write


class Recovery(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory(dir=os.environ["HOME"])
        self.addCleanup(folder.cleanup)
        self.cards = Cards(folder.name)
        self.path = page.answer_path(self.cards)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.hub = SimpleNamespace(cards=self.cards, choice_views={}, engine="engine", osrc_home=folder.name)
        self.rec = dict(id="abc", ids=["b"], seen="snapshot", notes={}, said="Send one reply",
                        state="waiting", owner="lead", deliveredAt="2027-01-01T00:00:00Z")
        self.view = dict(open=[], blocking=[], flagged=[], history=[])
        mock = patch.object(page, "list_choices", return_value=self.view)
        mock.start()
        self.addCleanup(mock.stop)

    def test_busy_second_file(self):
        paths = [self.path.with_name(key + ".json") for key in ("first", "second")]
        def pending(*args):
            return [(dict(id=p.stem, q="Ready?"), "answered", {}, p) for p in paths if not p.exists()]
        def busy(path, rec):
            if path == paths[1]:
                raise PermissionError("busy")
            write(path, rec)
        with patch.object(answers, "items", pending), patch("sys.stdout", new_callable=io.StringIO) as out:
            with patch.object(answers, "write", busy):
                self.assertEqual(answers.deliver(self.cards, "lead", "engine"), 0)
            self.assertFalse(paths[1].exists())
            self.assertNotIn("EVENT answer second", out.getvalue())
            self.assertEqual(answers.deliver(self.cards, "lead", "engine"), 0)
            for p in paths:
                self.assertTrue(read(p, {})["deliveredAt"])
                self.assertEqual(out.getvalue().count("EVENT answer " + p.stem), 1)

    def test_late_commit(self):
        write(self.path, self.rec)
        def retry(*args, **kwargs):
            with closing(sqlite3.connect(self.cards.hub.parent / "rules.sqlite")) as db, db:
                db.execute("CREATE TABLE choices(id TEXT PRIMARY KEY, state TEXT, data TEXT)")
                data = dict(review_receipt=dict(relayed_by="lead", said=self.rec["said"]))
                self.assertEqual(db.execute("INSERT INTO choices VALUES ('b','reviewed',?)",
                                            (json.dumps(data),)).rowcount, 1)
            return SimpleNamespace(returncode=1)
        with patch.object(answers.subprocess, "run", retry):
            self.assertEqual(answers.relay_choices(self.cards, "lead", "engine", "abc"), 0)
        self.assertEqual(read(self.path, {})["state"], "recorded")

    def test_idle_poll(self):
        shell = Path(answers.__file__).with_name("hub-answers.sh")
        waiting = {k:v for k,v in self.rec.items() if k not in ("owner", "deliveredAt")}
        for rec, expected in [(self.rec, 1), (dict(self.rec, state="recorded"), 1),
                              (waiting, 0), (dict(waiting, state="cancelled"), 1),
                              (dict(waiting, state="refused"), 1),
                              ({"state":"recorded"}, 0), (dict(self.rec, deliveredAt=""), 0)]:
            write(self.path, rec)
            result = subprocess.run(["bash", "-c", '. "$1"; _osrc_choices_pending', "test", str(shell)],
                                    env=dict(os.environ, OSRC_HOME=str(self.cards.hub.parent)))
            self.assertEqual(result.returncode, expected)
        self.path.write_text('{"state":"recorded"', encoding="utf-8")
        # Only the session that can relay the damaged reply keeps waiting for it.
        for relay, code in (("check", 6), ("yes", 5)):
            self.assertEqual(answers.deliver(self.cards, "lead", "engine", relay), code)
        with patch("sys.stderr", new_callable=io.StringIO) as err:
            answers.waiting(self.cards)
        self.assertIn("choices.json", err.getvalue())

    def test_crash_around_print(self):
        waiting = {k: v for k, v in self.rec.items() if k not in ("owner", "deliveredAt")}
        write(self.path, waiting)
        def once():
            with patch("sys.stdout", new_callable=io.StringIO) as out, patch("sys.stderr", new_callable=io.StringIO):
                answers.deliver(self.cards, "lead", "engine", "yes")
            return out.getvalue().count("EVENT answer")
        with patch("builtins.print", side_effect=SystemExit), self.assertRaises(SystemExit):
            answers.deliver(self.cards, "lead", "engine", "yes")
        self.assertNotIn("deliveredAt", read(self.path, {}))
        # A refused stamp after the print may repeat the answer, never lose it.
        def refuse(path, rec):
            if rec.get("deliveredAt"):
                raise PermissionError("busy")
            write(path, rec)
        with patch.object(answers, "write", refuse):
            self.assertEqual(once(), 1)
        self.assertEqual([once(), once()], [1, 0])

    def test_damage(self):
        def post(body):
            return page.choices(self.hub, review=True, body=body)[1]

        partial = [json.dumps({k: v for k, v in self.rec.items() if k != field})
                   for field in ("notes", "ids", "id")]
        old = dict(self.rec)
        old["reply"] = old.pop("state")
        for raw in ["", "{", "null", "{}", '["bad"]', json.dumps(old), *partial]:
            self.path.write_text(raw, encoding="utf-8")
            view, code = page.choices(self.hub)
            self.assertEqual(code, 200)
            self.assertIn("choices.json", view["warning"])
            self.assertEqual(post({"seen": "snapshot", "answered":["b"], "flags": []}), 409)
            self.assertEqual(post({"cancel": "abc"}), 409)
            self.assertEqual(post({"setAside": "old"}), 409)
            self.assertEqual(post({"setAside": view["damaged"]}), 200)
            self.assertFalse(self.path.exists())
            self.assertTrue(any(p.read_text(encoding="utf-8") == raw for p in self.path.parent.glob("choices.json.*")))

    def test_ordinary(self):
        self.path.write_text("{", encoding="utf-8")
        path = self.path.with_name("lead--q.json")
        row = dict(id="q", risk="", q="Ready?")
        rec = dict(note="yes")
        with patch.object(answers, "items", return_value=[(row, "answered", rec, path)]), \
                patch("sys.stderr", new_callable=io.StringIO) as err:
            self.assertEqual(answers.deliver(self.cards, "lead", "engine", "yes"), 0)
            self.assertIn("choices.json", err.getvalue())
        with patch.object(answers, "items", return_value=[(row, "delivered", read(path, {}), path)]), \
                patch("sys.stdout", new_callable=io.StringIO) as out:
            answers.answers(self.cards, "lead",["--json"])
            self.assertEqual(json.loads(out.getvalue())[0]["note"], "yes")

    def test_damaged_owner(self):
        # A reply may not be claimed by an orchestrator whose own cards cannot be read.
        rec = {k: v for k, v in self.rec.items() if k not in ("owner", "deliveredAt")}
        write(self.path, rec)
        project = self.cards.hub / "projects" / "lead.json"
        project.parent.mkdir(parents=True, exist_ok=True)
        project.write_text("{broken", encoding="utf-8")
        with patch("sys.stdout", new_callable=io.StringIO) as out:
            with self.assertRaises(ValueError):
                answers.deliver(self.cards, "lead", "engine", "yes")
        self.assertEqual(out.getvalue(), "")
        self.assertNotIn("deliveredAt", read(self.path, {}))
        project.unlink()
        with patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(answers.deliver(self.cards, "lead", "engine", "yes"), 0)
        self.assertIn("--relay-choices abc", out.getvalue())

    def test_cancel_before_delayed_commit(self):
        home = self.cards.hub.parent
        (home / "owners/lead").mkdir(parents=True)
        write(self.path, dict(self.rec, state="cancelled"))
        with closing(sqlite3.connect(home / "rules.sqlite")) as db, db:
            db.execute("CREATE TABLE choices(id TEXT PRIMARY KEY, scope TEXT, state TEXT, created INTEGER, data TEXT)")
            db.execute("INSERT INTO choices VALUES ('b','project','open',0,'{}')")
        proof = dict(relayed_by="lead", answered_by="person", said=self.rec["said"])
        result = subprocess.run([sys.executable, "-I", str(Path(answers.__file__).with_name("choices.py")),
                                 str(home), "review", json.dumps(proof), "--seen", "snapshot",
                                 "--answered", "b", "--flags-stdin"], input="{}", encoding="utf-8",
                                capture_output=True, env=dict(PATH=os.environ["PATH"], HOME=str(home),
                                                              OSRC_HOME=str(home), OSRC_CHOICE_REPLY="abc"))
        self.assertIn("no longer waiting", result.stderr)
        self.assertNotEqual(result.returncode, 0)
        with closing(sqlite3.connect(home / "rules.sqlite")) as db:
            self.assertEqual(db.execute("SELECT state FROM choices").fetchone(), ("open",))

    def test_receipt(self):
        for proof, expected in [(None, "refused"), (dict(relayed_by="lead", said=self.rec["said"]), "recorded")]:
            self.view["history"] = [dict(id="b", state="reviewed", review_receipt=proof)]
            write(self.path, self.rec)
            self.assertEqual(page.choices(self.hub)[0]["reply"], expected)
            self.assertEqual(read(self.path,{})["state"], expected)

    def test_owner(self):
        self.view.update(open=[dict(id="b")], token="snapshot")
        write(self.path, self.rec)
        self.assertEqual(page.choices(self.hub)[0]["owner"], "lead")

    def test_oversize(self):
        write(self.path, dict(self.rec, ids=list(map(str, range(40)))))
        self.assertIn("damaged", page.choices(self.hub)[0])

    def test_linked_database(self):
        write(self.path, self.rec)
        (self.cards.hub.parent / "rules.sqlite").symlink_to(self.path)
        with patch.object(answers.subprocess, "run") as run:
            with self.assertRaisesRegex(ValueError, "rules.sqlite"):
                answers.relay_choices(self.cards, "lead", "engine", "abc")
            run.assert_not_called()

    def test_long(self):
        notes = {str(i): "x" * 500 for i in range(8)}
        write(self.path, dict(self.rec, notes=notes, ids=list(notes), said="\n".join(notes.values())))
        with patch.object(answers.subprocess, "run", return_value=SimpleNamespace(returncode=0)) as run:
            answers.relay_choices(self.cards, "lead", "engine", "abc")
            args, opts = run.call_args
            self.assertEqual(opts["env"]["OSRC_HOME"], str(self.cards.hub.parent))
            self.assertEqual(args[0][4], self.rec["seen"])
            self.assertLess(sum(map(len, args[0])), 4096)
            self.assertEqual(json.loads(opts["input"]), notes)


if __name__ == "__main__":
    unittest.main()
