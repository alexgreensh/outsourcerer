"""Serialize writers on a stable inode. Readers see only complete replacements."""
import contextlib
import os
from pathlib import Path
import sys
import tempfile


@contextlib.contextmanager
def locked(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    keep = getattr(os, "O_NOFOLLOW", 0)
    with open(str(path) + ".lock", "a", opener=lambda p, f: os.open(p, f | keep, 0o600), encoding="utf-8") as lock:
        if os.name == "nt":
            import msvcrt
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if os.name == "nt":
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)


def replace(path, data):
    tmp = tempfile.NamedTemporaryFile("w", encoding="utf-8", newline="\n", dir=path.parent, delete=False)
    try:
        with tmp:
            tmp.write(data + "\n")
        os.replace(tmp.name, path)
    except BaseException:
        os.unlink(tmp.name)
        raise


def reserve(path, action, name):
    with locked(path):
        if action == "remove":
            if not path.is_file() or path.is_symlink() or path.read_text(encoding="utf-8").strip() != name:
                return
            name = "off"
        replace(path, name)


if __name__ == "__main__":
    reserve(Path(sys.argv[1]), *sys.argv[2:])
