#!/usr/bin/env python3
"""Tests for check_workflows.py and check_cla.py. No network."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import check_cla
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


if __name__ == "__main__":
    unittest.main()
