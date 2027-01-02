#!/usr/bin/env python3
"""Tests for check_workflows.py, check_cla.py, check_public_tree.py and check_shell.py. No network."""
import contextlib
import io
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import check_cla
import check_public_tree
import check_shell
import check_workflows


class Workflows(unittest.TestCase):
    def test_elevated_triggers_are_found_in_every_spelling(self):
        for text in (
            "on:\n  pull_request_target:\n",
            "on: [push, pull_request_target]\n",
            "on: pull_request_target # why\n",
            "on:\n  workflow_run:\n",
        ):
            self.assertEqual(len(check_workflows.findings(text)), 1, text)

    def test_plain_triggers_and_comments_pass(self):
        text = "# not pull_request_target\non:\n  pull_request:\n  issue_comment:\n"
        self.assertEqual(check_workflows.findings(text), [])


class Cla(unittest.TestCase):
    signatures = {"signedContributors": [{"id": 7, "name": "signed"}]}

    def names(self, *authors):
        return check_cla.unsigned([{"sha": "abcdef0123", "author": a} for a in authors], self.signatures)

    def test_signed_and_allowed_authors_pass(self):
        self.assertEqual(self.names({"id": 7, "login": "signed"}, {"id": 1, "login": "alexgreensh"}), [])

    def test_a_second_unsigned_author_is_named(self):
        self.assertEqual(self.names({"id": 7, "login": "signed"}, {"id": 8, "login": "new"}), ["new"])

    def test_a_signature_belongs_to_the_account_not_the_name(self):
        self.assertEqual(self.names({"id": 9, "login": "signed"}), ["signed"])

    def test_an_author_github_cannot_name_is_unsigned(self):
        self.assertEqual(self.names(None), ["unknown author of abcdef01"])



class Shell(unittest.TestCase):
    def run_on(self, name, text):
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stderr(io.StringIO()) as err, \
                contextlib.redirect_stdout(io.StringIO()):
            path = pathlib.Path(folder, name)
            path.write_text(text, encoding="utf-8")
            return check_shell.main(["", str(path)]), err.getvalue()

    @unittest.skipUnless(shutil.which("shellcheck"), "needs shellcheck")
    def test_a_broken_script_fails_and_a_good_one_passes(self):
        for name, text in (
            ("open.sh", "if true; then\n  echo hi\n"),
            ("space.sh", "#!/bin/sh\nif [ -n hi]; then echo; fi\n"),
            ("noext", "#!/usr/bin/env bash\ncase x in\n"),
        ):
            code, err = self.run_on(name, text)
            self.assertEqual(code, 1, name)
            self.assertIn(name, err)
        self.assertEqual(self.run_on("good.sh", "#!/usr/bin/env bash\necho hi\n"), (0, ""))

    def test_every_tracked_shell_script_is_found_whatever_its_name(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            for name, text in (("a.sh", "x\n"), ("lib.bash", "x\n"), ("noext", "#!/bin/sh\n"),
                               ("run.command", "#!/usr/bin/env bash\n"), ("b.py", "#!/usr/bin/env python3\n")):
                (root / name).write_text(text, encoding="utf-8")
            subprocess.run(["git", "init", "-q", folder], check=True)
            subprocess.run(["git", "-C", folder, "add", "."], check=True)
            with mock.patch.object(check_shell, "ROOT", root):
                found = [pathlib.Path(f).name for _, files in check_shell.batches(check_shell.tracked()) for f in files]
        self.assertEqual(sorted(found), ["a.sh", "lib.bash", "noext", "run.command"])

    def test_a_missing_tool_or_nothing_to_check_fails(self):
        with mock.patch.object(check_shell.shutil, "which", return_value=None):
            self.assertEqual(self.run_on("good.sh", "echo hi\n")[0], 2)
        with mock.patch.object(check_shell.shutil, "which", return_value="shellcheck"):
            self.assertEqual(self.run_on("notes", "plain words\n")[0], 2)


class PublicTree(unittest.TestCase):
    def test_working_notes_are_found_wherever_they_sit(self):
        for path in (
            "research/swarm.md",
            "ideas/plan.md",
            "HANDOVER.md",
            "docs/new-study.md",
            "docs/research/swarm.md",
            "plugins/outsourcerer/research/swarm.md",
            "plugins/outsourcerer/briefs-1231/fix.md",
            "scripts/RESEARCH-swarms.md",
            "private/tests/handover.md",
            "docs/tests/brief.md",
            "plugins/outsourcerer/research/tests/findings.md",
        ):
            self.assertEqual(len(check_public_tree.findings([path])), 1, path)

    def test_product_files_pass(self):
        paths = [
            "README.md",
            "docs/STATE-MACHINES.md",
            "readme-assets/hero.png",
            "plugins/outsourcerer/CHANGELOG.md",
            "plugins/outsourcerer/skills/outsourcerer/references/hub.md",
            "plugins/outsourcerer/skills/outsourcerer/scripts/lib/findings.py",
            "plugins/outsourcerer/skills/outsourcerer/scripts/lib/handover.sh",
            "plugins/outsourcerer/skills/outsourcerer/scripts/tests/fixtures/guards/slop/NOTES.md",
        ]
        self.assertEqual(check_public_tree.findings(paths), [])

    def test_author_names_and_home_paths(self):
        home = "/Users/" + "alex"
        for line in ("Ask Al" + "ex first", home + "/Library", home + "greenshpun/x", "/home/" + "alex/x"):
            self.assertTrue(check_public_tree.AUTHOR.search(line), line)
        for line in ("Alex Greenshpun", "/Users/sam/Library", "https://alexgreenshpun.com"):
            self.assertFalse(check_public_tree.AUTHOR.search(line), line)


if __name__ == "__main__":
    unittest.main()
