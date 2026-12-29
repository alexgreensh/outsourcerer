"""Resume watched-root discovery. Saved paths are leads, never deletion evidence."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import stat
import time

import disk_discovery as discovery
import disk_sweep as claims
from disk_space import ERRORS

ENTRY_LIMIT = 100_000


def stamp(path):
    info = path.lstat()
    return json.dumps([info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns])


def checked_path(home, roots, root, name, problems):
    base = discovery.absolute(root)
    path = discovery.absolute(name)
    if base not in roots or (base != path and base not in path.parents):
        raise ValueError("saved path outside watched roots")
    problems.check_root(path)
    if claims.folder(base) != roots[base]:
        problems.hold_root(base, "watched root changed during scan")
        raise ValueError("changed root")
    # A checkpoint must not let a new link, mount or protection marker be bypassed.
    current = base
    if discovery.protect_path(home, base) != roots[base]:
        raise ValueError("changed root")
    for part in path.relative_to(base).parts:
        current /= part
        if discovery.protected(part) or claims.folder(current)[0] != roots[base][0]:
            raise ValueError("protected or changed folder")
        if discovery.metadata(current / ".DO-NOT-DELETE"):
            return None
    return path


def initialize(db, roots, watch):
    db.execute("CREATE TABLE IF NOT EXISTS walk (scope TEXT, visited INTEGER, error TEXT)")
    db.execute("CREATE TABLE IF NOT EXISTS pending (root TEXT, path TEXT, pos INTEGER DEFAULT 0,"
               " stamp TEXT, previous TEXT)")
    db.execute("CREATE TABLE IF NOT EXISTS hits (root TEXT, path TEXT, error TEXT)")
    # Not the root's own timestamps: a busy project would restart the walk for ever. What appears
    # behind the walk is found by the next one.
    scope = json.dumps([stamp(watch), [(str(p), identity) for p, identity in roots.items()]])
    old = db.execute("SELECT scope FROM walk").fetchone()
    if old == (scope,):
        return
    db.execute("DELETE FROM pending")
    db.execute("DELETE FROM hits")
    db.execute("DELETE FROM walk")
    db.execute("INSERT INTO walk VALUES (?,0,NULL)", (scope,))
    db.executemany("INSERT INTO pending(root,path) VALUES (?,?)", ((str(p), str(p)) for p in roots))


def visit(db, path, job, budget, stop):
    seq, root, name, pos, saved, previous = job
    current = stamp(path)
    if saved is not None and saved != current:
        raise ValueError("directory changed during discovery")
    if saved is None:
        try:
            kind, marker = discovery.identify(path)
        except ERRORS as exc:
            db.execute("INSERT INTO hits VALUES (?,?,?)", (root, name, str(exc)))
            return 0, True
        if kind:
            db.execute("INSERT INTO hits VALUES (?,?,NULL)", (root, name))
            if kind == "build" or marker == "bare repository":
                return 0, True
    used = 0
    with os.scandir(path) as entries:
        # scandir has no portable seek. Replay names only, never requeue children.
        for i in range(pos):
            if i % 256 == 0 and time.monotonic() >= stop:
                return 0, False
            entry = next(entries, None)
            if entry is None or (i == pos - 1 and entry.name != previous):
                raise ValueError("directory order changed during discovery")
        while used < budget and time.monotonic() < stop:
            entry = next(entries, None)
            if entry is None:
                if current != stamp(path):
                    raise ValueError("directory changed during discovery")
                return used, True
            used += 1
            previous = entry.name
            if not discovery.protected(entry.name) and entry.is_dir(follow_symlinks=False):
                db.execute("INSERT INTO pending(root,path) VALUES (?,?)", (root, entry.path))
    db.execute("UPDATE pending SET pos=?, stamp=?, previous=? WHERE rowid=?",
               (pos + used, current, previous, seq))
    return used, False


def advance(db, home, roots, found, problems, stop, result):
    initialize(db, roots, home / "disk-claims" / "watch")
    count = 0
    while count < ENTRY_LIMIT and time.monotonic() < stop:
        job = db.execute("SELECT rowid,* FROM pending ORDER BY rowid LIMIT 1").fetchone()
        if not job:
            break
        seq, root, name = job[:3]
        try:
            path = checked_path(home, roots, root, name, problems)
            if path is not None:
                used, finished = visit(db, path, job, ENTRY_LIMIT - count, stop)
                count += used
                if not finished:
                    break
        except ERRORS as exc:
            db.execute("UPDATE walk SET error=coalesce(error,?)", (f"{name}: {exc}",))
        db.execute("DELETE FROM pending WHERE rowid=?", (seq,))
    db.execute("UPDATE walk SET visited=visited+?", (count,))
    result["entries"], error = db.execute("SELECT visited,error FROM walk").fetchone()
    pending = db.execute("SELECT path FROM pending ORDER BY rowid LIMIT 1").fetchone()
    if error:
        problems.warnings.append(error + ", discovery incomplete, retry disk scan")
    if pending:
        result["next"] = pending[0]
        problems.warnings.append(f"discovery partial at {pending[0]}, run disk scan to continue")
    for root, name, reason in db.execute("SELECT * FROM hits"):
        if claims.DEADLINE is not None and time.monotonic() >= claims.DEADLINE:
            error = "scan time limit reached while checking previous finds, results are partial"
            problems.warnings.append(error)
            break
        try:
            path = checked_path(home, roots, root, name, problems)
            if path is None:
                continue
        except ERRORS as exc:
            error = f"{name}: {exc}"
            problems.warnings.append(error)
            continue
        source = found.setdefault(path, {})
        if reason:
            source["error"] = reason
        else:
            source["watched"] = True
    if not pending:
        db.execute("DELETE FROM walk")
        db.execute("DELETE FROM hits")
        if not error and not problems.roots and not problems.global_hold:
            result["state"] = "complete"


def discover(home, roots, found, problems, stop):
    result = {"entries": 0, "next": None}
    result["state"] = "partial"
    if not roots:
        if not problems.roots and not problems.global_hold:
            result["state"] = "complete"
        return result
    file = home / "disk-claims" / "discovery.sqlite3"
    try:
        # Keep the queue on disk even for a single directory with millions of children.
        with claims.locked(file.with_suffix(".lock")):
            info = discovery.metadata(file)
            if info and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
                raise ValueError("unsafe discovery file")
            with closing(sqlite3.connect(file, timeout=0.1)) as db, db:
                db.execute("BEGIN IMMEDIATE")
                advance(db, home, roots, found, problems, stop, result)
    except (sqlite3.Error, *ERRORS) as exc:
        result["state"] = "partial"
        problems.warnings.append(f"discovery incomplete: {exc}, retry disk scan")
    return result
