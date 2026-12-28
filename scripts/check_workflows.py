#!/usr/bin/env python3
"""Fail if a workflow uses a trigger that gives fork PRs the base repo's token.

usage: check_workflows.py [workflow-dir]
"""
import pathlib
import re
import sys

ELEVATED = re.compile(r"\b(pull_request_target|workflow_run)\b")


def findings(text):
    """Line numbers and names of elevated triggers, ignoring comments."""
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        code = re.sub(r"(^|\s)#.*$", "", line)
        out += [(number, name) for name in ELEVATED.findall(code)]
    return out


def main(argv):
    root = pathlib.Path(argv[1]) if len(argv) > 1 else pathlib.Path(__file__).parent.parent / ".github/workflows"
    files = sorted(p for p in root.glob("*") if p.suffix in (".yml", ".yaml"))
    if not files:
        print(f"workflows: no workflow files in {root}", file=sys.stderr)
        return 2
    bad = [(p, n, t) for p in files for n, t in findings(p.read_text(encoding="utf-8"))]
    for path, number, trigger in bad:
        print(f"{path}:{number}: {trigger} runs with the base repo's token on fork PRs; use pull_request", file=sys.stderr)
    if not bad:
        print(f"workflows: OK ({len(files)} checked)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
