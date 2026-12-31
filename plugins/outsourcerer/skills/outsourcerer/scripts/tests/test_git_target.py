"""Move a checked-out branch in repositories with less common Git settings."""
import importlib.util
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

SOURCE = pathlib.Path(__file__).resolve().parent.parent / "lib" / "git_target.py"
spec = importlib.util.spec_from_file_location("git_target", SOURCE)
target = importlib.util.module_from_spec(spec)
spec.loader.exec_module(target)


class GitTarget(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="osrc-git-target-")
        self.addCleanup(scratch.cleanup)
        self.root = pathlib.Path(scratch.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        (self.root / "hooks").mkdir()
        self.git("init", "-q")
        self.git("symbolic-ref", "HEAD", "refs/heads/main")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "test")
        for folder in ("a", "b"):
            (self.repo / folder).mkdir()
            (self.repo / folder / "1").write_text("1\n")
        self.old = self.commit("one")
        self.git("checkout", "-qb", "work")
        for name in ("a/new", "b/new", "b/1"):
            (self.repo / name).write_text("changed\n")
        self.new = self.commit("two")
        self.git("checkout", "-q", "main")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, message):
        self.git("add", ".")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def advance(self):
        checkout = target.checkout(str(self.repo), "refs/heads/main")
        self.assertTrue(checkout)
        target.advance(str(self.repo), "refs/heads/main", checkout, self.old, self.new,
                       str(self.root / "hooks"), "test")
        self.assertEqual(self.git("rev-parse", "main"), self.new)
        # Fails if the index is unreadable, and lists anything that no longer matches.
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_split_index_switched_on(self):
        self.git("config", "core.splitIndex", "true")
        self.advance()

    def test_index_already_split(self):
        self.git("update-index", "--split-index")
        self.advance()

    def test_sparse_checkout_stays_sparse(self):
        try:
            self.git("sparse-checkout", "set", "--cone", "a")
        except subprocess.CalledProcessError:
            self.skipTest("this Git has no cone mode")
        self.advance()
        self.assertTrue((self.repo / "a/new").exists())
        self.assertFalse((self.repo / "b/new").exists())

    def test_git_without_nul_separated_worktree_list(self):
        real = target.git

        def older(root, *args):
            if args[:2] == ("worktree", "list") and "-z" in args:
                raise ValueError("error: unknown switch `z'")
            return real(root, *args)
        with mock.patch.object(target, "git", older):
            self.advance()

    def test_other_list_failures_still_stop(self):
        with mock.patch.object(target, "git", side_effect=ValueError("cannot read")):
            with self.assertRaisesRegex(ValueError, "cannot read"):
                target.checkout(str(self.repo), "refs/heads/main")


if __name__ == "__main__":
    unittest.main()
