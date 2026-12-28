"""Find marked folders only within the existing manifest, claims and approved roots."""
from collections import deque
import json
import os
from pathlib import Path
import re
import stat
import time

import disk_sweep as claims
from disk_space import ERRORS, read_bytes

SIGNATURE = b"Signature: 8a477f597d28d172789f06886806bc55"
PROTECTED = {
    ".git", ".venv", "venv", "node_modules", "store", "state", ".ssh", ".aws",
    ".claude", ".codex", ".agent", ".agents", ".cursor", ".gemini", ".local",
    "history", "histories", "chat", "chats", "chat-history", "sessions", "memory",
    "memories", "backups", "backup", ".do-not-delete", ".npmrc", ".netrc", ".gitmodules",
}


def protected(name):
    name = name.casefold()
    return (name in PROTECTED or name.startswith(".env")
            or any(part in name for part in ("devin", "total-recall", "total_recall",
                                             "total recall", "totalrecall", "restic",
                                             "chat_histor", "chat-histor", "chathistor",
                                             "chat histor", "backup-cache", "backup_cache")))


def metadata(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def absolute(name):
    if not isinstance(name, str) or not name or any(ord(c) < 32 for c in name):
        raise ValueError("invalid folder name")
    path = Path(name)
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError("expected an absolute path")
    return path


def local_path(name, *, missing_ok=False):
    if not name or ".." in Path(name).parts:
        raise ValueError("expected a folder path without '..'")
    raw = absolute(str(Path(name).absolute()))
    if missing_ok:
        return raw  # Match the original spelling even after removal or replacement.
    path = raw.resolve(strict=True)
    if raw != path:
        raise ValueError("use the physical folder path, without links")
    return path


def protect_path(home, path):
    for root in (Path.home().resolve(), home):
        if root == path or path in root.parents:
            raise ValueError("protected home or ancestor")
    parts = path.relative_to(home).parts if home in path.parents else path.parts
    if any(protected(part) for part in parts):
        raise ValueError("protected path")
    if path.resolve(strict=True) != path:
        raise ValueError("linked path")
    for parent in (path, *path.parents):
        if metadata(parent / ".DO-NOT-DELETE"):
            raise ValueError("protected by .DO-NOT-DELETE")
    return claims.folder(path)


def watch_records(stream):
    roots = {}
    for line in stream:
        claims.remaining()
        row = json.loads(line)
        path = absolute(row["path"])
        if row.get("unwatch") is True:
            roots.pop(path, None)
        else:
            roots[path] = row.get("identity")
    return roots


def watch(home, path, *, unwatch=False):
    if unwatch:
        record = dict(path=str(path), unwatch=True)
    else:
        if home in path.parents:
            raise ValueError("cannot watch inside the state home")
        record = dict(path=str(path), identity=protect_path(home, path))
    with claims.locked(claims.private(home / "disk-claims") / "watch") as stream:
        latest = watch_records(stream)
        if unwatch and path not in latest:
            raise ValueError("no watch for this exact path")
        if unwatch or latest.get(path) != record["identity"]:
            claims.append(stream, record)
    return record


class Problems:
    def __init__(self):
        self.warnings = []
        self.gone_watched = []
        self.roots = {}
        self.journals = {}
        self.manifest = {}
        self.global_hold = None

    def hold_all(self, reason):
        self.warnings.append(reason)
        self.global_hold = self.global_hold or reason

    def hold_root(self, path, error):
        reason = f"watch {path}: {error}, verify and run disk watch or disk unwatch on this root"
        self.warnings.append(reason)
        self.roots[str(path).casefold()] = reason

    def check_root(self, path):
        if not self.roots:
            return
        for parent in (path, *path.parents):
            reason = self.roots.get(str(parent).casefold())
            if reason:
                raise ValueError(reason)

    def check_record(self, path):
        # A damaged journal still has a path-derived name, even with no readable rows.
        if self.journals:
            reason = self.journals.get(claims.journal_name(path))
            if reason:
                raise ValueError(reason)
        if path in self.manifest:
            raise ValueError(self.manifest[path])
        # Worktrees are the only manifest entries allowed outside protected state.
        if None in self.manifest and path.parent.parts[-2:] == (".outsourcerer", "worktrees"):
            raise ValueError(self.manifest[None])


def watched(home, problems):
    file = home / "disk-claims" / "watch"
    if not metadata(file):
        return {}
    with claims.locked(file, False) as stream:
        roots = watch_records(stream)
    valid = {}
    for path, identity in roots.items():
        claims.remaining()
        try:
            if metadata(path) is None:
                problems.gone_watched.append(str(path))
                continue
            if home in path.parents or protect_path(home, path) != identity:
                raise ValueError("watched root changed")
            valid[path] = identity
        except ERRORS as exc:
            problems.hold_root(path, exc)
    return valid


class Protection:
    """Index both directions so a long keep list need not be walked per folder."""
    def __init__(self):
        self.paths = set()
        self.parents = set()

    def add(self, path):
        self.paths.add(str(path).casefold())
        self.parents.update(str(p).casefold() for p in path.parents)

    def overlaps(self, path):
        return (str(path).casefold() in self.parents or
                any(str(p).casefold() in self.paths for p in (path, *path.parents)))


def keep_list():
    file = Path.home() / ".claude" / "state" / "leftovers-keep.txt"
    keep, gone = Protection(), []
    if not metadata(file):
        return keep, gone
    for number, raw in enumerate(read_bytes(file).decode().splitlines(), 1):
        claims.remaining()
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        # Keep spaces in names. Never expand variables, globs or shell syntax.
        name = re.split(r"\t| +(?:#|\||--?|[\u2013\u2014]) +", line, maxsplit=1)[0].strip()
        if name.startswith("~/"):
            name = str(Path.home() / name[2:])
        try:
            path = absolute(name)
        except ValueError:
            raise ValueError(f"unrecognized keep entry on line {number}") from None
        keep.add(path)
        keep.add(path.resolve())
        if line != name and Path(line).is_absolute():
            keep.add(Path(line))  # A separator could also be part of the name.
        if not metadata(path):
            gone.append(str(path))
    return keep, gone


def identify(path):
    git = metadata(path / ".git")
    if git:
        if stat.S_ISDIR(git.st_mode):
            return "checkout", "main checkout"
        if stat.S_ISREG(git.st_mode) and read_bytes(path / ".git", 8192).startswith(b"gitdir: "):
            return "worktree", "Git worktree"
        raise ValueError("cannot verify .git")
    if metadata(path / "HEAD") and metadata(path / "objects") and metadata(path / "refs"):
        return "checkout", "bare repository"
    tag = path / "CACHEDIR.TAG"
    if metadata(tag):
        if not stat.S_ISREG(tag.lstat().st_mode):
            raise ValueError("unsafe cache marker")
        with tag.open("rb") as stream:
            if stream.read(len(SIGNATURE)) == SIGNATURE:
                return "build", "CACHEDIR.TAG"
    cargo = path / ".rustc_info.json"
    if metadata(cargo):
        if not stat.S_ISREG(cargo.lstat().st_mode):
            raise ValueError("unsafe Cargo marker")
        with cargo.open("rb") as stream:
            stream.read(1)
        for name in ("debug", "release", "bench", "test"):
            info = metadata(path / name)
            if info and stat.S_ISDIR(info.st_mode):
                return "build", "Cargo marker and " + name
    return None, "no verified build marker"


def recorded(home, found, problems):
    manifest = home / "created.jsonl"
    try:
        lines = read_bytes(manifest).splitlines() if metadata(manifest) else []
    except ERRORS as exc:
        reason = f"cannot read created.jsonl: {exc}, restore the manifest and rescan"
        problems.warnings.append(reason)
        problems.manifest[None] = reason
        lines = []
    if lines:
        for number, line in enumerate(lines, 1):
            path = None
            claims.remaining()
            try:
                item = json.loads(line)
                kind = item["kind"]
                if kind in ("branch", "autodetach"):
                    continue
                path = absolute(item["path"])
                owner = item["session"]
                if not isinstance(owner, str) or not owner or Path(owner).name != owner:
                    raise ValueError("invalid owner")
                if kind == "worktree":
                    expected = absolute(item["repo"]) / ".outsourcerer" / "worktrees" / owner
                else:
                    expected = home / {"job": "jobs", "fanout": "fanout", "loop": "loops",
                                       "isolated": "isolated", "tmp": "tmp"}[kind] / owner
                if path != expected:
                    raise ValueError("path outside recorded root")
                if metadata(path):
                    found.setdefault(path, {}).update(manifest=kind, owner=owner)
            except ERRORS as exc:
                reason = f"created.jsonl line {number}: {exc}, repair the entry and rescan"
                problems.warnings.append(reason)
                problems.manifest[path] = reason
    root = home / "disk-claims"
    for file in root.iterdir():
        claims.remaining()
        if file.suffix != ".jsonl":
            continue
        try:
            with claims.locked(file, False) as stream:
                last = claims.latest(stream)
            path = absolute(last["path"])
            if claims.journal_name(path) != file.name:
                raise ValueError("claim path mismatch")
            source = found.setdefault(path, {})
            if (not all(isinstance(last.get(k), str) and last[k].strip()
                        for k in ("claim_id", "until", "why", "reason"))
                    or not (last.get("state") == "claimed" or
                            (last.get("state") == "ended" and last.get("reason") == "released"))
                    or "identity" not in last):
                raise ValueError("invalid claim")
            source["claim"] = last
        except ERRORS as exc:
            reason = f"disk-claims/{file.name}: {exc}, retry or renew the claim with disk claim"
            problems.warnings.append(reason)
            problems.journals[file.name] = reason


def discover(roots, found, problems, stop):
    warnings = problems.warnings
    # Breadth first so a deep checkout cannot hide all its neighbours.
    pending = deque((path, identity[0]) for path, identity in roots.items())
    seen = set()
    count = 0
    while pending:
        path, device = pending.popleft()
        if path in seen:
            continue
        seen.add(path)
        if time.monotonic() >= stop:
            warnings.append("discovery time limit reached, results are partial")
            return
        try:
            if problems.roots and str(path).casefold() in problems.roots:
                continue
            identity = claims.folder(path)
            if path in roots and identity != roots[path]:
                problems.hold_root(path, "watched root changed during scan")
                continue
            if (identity[0] != device or metadata(path / ".DO-NOT-DELETE")
                    or path.resolve(strict=True) != path):
                continue
            try:
                kind, marker = identify(path)
            except ERRORS as exc:
                found.setdefault(path, {})["error"] = str(exc)
                continue
            if kind:
                found.setdefault(path, {})["watched"] = True
                if kind == "build" or marker == "bare repository":
                    continue
            with os.scandir(path) as entries:
                for entry in entries:
                    count += 1
                    if count > 100000 or time.monotonic() >= stop:
                        warnings.append("discovery limit reached, results are partial")
                        return
                    if not protected(entry.name) and entry.is_dir(follow_symlinks=False):
                        pending.append((Path(entry.path), device))
        except ERRORS as exc:
            warnings.append(f"{path}: {exc}")
