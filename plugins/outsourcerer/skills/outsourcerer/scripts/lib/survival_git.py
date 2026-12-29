"""Read committed objects only. Paths, messages and lines never leave this process."""
from collections import Counter
from dataclasses import dataclass
import os
import re
import subprocess
import time


class Unavailable(Exception):
    pass


class Unmeasurable(Unavailable):
    """This one file has no lines to compare. The rest of the landing still counts."""


def clean_env():
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1",
               GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    return env


def identity(path):
    """The shared Git folder. A landing must outlive the worktree it was made from."""
    path = os.path.realpath(path)
    if os.path.isfile(os.path.join(path, "HEAD")) and os.path.isdir(os.path.join(path, "objects")):
        return path
    try:
        found = subprocess.run(["git", "rev-parse", "--git-common-dir"], cwd=path, env=clean_env(), timeout=5,
                               stdin=subprocess.DEVNULL, capture_output=True, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return path
    return os.path.realpath(os.path.join(path, os.fsdecode(found.rstrip(b"\r\n"))))


@dataclass
class File:
    original: Counter
    added: Counter
    present: Counter
    followed: Counter
    compact: bytes

    def update(self, lines, compact, planned):
        # Rewrapping a whole file changes line boundaries but preserves its text.
        if compact != self.compact:
            remaining = self.added & (lines - self.original)
            if planned:
                self.followed += self.present - remaining
            self.present = remaining
        self.compact = compact


class History:
    def __init__(self, repo, deadline):
        self.repo = identity(repo)
        self.deadline = deadline
        self.env = clean_env()
        if self.git("rev-parse", "--is-shallow-repository").strip() != b"false":
            raise Unavailable

    def git(self, *args):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise Unavailable
        return subprocess.run(["git", "--git-dir=" + self.repo, "--no-pager", "-c", "core.fsmonitor=false",
                               "-c", "log.showSignature=false", *args], cwd=self.repo,
                              env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, check=True, timeout=remaining).stdout

    def verify(self, branch, sha):
        ref = "refs/heads/" + branch
        self.git("check-ref-format", ref)
        tip = self.git("rev-parse", "--verify", ref + "^{commit}").decode().strip()
        self.git("merge-base", "--is-ancestor", sha, tip)
        return tip

    def reverted(self, sha, tip):
        # Git's own footer, including the two-line variant for a reverted merge.
        messages = self.git("log", "--topo-order", "--format=%H%n%B%x00", "--grep=^This reverts commit ",
                            sha + ".." + tip, "--")
        undone = set()
        # Newest first, so a revert that was itself reverted never counts.
        for entry in messages.split(b"\0"):
            commit, _, body = entry.lstrip().partition(b"\n")
            if commit not in undone:
                undone.update(re.findall(rb"(?m)^This reverts commit ([0-9a-f]{40,64})(?:\.|, reversing\b|[ \t]*$)", body))
        return sha.encode() in undone

    def changes(self, before, after):
        fields = iter(self.git("diff-tree", "-r", "--raw", "-z", "--no-commit-id",
                               "--no-abbrev", "-M", "--no-ext-diff", "--no-textconv",
                               before, after, "--").split(b"\0"))
        result = {}
        for header in fields:
            if not header:
                break
            old_mode, mode, old, new, action = header.split()
            path = next(fields)
            dst = next(fields) if action.startswith(b"R") else path
            result[path] = (dst, old.decode(), new.decode(), old_mode[1:], mode)
        return result

    def lines(self, oid, mode):
        if mode == b"000000":
            return Counter(), b""
        if not mode.startswith(b"100") or int(self.git("cat-file", "-s", oid)) > 2_000_000:
            raise Unmeasurable
        data = self.git("cat-file", "blob", oid)
        if b"\0" in data:
            raise Unmeasurable
        lines = [b"".join(s.split()) for s in data.split(b"\n")]
        return Counter(line for line in lines if line), b"".join(lines)

    def additions(self, base, sha):
        tracked = {}
        for dst, old, new, old_mode, mode in self.changes(base, sha).values():
            if mode == b"000000" or old == new:
                continue
            try:
                original, before = self.lines(old, old_mode)
                landed, compact = self.lines(new, mode)
            except Unmeasurable:
                continue
            added = landed - original
            if added and compact != before:
                tracked[dst] = File(original, added, added, Counter(), compact)
        if not tracked:
            raise Unavailable
        return tracked

    def advance(self, tracked, start, end, planned):
        changes = self.changes(start, end)
        # A rename followed by edits can fall below Git's similarity cutoff. Split the
        # range to recover intermediate names, without a per-commit walk on normal reads.
        if any(p in changes and changes[p][-1] == b"000000" for p in tracked):
            chain = self.git("rev-list", "--first-parent", "--reverse", start+".."+end).splitlines()
            if len(chain) > 1:
                middle = chain[(len(chain) - 1) // 2].decode()
                self.git("merge-base", "--is-ancestor", start, middle)
                self.advance(tracked, start, middle, planned)
                self.advance(tracked, middle, end, planned)
                return
        moved = {}
        for path, file in tracked.items():
            if path not in changes:
                continue
            dst, old, new, _, mode = changes[path]
            if old != new:
                file.update(*self.lines(new, mode), planned)
            moved[path] = (dst, file)
        for path in moved:
            del tracked[path]
        tracked.update(moved.values())

    def counts(self, record, tip, siblings):
        sha = record["sha"]
        base = record.get("before") or sha + "^1"
        self.git("merge-base", "--is-ancestor", base, sha)
        tracked = self.additions(base, sha)
        start = sha
        if siblings:
            chain = self.git("rev-list", "--reverse", "--first-parent", sha+".."+tip).decode().split()
            for step in chain:
                if step in siblings:
                    parent = siblings[step] or self.git("rev-parse", step+"^1").decode().strip()
                    self.git("merge-base", "--is-ancestor", start, parent)
                    self.git("merge-base", "--is-ancestor", parent, step)
                    if parent != start:
                        self.advance(tracked, start, parent, False)
                    self.advance(tracked, parent, step, True)
                    start = step
        if start != tip:
            self.advance(tracked, start, tip, False)
        total = kept = planned = 0
        for file in tracked.values():
            total += sum(file.added.values())
            kept += sum(file.present.values())
            planned += sum(((file.added - file.present) & file.followed).values())
        return total, kept, planned
