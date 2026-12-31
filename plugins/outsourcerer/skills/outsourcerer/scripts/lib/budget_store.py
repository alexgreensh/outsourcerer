"""Serialize writers on a stable inode. Readers see only complete replacements."""
import contextlib
import fcntl
import os
from pathlib import Path
import sys
import tempfile


@contextlib.contextmanager
def locked(path):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(str(path) + ".lock", "a", opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW, 0o600)) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def replace(path, data):
    tmp = tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False)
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
            if not path.is_file() or path.is_symlink() or path.read_text().strip() != name:
                return
            name = "off"
        replace(path, name)


if __name__ == "__main__":
    reserve(Path(sys.argv[1]), *sys.argv[2:])
