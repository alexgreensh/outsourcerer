"""Only the per-job inbox is writable by a sandboxed worker."""
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import uuid

LIMIT = 64
SIZE = 32768
UNPUBLISHED = re.compile(r"\.writing-[a-z0-9_]{8}")
FINISHED = {"done", "done?", "failed", "wedged", "timeout", "interrupted",
            "canceled", "blocked", "permission-blocked"}


class Refusal(Exception):
    pass


def validate(fields):
    if not isinstance(fields, dict) or set(fields) - {"revisit"} != {"choice", "rejected", "undo", "touches", "why", "commit"}:
        raise Refusal("Invalid choice fields.")
    if not all(isinstance(fields[k], list) for k in ("touches", "rejected")):
        raise Refusal("Invalid choice lists.")
    words = [fields["choice"], fields["undo"], fields["why"], *fields["touches"], *fields["rejected"]]
    words.append(fields.get("revisit", ""))
    if any(not isinstance(w, str) or len(w) > 500 or "\0" in w for w in words):
        raise Refusal("Use text fields of at most 500 characters.")
    if not fields["choice"].strip() or fields["undo"] not in ("yes", "no", "unsure"):
        raise Refusal("Describe the choice and whether it can be undone.")
    sha = fields["commit"]
    if sha is not None and (not isinstance(sha, str) or not re.fullmatch(r"[0-9a-fA-F]{40}(?:[0-9a-fA-F]{24})?", sha)):
        raise Refusal("Use a full commit SHA.")
    return words + [sha or ""]


def publish(job, fields):
    validate(fields)
    return enqueue(job, uuid.uuid4().hex, fields)


def enqueue(job, cid, fields):
    raw = json.dumps(fields, ensure_ascii=False).encode("utf-8")
    if len(raw) > SIZE:
        raise Refusal("Choice exceeds 32 KiB.")
    box = job / "choice-inbox"
    box.mkdir(mode=0o700, exist_ok=True)
    if box.is_symlink():
        raise Refusal("Invalid choice inbox.")
    with tempfile.NamedTemporaryFile(dir=box, prefix=".writing-", delete=False) as tmp:
        tmp.write(raw)
    os.replace(tmp.name, box / cid)
    return cid


def read_bytes(path):
    with os.fdopen(os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > SIZE:
            raise Refusal("Invalid choice file.")
        raw = stream.read(SIZE + 1)
    if len(raw) > SIZE:
        raise Refusal("Choice exceeds 32 KiB.")
    return raw


def load_request(path, actor):
    from hub_cards import scan_words
    fields = json.loads(read_bytes(path).decode("utf-8"))
    words = validate(fields)
    try:
        scan_words(*words, json.dumps(actor, ensure_ascii=False))
    except ValueError as exc:
        raise Refusal("Possible secret.") from exc
    return fields


def unfinished(job, path, final):
    if (job / "status").read_text(encoding="utf-8").strip() not in FINISHED:
        if final:
            raise Refusal("Wait for the worker to finish writing choices.")
        return
    aside = job / "choice-incomplete"
    if aside.is_symlink() or not stat.S_ISREG(path.lstat().st_mode):
        raise Refusal("Invalid unfinished choice file or directory.")
    aside.mkdir(mode=0o700, exist_ok=True)
    dest = aside / path.name
    if os.path.lexists(dest):
        dest = aside / (path.name + "-" + uuid.uuid4().hex)
    path.rename(dest)
    print(f"Job {ascii(job.name)}: unfinished choice set aside in choice-incomplete/{dest.name}. "
          "Check it before landing.", file=sys.stderr)


def claim(job, final=False):
    box = job / "choice-inbox"
    pending = job / "choice-pending"
    overflow = job / "choice-overflow"
    if any(path.is_symlink() for path in (box, pending, overflow, job / "choices")):
        raise Refusal("Invalid choice directory.")
    if overflow.exists():
        raise Refusal("Too many choices. Check choice-overflow.")
    ids = set()
    incoming = []
    for directory in (job / "choices", pending, box):
        if not directory.exists():
            continue
        with os.scandir(directory) as entries:
            for item in entries:
                if directory == job / "choices" and item.is_symlink():
                    raise Refusal("Linked choice history.")
                # Older final imports could strand a worker's unpublished file in pending.
                if directory in (pending, box) and UNPUBLISHED.fullmatch(item.name):
                    unfinished(job, Path(item.path), final)
                    continue
                if directory == box:
                    incoming.append(Path(item.path))
                ids.add(re.sub("^withdraw-", "", item.name))
                if len(ids) > LIMIT:
                    overflow.touch()
                    raise Refusal("Too many choices. Check choice-overflow.")
    if incoming:
        pending.mkdir(mode=0o700, exist_ok=True)
    moved = []
    for path in incoming:
        dest = pending / path.name
        if os.path.lexists(dest):
            dest = pending / ("duplicate-" + uuid.uuid4().hex)
        try:
            path.rename(dest)
        except FileNotFoundError:
            # A worker can still remove a request until it is claimed.
            continue
        moved.append(dest)
    for dest in moved:
        # Rename removes directory access. A fresh inode also detaches open writer handles.
        try:
            if not stat.S_ISREG(dest.lstat().st_mode):
                continue
            raw = read_bytes(dest)
            with tempfile.NamedTemporaryFile(dir=pending, delete=False) as tmp:
                tmp.write(raw)
            os.replace(tmp.name, dest)
        except (OSError, Refusal):
            # Keep the original for inspection and make a later resize fail closed.
            (pending / ("invalid-" + uuid.uuid4().hex)).touch()
    return sorted(p for p in pending.iterdir() if not UNPUBLISHED.fullmatch(p.name)) if pending.exists() else []


def requests(job, final=False):
    for path in claim(job, final):
        if not re.fullmatch("(withdraw-)?[0-9a-f]{32}", path.name) or not stat.S_ISREG(path.lstat().st_mode):
            raise Refusal("Invalid choice request.")
        yield path
