"""Bind shell cleanup decisions to the original directory and its contents."""
import json
import os
from pathlib import Path
import stat
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_remove as tree
import disk_space as space
import disk_sweep as claims


def lock(home):
    # The calling shell retains the same open file descriptions until it
    # completes the entire pass, including git and the cleanup log writes.
    import fcntl
    for fd, path in ((7, home / "disk-claims/sweep.lock"), (8, home / "cleanup.log")):
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or not os.path.samestat(path.lstat(), info) or path.resolve() != path):
            raise ValueError("unsafe cleanup lock or log")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)


def holds(home, path, *, records=True):
    for parent in (path, *path.parents):
        if (parent != path or path.is_dir()) and discovery.metadata(parent / ".DO-NOT-DELETE"):
            raise ValueError("protected by .DO-NOT-DELETE")
    if discovery.keep_list()[0].overlaps(path):
        raise ValueError("protected by leftovers-keep.txt")
    if not records:
        return
    found, problems = {}, discovery.Problems()
    if (home / "disk-claims").is_symlink():
        raise ValueError("linked claims directory")
    discovery.recorded(home, found, problems)
    discovery.watched(home, problems)
    problems.check_root(path)
    problems.check_record(path)
    # A line with no readable path could name any worktree: check_record holds those. Other items keep their own line.
    if problems.journals:
        raise ValueError("unverified claim")
    protected = discovery.Protection()
    for other in problems.manifest:
        if other and path in other.parents:
            raise ValueError("damaged record below target")
    info = discovery.metadata(path)
    for other, source in found.items():
        record = source.get("claim")
        if record and (other == path or other in path.parents or discovery.metadata(other)):
            protected.add(other)
            if info and record["identity"] == tree.identity(info):
                raise ValueError("same folder claimed under another name")
    if protected.overlaps(path):
        raise ValueError("overlapping claim or damaged record")


def pin(raw):
    path = discovery.absolute(raw)
    if raw.endswith("/") or path.is_symlink() or not path.name:
        raise ValueError("linked or missing target")
    path = path.parent.resolve(strict=True) / path.name
    info = path.lstat()
    if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
        raise ValueError("unsupported target")
    return [str(path), tree.identity(path.parent.lstat()), tree.identity(info)]


def inspect(path, info, *, worktree=False, job=False):
    tree.check_mounts(path, any_type=True)  # network homes were always cleaned; only a mount inside stops it
    tree.check_owner(info)
    newest = info.st_mtime_ns
    entries = {}
    if stat.S_ISREG(info.st_mode):
        return newest, entries

    def failed(error):
        raise error

    for root, dirs, files, fd in os.fwalk(path, onerror=failed):
        # Until import commits, the job can hold the only copy of a choice.
        if job and (dirs or files) and Path(root) in (path / "choice-inbox", path / "choice-pending"):
            raise ValueError("unimported worker choices")
        if "HEAD" in files and "objects" in dirs and "refs" in dirs and Path(root) != path:
            raise ValueError("nested bare repository")
        for name in dirs + files:
            item = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if job and Path(root) == path and (name == "choice-overflow" or (
                    name in ("choice-inbox", "choice-pending") and not stat.S_ISDIR(item.st_mode))):
                raise ValueError("unimported worker choices")
            if name.casefold() == ".git" and not (
                    worktree and Path(root) == path and stat.S_ISREG(item.st_mode)):
                raise ValueError("nested Git repository")
            if name.casefold() == ".do-not-delete":
                raise ValueError("protected content")
            if len(entries) >= tree.MAX_ENTRIES:
                raise ValueError("too many entries to inspect")
            entries[os.path.relpath(os.path.join(root, name), path)] = tree.stamp(item, info.st_dev)
            newest = max(newest, item.st_mtime_ns)
    return newest, entries


def left_running(job):
    """lib/strays.sh: the record is open while it differs from the copy saved when nothing in it ran."""
    def read(name):
        try:
            return (job / name).read_bytes()
        except FileNotFoundError:
            return b""
    return read("children") not in (b"", read("children.none"))


def checked(home, action, raw, token, age="0"):
    expected = json.loads(token)
    if pin(raw) != expected:
        raise ValueError("path or parent changed")
    path = Path(expected[0])
    if action in ("remove", "gc") and home not in path.parents:
        raise ValueError("outside state home")
    holds(home, path, records=action != "gc")
    with tree.open_parent(path) as parent:
        info = tree.lookup(parent, path.name)
        if info is None or tree.identity(info) != expected[2]:
            raise ValueError("target changed during verification")
        newest, entries = inspect(path, info, worktree=action == "worktree",
                                  job=action == "gc" or path.parent == home / "jobs")
        # After the inventory: a line added later changes the file, and the removal then refuses it.
        if action == "gc" and left_running(path):
            raise ValueError("something the job started may still be running")
        if newest // 10**9 + int(age) > int(time.time()):
            raise ValueError("recently changed")

        def guard():
            current = tree.lookup(parent, path.name)
            if (not tree.match(os.fstat(parent), expected[1]) or current is None
                    or not os.path.samestat(current, info) or pin(raw) != expected):
                raise ValueError("target changed before removal")

        guard()
        if action == "worktree":
            return
        if stat.S_ISDIR(info.st_mode):
            tree.remove_contents(parent, path, expected[2], entries, guard)
            guard()
            os.rmdir(path.name, dir_fd=parent)
        else:
            os.unlink(path.name, dir_fd=parent)


def main(home, action, *args):
    if action == "lock":
        lock(home)
    elif action == "record":
        path, kind, session, repo = args
        with claims.locked(home / "created.jsonl") as stream:
            claims.append(stream, dict(path=path, kind=kind, session=session, repo=repo, ts=int(time.time())))
    elif action == "pin":
        print(json.dumps(pin(args[0])))
    elif action == "mtime":
        path = Path(pin(args[0])[0])
        newest, _ = inspect(path, path.lstat(), worktree=True)
        print(newest // 10**9)
    elif action == "holds":
        holds(home, discovery.absolute(args[0]))
    elif action in ("remove", "worktree", "gc"):
        checked(home, action, *args)
    else:
        raise ValueError("unknown cleanup check")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        if sys.argv[2] == "record":
            Path(sys.argv[1]).mkdir(mode=0o700, parents=True, exist_ok=True)
        main(Path(sys.argv[1]).resolve(strict=True), *sys.argv[2:])
    except (ImportError, *space.ERRORS) as exc:
        print("cleanup:", exc, file=sys.stderr)
        sys.exit(1)
