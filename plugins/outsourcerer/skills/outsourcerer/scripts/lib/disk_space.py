"""Display-only disk measurements. Never use a cached observation as permission."""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time
import uuid

import disk_sweep as claims

NOTE = ("Folder sizes are estimates. APFS clones, hard links and snapshots "
        "can make the actual gain smaller.")
ERRORS = (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError,
          RuntimeError, subprocess.TimeoutExpired)


def read_bytes(path, limit=8 << 20):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
        raise ValueError(f"unsafe or oversized file: {path}")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"file too large: {path}")
    return data


def load(path):
    try:
        if path.parent.is_symlink():
            raise ValueError("linked state directory")
        data = json.loads(read_bytes(path))
        if not isinstance(data, dict):
            raise ValueError("invalid measurement cache")
        return data
    except FileNotFoundError:
        return {}


def save(path, data):
    tmp = path.with_name(uuid.uuid4().hex + ".tmp")
    payload = json.dumps(data).encode()
    with tmp.open("xb") as stream:
        stream.write(payload)
    os.replace(tmp, path)
    return hashlib.sha256(payload).hexdigest()


def free_kb(home):
    try:
        out = subprocess.run(["df", "-kP", str(home)], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=1, check=False)
        lines = out.stdout.splitlines()
        if not out.returncode and len(lines) == 2:
            fields = lines[1].split()
            if len(fields) >= 6 and fields[3].isdigit() and fields[4].endswith(b"%"):
                return int(fields[3])
    except ERRORS:
        pass
    return None


def week_gain(home, now):
    # Legacy cleanup.log has timestamps and paths but no measurements.
    # Only a paired df reading on this volume can contribute to the total.
    monday = (now - dt.timedelta(days=now.weekday())).replace(hour=0, minute=0, second=0, microsecond=0)
    try:
        device = home.stat().st_dev
        lines = read_bytes(home / "cleanup.log", 1 << 20).decode().splitlines()
        total = None
        for line in lines:
            if line.startswith("{"):
                row = json.loads(line)
                if not isinstance(row, dict):
                    return None
                ts = claims.timestamp(row["ts"])
                if ts < monday.timestamp() or row["event"] != "removed":
                    continue
                if ts > now.timestamp() or type(row["device"]) is not int:
                    return None
                if row["device"] != device:
                    continue
                before, after = row["before_kb"], row["after_kb"]
                if any(type(n) is not int or n < 0 for n in (before, after)):
                    return None
                total = (total or 0) + after - before
            elif line:
                stamp, event, _ = line.split("\t", 2)
                if claims.timestamp(stamp) >= monday.timestamp() and event.startswith("removed"):
                    return None
        return total
    except ERRORS:
        return None


def amount(kb):
    if kb is None:
        return "unknown"
    for unit in ("KiB", "MiB", "GiB", "TiB"):
        if abs(kb) < 1024 or unit == "TiB":
            return f"{kb:.1f} {unit}"
        kb /= 1024


def age(seconds):
    if seconds is None:
        return "unknown"
    for unit, scale in (("d", 86400), ("h", 3600), ("m", 60), ("s", 1)):
        if seconds >= scale or scale == 1:
            return f"{int(seconds // scale)}{unit}"


def sample(cache, path, identity):
    entry = cache.get(path)
    if not isinstance(entry, dict) or entry.get("identity") != identity:
        return {}
    if any(type(entry.get(k)) is not int or entry[k] < 0 for k in ("kb", "ts")):
        return {}
    if entry["ts"] > time.time() or type(entry.get("kb_day", 0)) is not int:
        return {}
    return entry


def status(home):
    now = dt.datetime.now(dt.timezone.utc)
    free = free_kb(home)
    gain = week_gain(home, now)
    waiting = fastest = scanned = None
    partial = False
    root = home / "disk-claims"
    try:
        snapshot = load(root / "inventory.json")
        cache = load(root / "sizes.json")
        for path, identity in snapshot["folders"].items():
            entry = sample(cache, path, identity)
            rate = entry.get("kb_day", 0)
            if rate > 0 and (not fastest or rate > fastest["kb_day"]):
                fastest = dict(path=path, kb_day=rate, measured_at=entry["ts"])
        waiting = int(snapshot["waiting"])
        scanned = int(snapshot["ts"])
        partial = bool(snapshot["partial"])
    except (AttributeError, *ERRORS):
        fastest = None
    count = "unknown, run disk scan" if scanned is None else (
        f"{waiting} ({'partial ' if partial else ''}scan {age(time.time() - scanned)} ago)")
    growth = "no growth measured"
    if fastest:
        name = ascii(Path(fastest["path"]).name)
        measured = age(time.time() - fastest["measured_at"])
        growth = f"{name} +{amount(fastest['kb_day'])}/day (measured {measured} ago)"
    line = (f"Disk: {amount(free)} free now | {amount(gain)} freed this week | "
            f"{count} waiting for you | fastest: {growth}")
    return dict(line=line, free_kb=free, freed_week_kb=gain, waiting=waiting,
                scanned_at=scanned, partial=partial, fastest=fastest, note=NOTE)


def queue(root, rows, partial):
    folders = {row["path"]: row["identity"] for row in rows if row.get("measure")}
    waiting = sum(row["group"] in ("review", "unclaimed") for row in rows)
    snapshot = save(root / "inventory.json", dict(ts=int(time.time()), folders=folders,
                                                waiting=waiting, partial=partial))
    if folders:
        start_worker(root, snapshot)


def start_worker(root, snapshot):
    subprocess.Popen([sys.executable, "-I", str(Path(__file__).with_name("disk_scan.py")),
                      str(root.parent), "_measure", snapshot], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def measure(root, snapshot):
    # One short worker at a time. Oldest readings first, including failed attempts.
    if root.is_symlink():
        raise ValueError("linked state directory")
    if hasattr(os, "nice"):
        os.nice(19)
    with claims.locked(root / "measure.lock"):
        # A later scan or an edited cache cannot redirect this worker.
        payload = read_bytes(root / "inventory.json")
        if hashlib.sha256(payload).hexdigest() != snapshot:
            return
        folders = json.loads(payload)["folders"]
        cache = load(root / "sizes.json")
        stop = time.monotonic() + 12

        def last(path):
            entry = cache.get(path, {})
            if isinstance(entry, dict) and entry.get("identity") == folders[path]:
                attempt = entry.get("attempt")
                if type(attempt) is int and 0 <= attempt <= time.time():
                    return attempt
            return 0

        for name in sorted(folders, key=last):
            left = stop - time.monotonic()
            if left <= 0:
                break
            path = Path(name)
            old = sample(cache, name, folders[name])
            if time.time() - last(name) < 300:
                continue
            try:
                if (not path.is_absolute() or path.resolve(strict=True) != path
                        or claims.folder(path) != folders[name]):
                    continue
                result = subprocess.run(["du", "-skx", str(path)], timeout=min(3, left),
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                value = result.stdout.split(maxsplit=1)
                if (result.returncode or result.stderr or not value or not value[0].isdigit()
                        or claims.folder(path) != folders[name]):
                    continue
                kb, ts = int(value[0]), int(time.time())
                entry = dict(kb=kb, ts=ts, identity=folders[name])
                if old and ts > old["ts"]:
                    entry["kb_day"] = round((kb - old["kb"]) * 86400 / (ts - old["ts"]))
                old = entry
            except ERRORS:
                pass
            finally:
                cache[name] = dict(old, identity=folders[name], attempt=int(time.time()))
        save(root / "sizes.json", cache)
