"""Descriptor-relative operations for one already approved disk sweep candidate."""
from contextlib import contextmanager
import ctypes
import os
from pathlib import Path
import re
import shutil
import stat
from subprocess import run
import sys
import time

import disk_discovery as discovery
import disk_sweep as claims

MAX_ENTRIES = 300_000


def primitive():
    # os.rename can silently replace an empty directory, even on rollback.
    if not getattr(shutil.rmtree, "avoids_symlink_attacks", False):
        raise ValueError("no symlink-safe directory removal on this platform")
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin" and hasattr(libc, "renameatx_np"):
        return libc.renameatx_np, 4  # RENAME_EXCL
    if sys.platform == "linux" and hasattr(libc, "renameat2"):
        return libc.renameat2, 1  # RENAME_NOREPLACE
    raise ValueError("no exclusive directory rename on this platform")


def rename(parent, old, new):
    call, flag = primitive()
    if call(parent, os.fsencode(old), parent, os.fsencode(new), flag):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), new)
    os.fsync(parent)


def identity(info):
    return [info.st_dev, info.st_ino]


def lookup(parent, name):
    try:
        return os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return None


def match(info, expected):
    return info is not None and stat.S_ISDIR(info.st_mode) and identity(info) == expected


@contextmanager
def directory(parent, name, expected):
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        if not match(os.fstat(fd), expected):
            raise ValueError("directory changed")
        yield fd
    finally:
        os.close(fd)


@contextmanager
def open_parent(path):
    primitive()
    if not path.is_absolute() or ".." in path.parts or not path.name:
        raise ValueError("unsafe target path")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open(path.anchor, flags)
    try:
        for component in path.parent.parts[1:]:
            child = os.open(component, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        if not match(path.parent.lstat(), identity(os.fstat(fd))):
            raise ValueError("parent changed")
        yield fd
    finally:
        os.close(fd)


def check_mounts(path, *, any_type=False):
    # A Linux bind mount can have the same device number as its parent.
    # The deepest mount above the folder holds it. The last one listed at a path is on top.
    local, depth = any_type, -1
    if sys.platform == "linux":
        with open("/proc/self/mountinfo", "rb") as mounts:
            for line in mounts:
                claims.remaining()
                fields = line.split()
                if len(fields) < 10 or b"-" not in fields[6:-3]:
                    raise ValueError("cannot verify mount points")
                name = re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m[1], 8)]), fields[4])
                mount = Path(os.fsdecode(name))
                if mount == path or path in mount.parents:
                    raise ValueError("contains a mount point")
                if not any_type and mount in path.parents and len(mount.parts) >= depth:
                    depth = len(mount.parts)
                    local = fields[fields.index(b"-", 6) + 1] in (
                        b"ext2", b"ext3", b"ext4", b"xfs", b"btrfs", b"f2fs",
                        b"tmpfs", b"ramfs", b"overlay", b"zfs", b"bcachefs")
    elif sys.platform == "darwin":
        result = run(["/sbin/mount"], capture_output=True, timeout=claims.remaining())
        if result.returncode or result.stderr:
            raise ValueError("cannot verify volumes")
        folded = Path(str(path).casefold())  # volume names ignore case on most Macs
        for line in os.fsdecode(result.stdout).splitlines():
            source, sep, flags = line.rpartition(" (")
            if not sep or " on " not in source or not flags.endswith(")"):
                raise ValueError("cannot verify volume")
            mount = Path(source.split(" on ", 1)[1].casefold())
            if mount == folded or folded in mount.parents:
                raise ValueError("contains a mount point")
            if not any_type and mount in folded.parents and len(mount.parts) >= depth:
                depth = len(mount.parts)
                options = flags[:-1].split(", ")
                local = "local" in options and options[0] in ("apfs", "hfs", "exfat", "msdos")
    if not local:
        raise ValueError("shared or unknown filesystem")


def check_owner(info):
    if sys.platform == "linux" and info.st_uid != os.getuid():
        raise ValueError("entry owned by another user")


def stamp(info, device, prior=None):
    check_owner(info)
    if info.st_dev != device:
        raise ValueError("volume boundary")
    if stat.S_ISDIR(info.st_mode):
        if not info.st_mode & 0o222:
            raise PermissionError("read-only directory")
        return [info.st_ino]
    if not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
        raise ValueError("special file")
    # Keep the original ctime check for single-name files and old intents.
    single = stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    if (prior is None and single) or (prior is not None and len(prior) == 4):
        if not single:
            raise ValueError("single-link entry changed")
        return [info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]
    # Unlinking a sibling changes ctime and may leave just one name on resume.
    return [info.st_ino, info.st_size, info.st_mtime_ns, info.st_mode, info.st_uid]


def snapshot(parent, path, expected, poll, *, prior=None):
    """Bind the decision to these entries. A resumed pass may see a subset."""
    check_mounts(path)
    entries = {}
    cutoff = time.time() - 3600

    def visit(fd, prefix):
        info = os.fstat(fd)
        stamp(info, expected[0])
        if prior is None and info.st_mtime > cutoff:
            raise ValueError("directory changed during check")
        with os.scandir(fd) as children:
            for child in children:
                claims.remaining()
                if len(entries) % 256 == 0:
                    poll()
                if len(entries) >= MAX_ENTRIES or discovery.protected(child.name):
                    raise ValueError("unexpected or protected entry")
                key = prefix + child.name
                item = child.stat(follow_symlinks=False)
                if prior is None and item.st_mtime > cutoff:
                    raise ValueError("entry changed during check")
                entries[key] = stamp(item, expected[0], prior.get(key) if prior is not None else None)
                if stat.S_ISDIR(item.st_mode):
                    with directory(fd, child.name, identity(item)) as sub:
                        visit(sub, key + "/")

    with directory(parent, path.name, expected) as fd:
        visit(fd, "")
    return entries


def remove_contents(parent, path, expected, entries, guard):
    # rmtree cannot pause at a budget boundary or reject nested mounts.
    # Use the same fd discipline and check the saved identity before each unlink.
    def visit(fd, prefix):
        with os.scandir(fd) as children:
            for child in children:
                guard()
                key = prefix + child.name
                item = lookup(fd, child.name)
                saved = entries.get(key)
                if item is None or not saved or stamp(item, expected[0], saved) != saved:
                    raise ValueError("entry changed before removal")
                if stat.S_ISDIR(item.st_mode):
                    with directory(fd, child.name, identity(item)) as sub:
                        visit(sub, key + "/")
                    guard()
                    if not match(lookup(fd, child.name), identity(item)):
                        raise ValueError("subdirectory changed")
                    os.rmdir(child.name, dir_fd=fd)
                else:
                    os.unlink(child.name, dir_fd=fd)
        if os.listdir(fd):
            raise ValueError("directory changed, keeping remainder")

    with directory(parent, path.name, expected) as fd:
        visit(fd, "")
