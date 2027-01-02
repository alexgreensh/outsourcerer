"""Offline guard mistake cases. Run with python3 -I in a private HOME."""
import contextlib
from concurrent.futures import ThreadPoolExecutor
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import rules


class Repeat(unittest.TestCase):
    def setUp(self):
        for stream in ("stdout", "stderr"):
            output = patch.object(sys, stream, io.StringIO())
            output.start()
            self.addCleanup(output.stop)
        old = Path.cwd()
        tmp = tempfile.TemporaryDirectory(dir=os.environ["HOME"])
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, old)
        os.chdir(tmp.name)
        self.repo = str(Path.cwd())
        rules.HOME = Path("state")
        self.git("init", "-q")
        self.commit = self.change("initial")
        base = patch.dict(os.environ, OSRC_GUARD_BASE=self.commit)
        base.start()
        self.addCleanup(base.stop)
        self.db = rules.database()
        self.addCleanup(self.db.close)
        self.rid = rules.key("guard", self.repo, "bad")
        self.review("first")
        person = patch.object(rules, "require_person")
        self.person = person.start()
        self.addCleanup(person.stop)
        confirm = patch.object(rules, "confirm")
        confirm.start()
        self.addCleanup(confirm.stop)

    def git(self, *args):
        return subprocess.check_output(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                                        *args], encoding="utf-8").strip()

    def change(self, value):
        Path("test_case.py").write_text(value + "\n", encoding="utf-8")
        self.git("add", "test_case.py")
        self.git("commit", "-qm", value)
        return self.git("rev-parse", "HEAD")

    def review(self, source, text="bad"):
        with patch.object(sys, "stdin", ["- " + text]):
            rules.review(dict(state="verdict", url=self.repo, head=source, finding="item"))

    def fix(self, sha, check="guard"):
        rules.main("fix", self.rid, sha, check)

    def listing(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rules.main("list")
        return out.getvalue().splitlines()

    def test_proof(self):
        Path("test_untracked.py").write_text("pass", encoding="utf-8")
        for sha, check, why in [("", "guard", "commit"), ("a"*40, "guard", "commit"),
                                (self.commit, "", "check"), (self.commit, "test_missing.py", "test"),
                                (self.commit, "test_untracked.py", "test"), (self.commit, "note.md", "test")]:
            with self.assertRaisesRegex(ValueError, why):
                self.fix(sha, check)
        self.assertIn("open", self.listing()[0])
        self.person.side_effect = ValueError("person required")
        with self.assertRaisesRegex(ValueError, "person"):
            self.fix(self.commit)
        self.assertIn("open", self.listing()[0])

    def test_two_returns(self):
        self.review("first", "other")
        other = rules.key("guard", self.repo, "other")
        self.fix(self.commit)
        rules.main("fix", other, self.commit, "guard")
        barrier = threading.Barrier(2)

        def report(head):
            barrier.wait(timeout=5)
            rules.review(dict(state="verdict", url=self.repo, head=head, finding="item"))

        # Distinct reports race on one rule. The same review can reopen two rules.
        heads = [self.change("later"), self.change("latest")]
        with patch.object(sys, "stdin", ["- bad"]):
            with ThreadPoolExecutor(2) as pool:
                list(pool.map(report, heads))
        with patch.object(sys, "stdin", ["- bad", "- other"]):
            rules.review(dict(state="verdict", url=self.repo, head=heads[-1], finding="item"))
        first, second = self.listing()
        self.assertIn("returned, returns 2", first)
        self.assertIn("returned, returns 1", second)
        self.assertIn("check in code", second)
        out = io.StringIO()
        with contextlib.redirect_stderr(out):
            rules.notices(self.repo, self.db)
            rules.notices(self.repo, self.db)
        for rid in (self.rid, other):
            self.assertEqual(out.getvalue().count(rid), 1)

    def test_replay_order_and_notice(self):
        self.review("other", "other")
        self.fix(self.commit, "test_case.py")
        self.review("first")
        self.review(self.commit)
        self.assertIn("fixed", self.listing()[-1])
        fresh = self.change("fresh")
        self.review(fresh)
        self.review(fresh)
        self.assertIn("returned", self.listing()[0])
        self.assertIn("returns 1", self.listing()[0])
        self.assertIn("observe guard", self.listing()[0])
        out = io.StringIO()
        with contextlib.redirect_stderr(out), patch.object(rules, "scope", return_value=self.repo):
            for _ in range(2):
                rules.hints([], "view", "p")
        self.assertEqual(out.getvalue().count(self.rid), 1)
        self.fix(self.change("second"))
        self.review(fresh)
        self.assertIn("fixed", self.listing()[-1])
        self.review(self.change("again"))
        self.assertIn("returns 2", self.listing()[0])
        history = rules.get(self.db, self.rid)["fixes"]
        self.assertEqual(history[0]["commit"], self.commit)
        self.assertTrue(all(f["by"] and f["at"] for f in history))

    def test_legacy_and_damage(self):
        with self.db:
            rules.save(self.db, dict(id=self.rid, kind="guard", scope=self.repo, text="bad",
                                     value="bad", source="first", state="observe"))
            rules.save(self.db, dict(id="broken", kind="guard"))
        self.assertIn("open", self.listing()[0])
        self.assertIn("Skipping damaged rule", sys.stderr.getvalue())

    def test_portable(self):
        with patch.dict(sys.modules, pwd=None):
            import runpy
            runpy.run_path(rules.__file__)
        with patch.object(os, "getuid", None, create=True):
            self.fix(self.commit)

    def test_old_proof(self):
        seen = self.change("bad")
        self.review(seen)
        for sha in (seen, self.commit):
            with self.subTest(sha=sha), self.assertRaises(ValueError):
                self.fix(sha)

    def test_file_proof(self):
        Path("tests.d").mkdir()
        Path("tests.d/README.md").touch()
        self.git("add", "tests.d")
        self.git("commit", "-qm", "docs")
        for check in ("tests.d/", "test_case.py"):
            with self.subTest(check=check), self.assertRaises(ValueError):
                self.fix(self.git("rev-parse", "HEAD"), check)
        with self.db:
            rules.save(self.db, dict(rules.get(self.db, self.rid), state="learning"))
        with self.assertRaises(ValueError):
            self.fix(self.commit, "test_case.py")

    def scan(self):
        Path("diff").write_text("@@ -0 +1 @@\n+bad\n", encoding="utf-8")
        with patch.dict(os.environ, OSRC_GUARD_DIFF="diff", OSRC_GUARD_MODE_OVERRIDE=""):
            self.assertEqual(rules.guard({self.repo}), 1)

    def test_damage_scan(self):
        self.fix(self.commit)
        self.change("bad")
        with self.db:
            r = dict(rules.get(self.db, self.rid), state="enforce")
            rules.save(self.db, r)
            rules.save(self.db, dict(id="broken", kind="guard"))
            for name, value in (("seen", 123), ("status", "oops"), ("fixes", {})):
                rules.save(self.db, dict(r, id=name, **{name: value}))
        self.scan()
        self.assertIn("MODE: enforce", sys.stdout.getvalue())
        self.assertIn("returns 1", self.listing()[0])
        for name in ("broken", "seen", "status", "fixes"):
            self.assertIn(repr(name), sys.stderr.getvalue())

    def test_damaged_counts(self):
        with self.db:
            rules.save(self.db, dict(rules.get(self.db, self.rid), state="enforce"))
            row = (self.rid, '{"hits":"broken"}')
            self.assertEqual(self.db.execute("INSERT INTO guard_stats VALUES(?,?)", row).rowcount, 1)
            self.assertEqual(self.db.execute("SELECT * FROM guard_stats").fetchone(), row)
        self.scan()
        self.assertIn("MODE: enforce", sys.stdout.getvalue())
        self.assertIn("Skipping damaged", sys.stderr.getvalue())

    def test_rewritten(self):
        self.fix(self.change("clean"))
        self.git("checkout", "-q", self.commit)
        self.change("intermediate")
        self.change("clean")
        self.change("bad")
        self.scan()
        self.assertIn("cannot tell", self.listing()[0])

    def test_sibling(self):
        self.change("bad")
        self.fix(self.change("initial"))
        self.git("checkout", "-q", self.commit)
        head = self.change("bad sibling")
        self.scan()
        self.assertIn("cannot tell", self.listing()[0])
        self.assertIn(head, self.listing()[0])

    def test_base_before_fix(self):
        self.fix(self.change("assert no bad"), "test_case.py")
        self.git("commit", "--allow-empty", "-qm", "clean")
        with patch.dict(os.environ, OSRC_GUARD_BASE=self.commit):
            self.scan()
        self.assertIn("cannot tell", self.listing()[0])
        self.assertIn("returns 0", self.listing()[0])

    def test_guard_followup(self):
        self.fix(self.change("clean"))
        with patch.dict(os.environ, OSRC_GUARD_BASE=self.commit):
            self.change("bad")
            self.scan()
            rules.notices(self.repo, self.db)
            self.git("commit", "--allow-empty", "-qm", "unrelated")
            self.scan()
            rules.notices(self.repo, self.db)
            self.assertIn("returned, returns 1", self.listing()[0])
            self.assertEqual(sys.stderr.getvalue().count("Mistake returned"), 1)
            self.fix(self.change("clean again"))
            self.change("bad")
            self.scan()
            rules.notices(self.repo, self.db)
            self.assertIn("returned, returns 2", self.listing()[0])
            self.assertEqual(sys.stderr.getvalue().count("Mistake returned"), 2)

    def test_guard_additions_before_unrelated_tip(self):
        self.fix(self.change("clean"))
        with patch.dict(os.environ, OSRC_GUARD_BASE=self.commit):
            self.change("bad")
            self.scan()
            rules.notices(self.repo, self.db)
            additions = [self.change("bad again"), self.change("bad again\nbad once more")]
            self.git("commit", "--allow-empty", "-qm", "unrelated")
            self.scan()
            rules.notices(self.repo, self.db)
            self.assertIn("returned, returns 2", self.listing()[0])
            self.assertEqual(sys.stderr.getvalue().count("Mistake returned"), 2)
            seen = set(rules.sources(rules.get(self.db, self.rid)))
            self.assertTrue(set(additions) <= seen)
            self.assertNotIn(self.git("rev-parse", "HEAD"), seen)

    def long_history(self):
        data = "".join(f"commit refs/heads/history\ncommitter Test <t@example.org> {1000000000+i} +0000\n"
                       "data 1\nx\n" + (f"from {self.commit}\n" if not i else "") + "\n"
                       for i in range(210))
        subprocess.run(["git", "fast-import", "--quiet"], input=data, encoding="utf-8", check=True)
        self.git("checkout", "-q", "history")
        return self.git("rev-parse", "HEAD")

    def bounded(self):
        with patch.object(subprocess, "check_output", wraps=subprocess.check_output) as calls:
            self.scan()
        budgets = [c.kwargs["timeout"] for c in calls.call_args_list]
        self.assertTrue(5 >= budgets[0] > budgets[-1] > 0)

    def test_two_fixes(self):
        os.environ["OSRC_GUARD_BASE"] = self.long_history()
        self.review("second", "ad")
        first = self.change("one")
        self.fix(first)
        second = self.change("two")
        rules.main("fix", rules.key("guard", self.repo, "ad"), second, "guard")
        self.change("bad")
        self.bounded()
        self.assertEqual(sum("returns 1" in row for row in self.listing()), 2)

    def test_mixed_open(self):
        self.fix(self.commit)
        self.review("second", "ad")
        self.change("bad")
        head = self.change("bad again")
        self.bounded()
        other = rules.get(self.db, rules.key("guard", self.repo, "ad"))
        self.assertEqual(other["seen"], ["second", head])

    def test_old_fix(self):
        self.fix(self.commit)
        os.environ["OSRC_GUARD_BASE"] = self.long_history()
        self.change("bad")
        self.bounded()
        self.assertIn("returns 1", self.listing()[0])

    def test_long_history(self):
        self.fix(self.commit)
        self.long_history()
        self.change("bad")
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])

    def commit_file(self, name, text):
        Path(name).write_text(text, encoding="utf-8")
        self.git("add", name)
        self.git("commit", "-qm", "edit " + name)
        return self.git("rev-parse", "HEAD")

    def test_reverted_copy_beside_the_fix_line(self):
        line = "assert 'bad' not in out\n"
        fixed = self.commit_file("test_out.py", line)
        self.fix(fixed, "test_out.py")
        for middle in (line + line, "", "other\n" + line + line):
            with self.subTest(middle=middle):
                self.git("checkout", "-q", "--detach", fixed)
                self.commit_file("test_out.py", middle)
                self.commit_file("test_out.py", line)
                self.scan()
                self.assertIn("fixed, returns 0", self.listing()[0])

    def test_reverted_copy_beside_an_old_branch(self):
        self.git("checkout", "-qb", "old")
        self.commit_file("side.py", "bad\n")
        self.git("checkout", "-q", "--detach", self.commit)
        self.change("clean")
        self.git("merge", "-q", "old", "-m", "merge")
        self.fix(self.git("rev-parse", "HEAD"))
        self.commit_file("side.py", "bad\nbad\n")
        self.commit_file("side.py", "bad\n")
        self.scan()
        self.assertIn("fixed, returns 0", self.listing()[0])

    def test_reverted_copy_beside_a_counted_return(self):
        self.fix(self.commit)
        self.commit_file("app.py", "bad\n")
        self.scan()
        self.commit_file("app.py", "bad\nbad\n")
        self.commit_file("app.py", "bad\n")
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])

    def test_second_copy_counts(self):
        line = "assert 'bad' not in out\n"
        self.fix(self.commit_file("test_out.py", line), "test_out.py")
        self.commit_file("test_out.py", line + line)
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])

    def test_copy_from_before_the_range_counts(self):
        line = "assert 'bad' not in out\n"
        fixed = self.commit_file("test_out.py", line)
        self.fix(fixed, "test_out.py")
        self.commit_file("test_out.py", line + line)
        with patch.dict(os.environ, OSRC_GUARD_BASE=fixed):
            self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])
        self.assertNotIn("cannot tell", self.listing()[0])

    def test_whitespace_is_not_a_return(self):
        self.git("config", "core.autocrlf", "false")
        fixed = self.commit_file("test_out.py", "assert 'bad' not in out\n")
        self.fix(fixed, "test_out.py")
        for text in (b"assert 'bad' not in out\r\n", b"if x:\n    assert 'bad' not in out\n"):
            with self.subTest(text=text):
                self.git("checkout", "-q", "--detach", fixed)
                Path("test_out.py").write_bytes(text)
                self.git("commit", "-qam", "format")
                self.scan()
                self.assertIn("fixed, returns 0", self.listing()[0])

    def test_literal_names_at_the_fix(self):
        line = "assert 'bad' not in out\n"
        Path("app/[id]").mkdir(parents=True)
        self.commit_file("app/[id]/test_page.py", line)
        self.commit_file("foo1.py", "x\n")
        self.fix(self.git("rev-parse", "HEAD"))
        self.commit_file("app/[id]/test_page.py", "")
        self.commit_file("app/[id]/test_page.py", line)
        self.scan()
        self.assertIn("fixed, returns 0", self.listing()[0])
        self.commit_file("[f]oo1.py", "bad\n")
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])

    def test_folder_replaced_by_a_file(self):
        Path("app").mkdir()
        self.fix(self.commit_file("app/one.py", "x\n"))
        self.git("rm", "-qr", "app")
        self.commit_file("app", "bad\n")
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])

    def test_odd_names_from_a_subfolder(self):
        self.fix(self.commit)
        os.mkdir("sub")
        self.commit_file("a \"b\" [c]\u05d0.py", "bad\n")
        out = Path("diff").resolve()
        out.write_text("@@ -0 +1 @@\n+bad\n", encoding="utf-8")
        rules.HOME = rules.HOME.resolve()
        os.chdir("sub")
        with patch.dict(os.environ, OSRC_GUARD_DIFF=str(out)):
            self.assertEqual(rules.guard({self.repo}), 1)
        self.assertIn("returned, returns 1", self.listing()[0])

    def failing(self, command):
        original = subprocess.check_output

        def checked(args, **kwargs):
            if command in args:
                raise subprocess.TimeoutExpired("git", 5)
            return original(args, **kwargs)
        return patch.object(subprocess, "check_output", checked)

    def test_retry_clears_doubt_from_a_later_tip(self):
        self.fix(self.commit)
        self.change("bad")
        self.commit_file("README", "words\n")
        with self.failing("blame"):
            self.scan()
        self.assertIn("cannot tell", self.listing()[0])
        self.scan()
        self.assertIn("returned, returns 1", self.listing()[0])
        self.assertNotIn("cannot tell", self.listing()[0])

    def test_open_hit_without_head_keeps_later_doubt(self):
        self.change("bad")
        with self.failing("rev-parse"):
            self.scan()
        self.fix(self.change("clean"))
        self.change("bad")
        with self.failing("rev-parse"):
            self.scan()
        self.assertIn("cannot tell", self.listing()[0])

    def test_one_lost_fix_leaves_the_others_proven(self):
        self.review("second", "ad")
        other = rules.key("guard", self.repo, "ad")
        self.fix(self.commit)
        rules.main("fix", other, self.commit, "guard")
        with self.db:
            rule = rules.get(self.db, other)
            rule["fixes"][-1]["commit"] = "0" * 40
            rules.save(self.db, rule)
        self.change("bad")
        self.scan()
        self.assertIn("returned, returns 1", rules.describe(rules.get(self.db, self.rid)))
        self.assertIn("cannot tell", rules.describe(rules.get(self.db, other)))

    def test_old_side(self):
        fixed = self.change("clean")
        self.fix(fixed)
        self.git("checkout", "-qb", "side", self.commit)
        Path("side.py").write_text("bad\n", encoding="utf-8")
        self.git("add", "side.py")
        self.git("commit", "-qm", "side")
        self.git("checkout", "-q", "--detach", fixed)
        self.git("merge", "-q", "side", "-m", "merge")
        self.scan()
        self.assertIn("fixed, returns 0", self.listing()[0])

    def test_scratch_revert(self):
        self.fix(self.commit)
        self.change("bad")
        os.environ["OSRC_GUARD_BASE"] = self.change("initial")
        Path("scratch").write_text("bad", encoding="utf-8")
        self.scan()
        self.assertIn("fixed, returns 0", self.listing()[0])

    def test_binary_attribute(self):
        self.fix(self.commit)
        Path(".gitattributes").write_text("*.py -diff\n", encoding="utf-8")
        self.git("add", ".gitattributes")
        Path("test_case.py").write_bytes(b"\0fake\nbad\n")
        self.git("commit", "-qam", "binary")
        head = self.git("rev-parse", "HEAD")
        self.scan()
        self.assertEqual(["first", self.commit, head], rules.get(self.db, self.rid)["seen"])

    def test_open_timeout(self):
        with patch.object(subprocess, "check_output", side_effect=subprocess.TimeoutExpired("git", 5)):
            self.scan()
        self.assertNotIn("cannot tell", self.listing()[0])

    def test_missing_base(self):
        self.fix(self.commit)
        self.change("bad")
        os.environ.pop("OSRC_GUARD_BASE")
        self.scan()
        self.assertIn("cannot tell", self.listing()[0])

    def test_guard_history_timeout_and_retry(self):
        self.fix(self.commit)
        self.review("second", "ad")
        other = rules.key("guard", self.repo, "ad")
        earlier = self.change("bad earlier")
        rules.main("fix", other, self.change("clean"), "guard")
        latest = self.change("bad")
        with patch.object(subprocess, "check_output", side_effect=subprocess.TimeoutExpired("git", 5)):
            self.scan()
        for row in self.listing():
            self.assertIn("cannot tell", row)
            self.assertIn("fixed, returns 0", row)
        self.bounded()
        with patch.object(subprocess, "check_output", side_effect=subprocess.TimeoutExpired("git", 5)):
            self.scan()
        self.scan()
        for rid in (self.rid, other):
            rule = rules.get(self.db, rid)
            self.assertNotIn("cannot tell", rules.describe(rule))
            self.assertEqual(rule["returns"], 1)
            self.assertIn(latest, rule["seen"])
            self.assertNotIn(earlier, rule["seen"])

    def test_guard_merge_counted_commit(self):
        fixed = self.change("clean")
        self.fix(fixed)
        with patch.dict(os.environ, OSRC_GUARD_BASE=self.commit):
            self.git("checkout", "-qb", "topic")
            self.change("bad")
            self.scan()
            rules.notices(self.repo, self.db)
            self.git("checkout", "-q", "--detach", fixed)
            self.git("merge", "-q", "--no-ff", "topic", "-m", "merge")
            self.scan()
            rules.notices(self.repo, self.db)
            self.assertIn("returned, returns 1", self.listing()[0])
            self.assertEqual(sys.stderr.getvalue().count("Mistake returned"), 1)
            self.assertNotIn("cannot tell", self.listing()[0])

    def test_bare_remote(self):
        rules.HOME = rules.HOME.resolve()
        url = self.repo + "/origin.git"
        self.git("clone", "-q", "--bare", ".", url)
        self.git("remote", "add", "origin", url)
        self.rid = rules.key("guard", rules.review_scope(url), "bad")
        item = dict(state="verdict", url=url, head=self.commit, finding="item")
        with patch.object(sys, "stdin", ["- bad"]):
            rules.review(item)
            self.fix(self.change("clean"))
            item["head"] = self.change("bad")
            self.git("push", "-q", "origin", "HEAD:refs/heads/topic")
            os.chdir(Path(self.repo).parent)
            rules.review(item)
            self.assertIn("returned, returns 1", rules.describe(rules.get(self.db, self.rid)))

    def test_merge(self):
        self.git("checkout", "-qb", "topic")
        self.change("clean")
        self.git("checkout", "-q", "--detach", self.commit)
        self.git("merge", "-q", "--no-ff", "topic", "-m", "merge")
        self.fix(self.git("rev-parse", "HEAD"), "test_case.py")
        self.assertIn("fixed", self.listing()[0])

    def test_remote(self):
        rules.HOME = rules.HOME.resolve()
        url = "https://github.com/acme/app.git"
        self.git("remote", "add", "origin", url)
        self.rid = rules.key("guard", "acme/app", "bad")
        item = dict(state="verdict", url=url, lane="example", head=self.commit, finding="item")
        with patch.object(sys, "stdin", ["- bad"]):
            rules.review(item)
            self.fix(self.change("clean"))
            item["head"] = self.change("bad")
            rules.review(item)
            self.assertIn("cannot tell", rules.describe(rules.get(self.db, self.rid)))
            self.git("remote", "set-url", "origin", "git@github.com:acme/other.git")
            rules.review(dict(item, repo=self.repo))
            self.assertIn("returns 0", rules.describe(rules.get(self.db, self.rid)))
            self.git("remote", "set-url", "origin", "git@github.com:acme/app.git")
            os.chdir(Path(self.repo).parent)
            lane = rules.HOME / "remote/example.json"
            lane.parent.mkdir()
            lane.write_text(json.dumps(dict(repo=self.repo)), encoding="utf-8")
            rules.review(item)
            result = rules.describe(rules.get(self.db, self.rid))
            self.assertIn("returned, returns 1", result)
            self.assertNotIn("cannot tell", result)

    def test_git_outside_write(self):
        original = subprocess.check_output

        def checked(*args, **kwargs):
            if args[0][0] == "git":
                self.assertTrue(kwargs.get("timeout"))
                self.db.execute("BEGIN IMMEDIATE")
                self.db.rollback()
            return original(*args, **kwargs)

        head = self.change("bad")
        with patch.object(subprocess, "check_output", checked), patch.object(sys, "stdin", ["- bad"]):
            self.fix(self.commit)
            rules.review(dict(state="verdict", url=self.repo, head=head, finding="item"))

    def test_diverged(self):
        self.fix(self.change("clean"))
        self.git("checkout", "-q", self.commit)
        self.change("bad")
        self.scan()
        self.assertIn("cannot tell", self.listing()[0])
        self.assertIn("returns 0", self.listing()[0])

    def test_dirty(self):
        self.fix(self.commit)
        self.change("clean")
        Path("scratch").write_text("bad", encoding="utf-8")
        self.scan()
        self.assertIn("fixed", self.listing()[0])

    def test_delayed(self):
        old = self.change("bad")
        self.fix(self.change("clean"))
        self.review(old)
        self.assertIn("fixed", self.listing()[0])

    def test_unproven_report_wakes_once(self):
        old = self.change("bad")
        self.fix(self.change("clean"))
        for expected in ("observe", "retired"):
            rule = rules.get(self.db, self.rid)
            rule["state"] = "retired"
            rules.save(self.db, rule)
            self.db.commit()
            self.review(old)
            self.assertEqual(rules.get(self.db, self.rid)["state"], expected)

    def test_damaged_row_keeps_other_findings(self):
        for damage in (dict(fixes=[{}]), dict(seen=[None])):
            rule = dict(rules.get(self.db, self.rid), **damage)
            self.db.execute("UPDATE rules SET data=? WHERE id=?", (json.dumps(rule), self.rid))
            self.db.commit()
            other = "other " + str(len(str(damage)))
            with patch.object(sys, "stdin", ["- bad", "- " + other]):
                rules.review(dict(state="verdict", url=self.repo, head="second", finding="item"))
            self.assertEqual(rules.get(self.db, rules.key("guard", self.repo, other))["state"], "observe")

    def test_git_limit_and_capital_hash(self):
        fix = self.change("clean")
        self.fix(fix)
        head = self.change("bad")
        self.assertIsNone(rules.relation(fix, head, self.repo, 0))
        self.assertTrue(rules.relation(fix, head.upper(), self.repo, 5))
        with patch.object(rules, "relation") as check:
            self.review("first")
        check.assert_not_called()

    def test_nothing_to_learn(self):
        with patch.object(sys, "stdin", ["- [x] done"]), patch.object(rules, "database") as db:
            rules.review(dict(state="verdict", url=self.repo, head="second", finding="item"))
        db.assert_not_called()

    def test_factory(self):
        self.fix(self.change("clean"))
        old = dict(a=self.commit, b=self.git("rev-parse", "HEAD"))
        newer = dict(a=self.change("bad"), b=self.change("bad again"))
        for heads in (None, old, newer, newer):
            with self.subTest(heads=heads), patch.object(rules, "scope", return_value=self.repo), \
                    patch.object(sys, "stdin", ["- bad"]):
                Path("task").write_text(json.dumps(dict(plan="p", id="t", attempts=1,
                                                       reviewed_heads=heads)), encoding="utf-8")
                rules.main("finding", "task")
                self.assertIn("returns 2" if heads == newer else "fixed", self.listing()[0])
                if heads:
                    self.assertIn("cannot tell", self.listing()[0])
                    self.assertIn(self.commit, self.listing()[0])

    def test_linked(self):
        self.fix(self.commit, "test_case.py")
        self.review(self.change("bad"))
        self.assertNotIn("Next, add", self.listing()[0])
        self.git("worktree", "add", "-q", "--detach", "linked")
        linked = str(Path("linked").resolve())
        rules.notices(linked, self.db)
        rules.notices(linked, self.db)
        self.assertEqual(sys.stderr.getvalue().count("Mistake returned"), 1)

    def test_guard(self):
        fixed = self.change("fixed")
        self.fix(fixed)
        Path("diff").write_text("@@ -0 +1 @@\n+bad\n", encoding="utf-8")
        with patch.dict(os.environ, OSRC_GUARD_DIFF="diff"):
            self.git("checkout", "-q", self.commit)
            self.assertEqual(rules.guard({self.repo}), 1)
            self.assertIn("fixed", self.listing()[0])
            self.git("checkout", "-q", fixed)
            self.assertEqual(rules.guard({self.repo}), 1)
            self.assertIn("fixed", self.listing()[0])
            sha = self.change("bad")
            for _ in range(2):
                self.assertEqual(rules.guard({self.repo}), 1)
            self.review(sha)
            self.assertIn("returns 1", self.listing()[0])


if __name__ == "__main__":
    unittest.main()
