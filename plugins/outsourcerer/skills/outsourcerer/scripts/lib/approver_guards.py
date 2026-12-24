"""Path guards for approver_classify.py: shell wildcards, and files that something else runs later
(git hooks, CI workflows, agent settings). Each check returns a reason to hold, or ""."""
from __future__ import annotations

import functools
import os
import re
import subprocess
import sys

WILDCARDS = "*?["
HOOK_DIRS = {".husky", ".githooks", ".git-hooks"}
# Holding these two folders themselves stops a whole-folder copy or move from bringing in a guarded file.
PARENT_DIRS = {".claude", ".github"}
FOLD = sys.platform == "darwin"   # macOS file systems are case-insensitive by default


class Hold(Exception):
    """The action waits for a person; the message says why."""


def _parts(path: str) -> list[str]:
    path = os.path.normpath(path)
    return [p for p in (path.lower() if FOLD else path).split(os.sep) if p not in ("", ".")]


def _within(path: str, folder: str) -> bool:
    a, b = _parts(path), _parts(folder)
    return a[:len(b)] == b


def expands(word: str) -> bool:
    """True when a word (quoted characters already masked) has a wildcard the shell may expand into
    other words. A lone "[" is the test command; `--flag=*.py` can only become more `--flag=` words."""
    return word != "[" and any(c in word for c in WILDCARDS) and not re.match(r"--[a-z][a-z-]*=", word)


@functools.lru_cache(maxsize=None)
def hooks_path(root: str) -> str:
    """The folder git runs hooks from when core.hooksPath is set, else ""."""
    try:
        r = subprocess.run(["git", "-C", root, "config", "--path", "--get", "core.hooksPath"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    except OSError:
        return ""   # no git, so no git hooks
    value = os.fsdecode(r.stdout).rstrip("\n")
    return os.path.realpath(os.path.join(root, value)) if value else ""


def _runs_later(parts: list[str]) -> str:
    for i, p in enumerate(parts):
        nxt = parts[i + 1] if i + 1 < len(parts) else ""
        if p in HOOK_DIRS:
            return "git hooks"
        if p == ".claude" and (nxt == "hooks" or re.fullmatch(r"settings.*\.json", nxt)):
            return "Claude settings or hooks"
        if p == ".github" and nxt == "workflows":
            return "CI workflows"
    if parts and parts[-1] in PARENT_DIRS:
        return "the whole %s folder" % parts[-1]
    return ""


def runs_later(tok: str, real: str, root: str) -> str:
    """Why a write to this path is guarded, or "". Both the path as typed and the path it resolves to
    are judged, so a link in either direction does not hide a guarded file."""
    why = _runs_later(_parts(tok)) or _runs_later(_parts(os.path.relpath(real, root)))
    if why:
        return why
    try:
        hooks = hooks_path(root)
    except subprocess.TimeoutExpired:
        return "unknown (git did not answer where its hooks are)"
    return "git hooks (core.hooksPath)" if hooks and _within(real, hooks) else ""


def cd_guard(tok: str, real: str, root: str) -> str:
    """Why `cd` to this folder holds, or "". Later commands are judged from the worktree root, so a
    folder from which a short relative path reaches a guarded file would hide that file."""
    if not _within(real, root):
        return "outside the worktree"
    if _parts(real) == _parts(root):
        return ""
    if ".git" in _parts(os.path.relpath(real, root)):
        return "inside .git"
    why = runs_later(tok, real, root)
    if why:
        return "guarded: " + why
    hooks = hooks_path(root)
    return "holds the git hooks folder" if hooks and _within(hooks, real) else ""
