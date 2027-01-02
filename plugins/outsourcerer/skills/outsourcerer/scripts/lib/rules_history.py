"""Local Git evidence for guard fixes and returns."""
import os
from pathlib import Path
import re
import subprocess
import time


def git(*args, failure="", timeout=5, raw=False):
    try:
        output = subprocess.check_output(
            ["git", "--no-replace-objects", *args], timeout=timeout, stderr=subprocess.DEVNULL,
            env=dict(os.environ, GIT_NO_LAZY_FETCH="1"))
        return output if raw else output.decode("utf-8", "replace").rstrip("\n")
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return failure


def sources(rule):
    # Older factory reviews stored a comma-separated set of heads.
    for value in [rule["source"], rule.get("second", ""), *rule.get("other_sources", []),
                  *rule.get("seen", [])]:
        yield from value.split(",")


def check_commit(rule, sha):
    for old in set(sources(rule)):
        if re.fullmatch("[a-fA-F0-9]{7,64}", old):
            if sha == old or git("merge-base", sha, old) == sha:
                raise ValueError("choose a fix after the mistake was seen")


def changed_test(sha, check):
    path = Path(check)
    if (path.is_absolute() or ".." in path.parts or not check.isprintable()
            or not re.search(r"(^|[/_.-])(tests?|specs?)([/_.-]|$)|(?:Test|Spec)\.", check)
            or path.suffix.lower() in ("", ".md", ".txt", ".rst")):
        return False
    entry = git("diff-tree", "--root", "--diff-merges=first-parent", "--no-commit-id", "--no-renames", "-r",
                "--raw", "-z", sha, "--", ":(top,literal)" + check)
    return bool(re.fullmatch(r":[0-7]{6} 100(?:644|755) [a-f0-9]+ [a-f0-9]+ [AMT]\0"
                             + re.escape(check) + r"\0", entry))


def relation(fix, head, repo, timeout):
    head = head.lower()
    if repo and timeout > 0 and fix != head and re.fullmatch("[0-9a-f]{40}|[0-9a-f]{64}", head):
        if git("-C", repo, "merge-base", fix, head, timeout=timeout) == fix:
            return True
    return None


def squeeze(line):
    """Indentation and line endings are not a new mistake."""
    return b"".join(line.split())


def blamed(output):
    """Yield commit and text for each line. Lines older than the range have no commit."""
    sha, boundary = None, False
    for line in output.split(b"\n"):
        if line.startswith(b"\t"):
            yield (None if boundary else sha), line[1:]
            sha, boundary = None, False
        elif sha is None:
            sha = line.split(b" ", 1)[0].decode("ascii", "replace")
        elif line == b"boundary":
            boundary = True


def committed_hits(found):
    """Name the commits that own matching lines at HEAD, before the database lock.

    A return needs a surviving line, in the checked range, from a non-merge commit after
    the fix, and more copies of that line than the fix itself had. Anything short of that
    is reported as uncertain. One rule's missing history never hides another rule's proof.
    """
    if not found:
        return {}
    deadline = time.monotonic() + 5

    def run(*args):
        remaining = deadline - time.monotonic()
        if remaining > 0:
            return git(*args, timeout=remaining, failure=None, raw=True)

    revision = run("rev-parse", "--verify", "HEAD")
    head = revision.decode("ascii").strip() if revision else "HEAD"
    changes = {r["id"]: ([head], None) if r.get("fixes") else ([head] if revision else [], True)
               for r in found}
    fixed = [r for r in found if r.get("fixes")]
    base = os.getenv("OSRC_GUARD_BASE")
    root = run("rev-parse", "--show-toplevel") if fixed and base and revision else None
    if not root:
        return changes
    top = ("-C", os.fsdecode(root.rstrip(b"\n")), "--literal-pathspecs", "-c", "blame.ignoreRevsFile=")
    names = run(*top, "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff",
                "--end-of-options", base, head, "--")
    values = [part for r in fixed for part in ("-e", r["value"])]
    matches = run(*top, "grep", "-l", "-z", "-a", "-F", "--no-color", *values, head)
    if not names or not matches:
        return changes
    prefix = head.encode("ascii") + b":"
    paths = set(names.split(b"\0")) & {m[len(prefix):] for m in matches.split(b"\0")} - {b""}
    owned, copies = set(), {}
    for path in sorted(paths):
        output = run(*top, "blame", "-w", "--line-porcelain", "--no-textconv",
                     base + ".." + head, "--", os.fsdecode(path))
        for sha, line in blamed(output or b""):
            text = line.decode("utf-8", "replace")
            if any(r["value"] in text for r in fixed):
                spot = (path, squeeze(line))
                copies[spot] = copies.get(spot, 0) + 1
                if sha:
                    owned.add((sha, path, line))
    if not owned:
        return changes
    plain = run("rev-list", "--no-walk", "--no-merges", *sorted({key[0] for key in owned}), "--")
    plain = set((plain or b"").decode("ascii").split())
    after, before = {}, {}

    def follows(fix, sha):
        if (fix, sha) not in after:
            after[fix, sha] = sha != fix and run("merge-base", fix, sha) == fix.encode("ascii") + b"\n"
        return after[fix, sha]

    def grew(fix, path, line):
        if (fix, path) not in before:
            entry = run(*top, "ls-tree", "-z", fix, "--", os.fsdecode(path))
            if entry is not None and not entry.startswith(b"100"):
                text = b""
            else:
                text = entry and run("cat-file", "blob", fix + ":" + os.fsdecode(path))
            before[fix, path] = None if text is None else [squeeze(row) for row in text.split(b"\n")]
        old, same = before[fix, path], squeeze(line)
        return old is not None and copies[path, same] > old.count(same)

    for r in fixed:
        fix = r["fixes"][-1]["commit"]
        ids = {sha for sha, path, line in owned
               if sha in plain and r["value"] in line.decode("utf-8", "replace")
               and follows(fix, sha) and grew(fix, path, line)}
        if ids:
            changes[r["id"]] = (sorted(ids), True, head)
    return changes
