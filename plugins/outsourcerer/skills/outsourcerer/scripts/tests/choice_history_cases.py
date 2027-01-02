"""Check history ranking and safe excerpts with pre-existing decision rows."""
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import choice_history as h


class History(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        self.home = Path(fixture.name).resolve()
        self.root = self.home / "repo"
        self.root.mkdir()
        h.git(self.root, "init", "-q")
        self.db = self.home / "rules.sqlite"
        with sqlite3.connect(self.db) as db:
            db.execute("CREATE TABLE choices (id, scope, state, created, data)")
            for index, (state, undo) in enumerate([
                    ("open", "yes"), ("open", "no"), ("open", "unsure"),
                    ("resolved", "no"), ("reviewed", "no"), ("flagged", "yes"),
                    ("withdrawn", "yes"), ("open", "yes")]):
                path = "src/x" if index < 5 else "src/z"
                data = dict(choice=str(index), undo=undo, touches=[path], flag="check\n## dates")
                values = (str(index), str(self.root), state, index, json.dumps(data))
                self.assertEqual(db.execute("INSERT INTO choices VALUES(?,?,?,?,?)", values).rowcount, 1)
                self.assertEqual(db.execute("SELECT * FROM choices WHERE id=?", (str(index),)).fetchone(), values)
        self.rows = h.matches(self.db, self.root, ["src/x"], self.root)

    def test_rank(self):
        self.assertEqual([r["id"] for r in self.rows], list("5432107"))
        self.assertEqual([r["status"] for r in self.rows], [
            "a person asked to change this: check ## dates", "a person saw this and left it",
            "a person settled this", "waiting for a person", "waiting for a person",
            "not reviewed by a person", "not reviewed by a person"])

    def test_limits(self):
        rows = self.rows * 2
        brief = h.brief(rows)
        self.assertEqual(brief.count("> Decision:"), 8)
        self.assertIn("More choices", brief)
        self.assertEqual(h.reasons(rows).count("decision:"), 8)
        rows[0]["rejected"] = ["long " * 100] * 10
        self.assertLessEqual(len(h.brief(rows)), 4000)
        self.assertLessEqual(len(h.reasons(rows)), 4000)

    def test_secret(self):
        data = dict(choice="drop", revisit="sk-" + "0" * 20)
        self.assertEqual(h.reasons([data, dict(choice="keep")]), "decision: keep")

    def test_side_checkout(self):
        # 0.26.0 filed choices under the side checkout they were made in.
        side = self.home / "side"
        h.git(self.root, "-c", "user.name=t", "-c", "user.email=t@example.com",
              "commit", "-q", "--allow-empty", "-m", "start")
        h.git(self.root, "worktree", "add", "-q", str(side), "-b", "side")
        with sqlite3.connect(self.db) as db:
            for cid, scope in (("side", side), ("stranger", self.home / "other")):
                db.execute("INSERT INTO choices VALUES(?,?,?,?,?)", (
                    cid, str(scope), "open", 9, json.dumps(dict(choice=cid, undo="yes", touches=["src/x"]))))
        for root in (self.root, side):
            found = [r["id"] for r in h.matches(self.db, root, ["src/x"], root)]
            self.assertIn("side", found)
            self.assertIn("5", found)
            self.assertNotIn("stranger", found)

    def test_linked_path(self):
        link = self.home / "link"
        link.symlink_to(self.root)
        (self.root / "src").mkdir()
        for path in ("src/x", "src/new"):
            self.assertEqual(h.relative(str(link / path), self.root, self.root), path)
        self.assertEqual(h.relative(str(self.home / "other"), self.root, self.root), "")

    def test_missing_worktree(self):
        home = self.home
        (home / "meta.json").write_text(json.dumps(dict(cwd=str(self.root), base_sha="1"*40)))
        self.assertIsNone(h.changed(home))

    def test_file_limit(self):
        home = self.home
        root = self.root
        h.git(root, "-c", "user.name=test", "-c", "user.email=test@example.org",
              "commit", "-qm", "base", "--allow-empty")
        base = h.git(root, "rev-parse", "HEAD").decode().strip()
        for i in range(205):
            (root / f"file {i}").touch()
        (home / "meta.json").write_text(json.dumps(dict(worktree=str(root), base_sha=base)))
        self.assertEqual(len(h.changed(home)), 200)
        (home / "meta.json").write_text(json.dumps(dict(worktree=str(root))))
        self.assertIsNone(h.changed(home))


unittest.main()
