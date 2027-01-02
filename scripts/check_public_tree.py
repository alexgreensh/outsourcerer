#!/usr/bin/env python3
"""Working notes stay out of this repository.

Research, briefs, handovers and session notes belong in a private project folder. This check reads
the tracked paths and fails on a new top-level folder, a new page in docs/, or a file named like a
working note. The plugin's own tests are exempt. Docs speak to "you", so the author's first name alone
(outside the credit line) also fails.

Usage: python3 scripts/check_public_tree.py
Exit 1 on a finding, 2 when git cannot list the files. Stdlib only.
"""
import re
import subprocess
import sys

TOP = {
    ".claude-plugin", ".cursor-plugin", ".github", ".outsourcerer", "docs", "plugins", "readme-assets", "scripts",
    ".file-size-allow", ".forensicsignore", ".gitattributes", ".gitignore", "CONTRIBUTING.md",
    "LICENSE", "LICENSE-SMALL-BUSINESS.md", "README.md", "SECURITY.md",
}
DOCS = {"STATE-MACHINES.md", "lane-contract-design.md", "lane-contract-inventory.md",
        "lane-contribution-checklist.md", "what-it-does.md",
        "models/supervise_stop.cfg", "models/supervise_stop.tla"}
ASSETS = (".png", ".gif", ".jpg", ".jpeg", ".svg", ".webp", ".mp4")
NOTE_DIR = re.compile(r"^(research|briefs?|sessions?|handovers?|reviews?|notes)([-_.].*)?$", re.I)
NOTE_FILE = re.compile(r"^(research|briefs?|handover|findings?|recheck|session-notes|corrections)([-_. ].*)?\.(md|txt)$", re.I)
PLUGIN = "plugins/outsourcerer/skills/outsourcerer/scripts/"
FIXTURES = (PLUGIN + "tests/", PLUGIN + "lib/bench-routing/")


def findings(paths):
    out = []
    for path in paths:
        parts = path.split("/")
        if path.startswith(FIXTURES):
            continue
        if parts[0] not in TOP:
            out.append(f"{path}: not a known top-level path")
        elif any(NOTE_DIR.match(p) for p in parts[:-1]) or NOTE_FILE.match(parts[-1]):
            out.append(f"{path}: named like a working note")
        elif parts[0] == "docs" and not path.lower().endswith(ASSETS) and "/".join(parts[1:]) not in DOCS:
            out.append(f"{path}: not a known page in docs/")
    return out


AUTHOR = re.compile(r"\bAlex\b(?! Greenshpun)|(?:/Users|/home)/alex", re.ASCII)


def names(paths):
    out = []
    for path in paths:
        if path.endswith((".md", ".sh", ".py", ".js", ".html", ".css", ".json", ".yml")) and not path.startswith(PLUGIN + "tests/fixtures/"):
            with open(path, encoding="utf-8", errors="replace") as handle:
                out += [f"{path}:{n}: names the author, write \"you\" or a neutral home path" for n, line in enumerate(handle, 1)
                        if AUTHOR.search(line) and path != "scripts/check_public_tree.py"]
    return out


def main():
    got = subprocess.run(["git", "ls-files", "-z"], capture_output=True)
    paths = [p for p in got.stdout.decode("utf-8", "replace").split("\0") if p]
    if got.returncode or not paths:
        print("check_public_tree: git listed no files", file=sys.stderr)
        return 2
    bad = findings(paths) + names(paths)
    for line in bad:
        print("FAIL " + line)
    if bad:
        print("Keep working notes in a private folder. A page meant for users is added to the lists in "
              "scripts/check_public_tree.py.")
        return 1
    print(f"ok: {len(paths)} tracked files, no working notes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
