#!/usr/bin/env python3
"""Has everyone who wrote a commit in this PR signed the CLA? Run it before merging.

usage: check_cla.py <pr-number> [owner/repo]     exit 0 signed, 1 not signed, 2 could not check
"""
import base64
import json
import subprocess
import sys

REPO = "alexgreensh/outsourcerer"
ALLOWED = {"alexgreensh", "dependabot[bot]"}


def unsigned(commits, signatures):
    """Names of commit authors without a signature. An author GitHub cannot name counts as unsigned."""
    signed = {entry["id"] for entry in signatures["signedContributors"]}
    missing = set()
    for commit in commits:
        author = commit.get("author") or {}
        if author.get("login") in ALLOWED or (author.get("id") is not None and author["id"] in signed):
            continue
        missing.add(author.get("login") or "unknown author of " + commit["sha"][:8])
    return sorted(missing)


def gh(*args):
    return subprocess.run(["gh", "api", *args], check=True, capture_output=True, text=True, timeout=60).stdout


def main(argv):
    if len(argv) not in (2, 3) or not argv[1].isdigit():
        print(__doc__, file=sys.stderr)
        return 2
    repo = argv[2] if len(argv) == 3 else REPO
    try:
        pages = json.loads(gh("--paginate", "--slurp", f"repos/{repo}/pulls/{argv[1]}/commits?per_page=100"))
        commits = [commit for page in pages for commit in page]
        total = json.loads(gh(f"repos/{repo}/pulls/{argv[1]}"))["commits"]
        stored = json.loads(gh(f"repos/{repo}/contents/signatures/cla.json?ref=cla-signatures"))["content"]
        signatures = json.loads(base64.b64decode(stored))
        if not commits or len(commits) != total:
            raise ValueError(f"read {len(commits)} of {total} commits")
        missing = unsigned(commits, signatures)
    except (subprocess.SubprocessError, OSError, ValueError, KeyError) as error:
        print(f"cla: could not check PR {argv[1]}: {getattr(error, 'stderr', None) or error}", file=sys.stderr)
        return 2
    if missing:
        print(f"cla: PR {argv[1]} is NOT signed by: {', '.join(missing)}", file=sys.stderr)
        return 1
    print(f"cla: PR {argv[1]} is signed by every author ({len(commits)} commits)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
