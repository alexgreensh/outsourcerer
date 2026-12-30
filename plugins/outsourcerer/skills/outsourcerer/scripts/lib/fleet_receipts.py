"""Expire completed fleet messages under the caller's fleet-main lock."""
import os
from pathlib import Path
import stat
import sys
import time


def prune(home, now):
    queue = home / "sendq"
    root = queue / ".fleet"
    if queue.is_symlink() or root.is_symlink() or not root.is_dir():
        return
    cutoff = now - 14 * 86400
    for session in os.scandir(root):
        if not session.is_dir(follow_symlinks=False):
            continue
        finished = []
        for entry in os.scandir(session.path):
            # queued and sending both use .msg. A final rename commits delivery.
            if not entry.name.endswith((".msg.sent", ".msg.bad")):
                continue
            info = entry.stat(follow_symlinks=False)
            if stat.S_ISREG(info.st_mode):
                finished.append((info.st_mtime, entry.path))
        finished.sort(reverse=True)
        for index, (mtime, path) in enumerate(finished):
            if index >= 200 or mtime < cutoff:
                os.unlink(path)
        if finished and finished[0][0] < cutoff and session.name.startswith(("main-", "peer-")):
            try:
                os.rmdir(session.path)
            except OSError:
                pass  # Still contains receipts, queued messages or an unfinished write.


if __name__ == "__main__":
    prune(Path(sys.argv[1]), time.time())
