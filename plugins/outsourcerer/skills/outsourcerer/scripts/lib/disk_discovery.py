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


def local_path(name):
    if not name or ".." in Path(name).parts:
        raise ValueError("expected a folder path without '..'")
    raw = absolute(str(Path(name).absolute()))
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


def watch(home, path):
    if home in path.parents:
        raise ValueError("cannot watch inside the state home")
    identity = protect_path(home, path)
    record = dict(path=str(path), identity=identity)
    with claims.locked(claims.private(home / "disk-claims") / "watch") as stream:
        latest = {item["path"]: item["identity"] for item in map(json.loads, stream)}
        if latest.get(str(path)) != identity:
            claims.append(stream, record)
    return record


def watched(home, warnings):
    roots = {}
    file = home / "disk-claims" / "watch"
    if not metadata(file):
        return roots
    with claims.locked(file, False) as stream:
        for line in stream:
            claims.remaining()
            row = json.loads(line)
            roots[absolute(row["path"])] = row["identity"]
    valid = {}
    for path, identity in roots.items():
        claims.remaining()
        try:
            if home in path.parents or protect_path(home, path) != identity:
                raise ValueError("watched root changed, watch it again to approve")
            valid[path] = identity
        except ERRORS as exc:
            warnings.append(f"{path}: {exc}")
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


def recorded(home, found, warnings):
    manifest = home / "created.jsonl"
    if metadata(manifest):
        for number, line in enumerate(read_bytes(manifest).splitlines(), 1):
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
                warnings.append(f"created.jsonl line {number}: {exc}")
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
            found.setdefault(path, {})["claim"] = last
        except ERRORS as exc:
            warnings.append(f"{file.name}: {exc}")


def discover(roots, found, warnings, stop):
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
            identity = claims.folder(path)
            if path in roots and identity != roots[path]:
                raise ValueError("watched root changed during scan")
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
