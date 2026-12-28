"""Opt-in, bounded disk sweep. Only inspect_folder can start a removal."""
from contextlib import contextmanager, nullcontext
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_remove as tree
import disk_scan as scan
import disk_space as space
import disk_sweep as claims

BUDGET = 25
LIMIT = 3
INTENT_LIMIT = 256 << 20


def sync_dir(root):
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def save(file, payload):
    tmp = file.with_name(uuid.uuid4().hex + ".tmp")
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
        stream.write(payload)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(tmp, file)
    sync_dir(file.parent)


def switch(root):
    state = "off"
    if os.name != "posix":
        return state
    try:
        file = root / "sweep.on"
        info = file.lstat()
        if (root.is_symlink() or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600):
            return state
        if space.read_bytes(file, 64) == b"disk sweep on\n":
            state = "on"
    except space.ERRORS:
        pass
    return state


def configure(home, action):
    root = claims.private(home / "disk-claims")
    file = root / "sweep.on"
    if action == "on":
        if (not sys.stdin.isatty() or not sys.stdout.isatty()
                or os.tcgetpgrp(0) != os.getpgrp() or os.getenv("OUTSOURCERER_DEPTH", "0") != "0"
                or any(os.getenv(key) for key in ("OSRC_JOB_DIR", "OSRC_TASK_REF", "OSRC_PLAN_ID",
                                                   "OSRC_JOB_ID", "CLAUDECODE", "CODEX_THREAD_ID"))):
            raise ValueError("enable from a foreground terminal outside a job, agent or plan")
        tree.primitive()
        print("Enable automatic removal for", ascii(str(home)))
        print("Heartbeats can permanently remove claimed, marked build output after the claim "
              "ends and one quiet hour, including output outside watched roots.")
        if input("Type disk sweep on to confirm: ") != "disk sweep on":
            raise ValueError("cancelled, switch unchanged")
        save(file, b"disk sweep on\n")
    elif action == "off":
        if discovery.metadata(file):
            file.unlink()
            sync_dir(root)
    if switch(root) != action:
        raise ValueError("could not verify switch")
    print("Disk sweep", action, "for", ascii(str(home)))


def ready(root, preview):
    claims.remaining()
    if not hasattr(os, "getloadavg"):
        raise ValueError("load unknown, sweep unavailable")
    if not preview and switch(root) != "on":
        raise ValueError("sweep off")
    cores = os.cpu_count()
    limit = float(os.getenv("OSRC_MAC_LOAD_MAX_PC") or "2")
    factory_limit = float(os.getenv("OSRC_FACTORY_LOAD_MAX") or "2")
    if not all(math.isfinite(n) and n >= 0 for n in (limit, factory_limit)) or not cores:
        raise ValueError("unknown launch limit or core count")
    load = os.getloadavg()[0]
    if not math.isfinite(load) or load < 0 or load / cores > (min(limit, factory_limit) if factory_limit else limit):
        raise ValueError("machine busy or load unknown")


class Observation:
    def __init__(self, root, path, preview):
        self.root = root
        self.preview = preview
        self.renew = root / (claims.journal_name(path) + ".renew")
        self.entries = {}
        self.large = False

    def poll(self):
        ready(self.root, self.preview)
        # A renewal holds this lock while waiting for our journal. Never wait
        # in the opposite direction, or create a lock during preview.
        if self.renew and discovery.metadata(self.renew):
            with claims.locked(self.renew, create=False, wait=0):
                pass


def write_intent(file, data):
    payload = json.dumps(data, separators=(",", ":")).encode()
    if len(payload) + 65 > INTENT_LIMIT:
        raise ValueError("intent too large to recover")
    save(file, hashlib.sha256(payload).hexdigest().encode() + b"\n" + payload)


def read_intent(file, path):
    digest, _, payload = space.read_bytes(file, INTENT_LIMIT).partition(b"\n")
    if digest != hashlib.sha256(payload).hexdigest().encode():
        raise ValueError("damaged intent")
    data = json.loads(payload)
    if (not isinstance(data, dict) or data["path"] != str(path)
            or data["phase"] not in ("moving", "removing", "empty", "receipt")
            or not re.fullmatch("[0-9a-f]{32}", data["id"])
            or not isinstance(data["entries"], dict) or not data["rule"]):
        raise ValueError("invalid intent, keeping both names")
    return data


def forget(file):
    file.unlink()
    sync_dir(file.parent)


def private_path(data):
    return Path(data["path"]).with_name(".osrc-sweep-" + data["id"])


def check_log(file):
    info = discovery.metadata(file)
    if info is None:
        if not os.access(file.parent, os.W_OK):
            raise PermissionError("cannot create cleanup.log")
    elif (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not info.st_mode & 0o222
          or not os.access(file, os.W_OK | os.R_OK)):
        raise PermissionError("unsafe or unwritable cleanup.log")


@contextmanager
def log_stream(home, preview):
    file = home / "cleanup.log"
    check_log(file)
    if preview:
        yield None
        return
    with claims.locked(file, wait=0) as log:
        os.fsync(log.fileno())
        yield log


def verify_log(root, log):
    file = root.parent / "cleanup.log"
    check_log(file)
    if not os.path.samestat(file.lstat(), os.fstat(log.fileno())):
        raise ValueError("cleanup.log changed during sweep")


def receipt(file, data, log):
    # A process may die between the durable append and retiring its intent.
    verify_log(file.parent, log)
    if data["phase"] != "receipt":
        after = space.free_kb(Path(data["path"]).parent)
        data["receipt"] = dict(event="removed", ts=dt.datetime.now(dt.timezone.utc).isoformat(),
                               device=data["identity"][0], before_kb=data["before_kb"], after_kb=after,
                               path=data["path"], claim_id=data["claim_id"], rule=data["rule"],
                               sweep_id=data["id"])
        data["phase"] = "receipt"
        data["offset"] = log.seek(0, os.SEEK_END)
        write_intent(file, data)
    line = (json.dumps(data["receipt"], sort_keys=True) + "\n").encode()
    log.seek(data["offset"])
    for previous in log:
        if previous == line:
            break
    else:
        claims.append(log, data["receipt"])
    forget(file)
    state = "removed"
    return state, data["rule"]


def verify_journal(stream, record):
    stream.seek(0)
    if claims.latest(stream) != record:
        raise ValueError("claim renewed")


def finish(parent, file, data, log, observed):
    preview = observed.preview
    root = file.parent
    path = private_path(data)
    expected = data["identity"]
    if discovery.protect_path(root.parent, path) != expected:
        raise ValueError("private directory changed")
    keep, _ = discovery.keep_list()
    if keep.overlaps(path) or keep.overlaps(Path(data["path"])):
        raise ValueError("keep list protects this folder")
    if discovery.metadata(root / claims.journal_name(path)):
        raise ValueError("private folder claimed")
    entries = tree.snapshot(parent, path, expected, observed.poll, prior=data["entries"])
    if (data["phase"] == "moving" and entries != data["entries"]
            or any(data["entries"].get(k) != v for k, v in entries.items())):
        raise ValueError("contents changed since intent")
    observed.entries = entries
    scan.check_open_files(path, expected, observed)
    ready(root, preview)
    if data["phase"] == "moving" and tree.lookup(parent, Path(data["path"]).name):
        raise ValueError("original name occupied, keeping both names")
    if preview:
        return "removing", "would resume " + data["rule"] + ", original size " + space.amount(data.get("size_kb"))
    verify_log(root, log)
    if data["phase"] == "moving":
        state = "removing"
        write_intent(file, dict(data, phase=state))
        data["phase"] = state

    count = 0

    def guard():
        nonlocal count
        claims.remaining()
        if count % 32 == 0:
            ready(root, False)
            verify_log(root, log)
            if not tree.match(tree.lookup(parent, path.name), expected):
                raise ValueError("private directory changed")
        count += 1

    guard()
    tree.remove_contents(parent, path, expected, entries, guard)
    data["phase"] = "empty"
    data["entries"] = {}
    write_intent(file, data)
    ready(root, False)
    verify_log(root, log)
    if not tree.match(tree.lookup(parent, path.name), expected):
        raise ValueError("private directory changed before rmdir")
    os.rmdir(path.name, dir_fd=parent)
    os.fsync(parent)
    return receipt(file, data, log)


def restore(parent, file, data):
    path = Path(data["path"])
    private = private_path(data)
    if discovery.metadata(path) or not tree.match(tree.lookup(parent, private.name), data["identity"]):
        raise ValueError(f"could not safely restore {private}, keeping both names")
    tree.rename(parent, private.name, path.name)
    forget(file)


def move(parent, file, data, stream, record, log, observed):
    root = file.parent
    path = Path(data["path"])
    private = private_path(data)
    state = "moving"
    data["phase"] = state
    write_intent(file, data)
    with claims.locked(observed.renew, wait=0):
        observed.renew = None
        verify_journal(stream, record)
        ready(root, False)
        if not tree.match(tree.lookup(parent, path.name), data["identity"]):
            raise ValueError("folder replaced before rename")
        tree.rename(parent, path.name, private.name)
        try:
            if not tree.match(tree.lookup(parent, private.name), data["identity"]):
                # The source changed in the rename window. Put the moved entry back
                # only if the original name is still free.
                tree.rename(parent, private.name, path.name)
                forget(file)
                raise ValueError("moved identity mismatch, restored")
            verify_journal(stream, record)
            return finish(parent, file, data, log, observed)
        except space.ERRORS:
            if data["phase"] == "moving" and discovery.metadata(file):
                restore(parent, file, data)
            raise


def recover(parent, file, record, observed):
    preview = observed.preview
    state = "interrupted"
    data = read_intent(file, record["path"])
    observed.large = data.get("large", False) or len(data["entries"]) > scan.SCAN_ENTRIES
    original = Path(data["path"])
    private = private_path(data)
    old = tree.lookup(parent, original.name)
    moved = tree.lookup(parent, private.name)
    if tree.match(old, data["identity"]) and moved is None and data["phase"] == "moving":
        if not preview:
            forget(file)
        return "on", "original intact, retry on a later pass"
    if record["claim_id"] != data["claim_id"] or record["identity"] != data["identity"]:
        return "kept", f"changed claim, check both names including {private}"
    if moved is None and data["phase"] in ("empty", "receipt") and not tree.match(old, data["identity"]):
        if preview:
            return state, "would reconcile removal log"
        with log_stream(file.parent.parent, False) as log:
            return receipt(file, data, log)
    if not tree.match(moved, data["identity"]) or data["phase"] == "receipt":
        return state, f"ambiguous names, inspect {private}"
    if old is not None and data["phase"] == "moving":
        return state, f"restore conflict, keeping both names including {private}"
    with log_stream(file.parent.parent, preview) as log:
        try:
            return finish(parent, file, data, log, observed)
        except space.ERRORS:
            if not preview and data["phase"] == "moving":
                restore(parent, file, data)
            raise


def inspect_claim(home, path, source, problems, cache, stream, file, observed):
    preview = observed.preview
    state = "checking"
    record = source["claim"]
    keep, _ = discovery.keep_list()
    row = scan.inspect_folder(home, path, source, keep, problems, cache, held=stream, observed=observed)
    if row["group"] != "candidate":
        state = "kept"
        return state, row["reason"]
    with tree.open_parent(path) as parent, log_stream(home, preview) as log:
        entries = observed.entries
        if tree.snapshot(parent, path, row["identity"], observed.poll) != entries:
            raise ValueError("contents changed during eligibility check")
        before = space.free_kb(path.parent)
        if before is None:
            raise ValueError("cannot measure free space before removal")
        observed.poll()
        if preview:
            return state, "would remove " + row["reason"] + ", size " + space.amount(row["size_kb"])
        data = dict(path=str(path), identity=row["identity"], claim_id=record["claim_id"],
                    rule=row["reason"], before_kb=before, entries=entries, id=uuid.uuid4().hex,
                    size_kb=row["size_kb"], large=observed.large)
        return move(parent, file, data, stream, record, log, observed)


def inspect_one(home, path, observed):
    root = home / "disk-claims"
    file = root / (claims.journal_name(path) + ".intent")
    found, problems = {}, discovery.Problems()
    discovery.recorded(home, found, problems)
    discovery.watched(home, problems)
    source = found.get(path, {})
    if "claim" not in source:
        raise ValueError("claim unavailable, inspect disk scan warnings")
    if any(path in other.parents for other in found):
        source["nested"] = True
    with claims.journal(home, path, False) as stream:
        record = source["claim"]
        verify_journal(stream, record)
        if discovery.metadata(file):
            problems.check_root(path)
            problems.check_record(path)
            if "manifest" in source or "nested" in source:
                raise ValueError("new manifest or nested claim")
            with tree.open_parent(path) as parent:
                return recover(parent, file, record, observed)
        return inspect_claim(home, path, source, problems, space.load(root / "sizes.json"),
                             stream, file, observed)


def run_pass(home, preview=False):
    root = home / "disk-claims"
    state = switch(root)
    if not preview and state == "off":
        return []
    reports = []
    claims.DEADLINE = time.monotonic() + BUDGET
    try:
        ready(root, preview)
        lock = root / "sweep.lock"
        with (nullcontext() if preview and not discovery.metadata(lock)
              else claims.locked(lock, create=not preview, wait=0)):
            cursor = root / "sweep-last.json"
            previous = space.load(cursor)
            last = previous.get("cursor", "")
            gone = previous.get("gone", {})

            def checkpoint(defer=None):
                if not preview:
                    progress = dict(cursor=last, reports=reports, gone=gone, defer=defer)
                    save(cursor, json.dumps(progress).encode())

            found, problems = {}, discovery.Problems()
            discovery.recorded(home, found, problems)
            paths = {claims.journal_name(p): str(p) for p, source in found.items() if "claim" in source}
            pending = set()
            for intent in root.glob("*.intent"):
                claims.remaining()
                if intent.stem in paths:
                    pending.add(paths[intent.stem])
                else:
                    reports.append(f"interrupted: missing or damaged journal for {intent.name}")
            ordered = sorted(paths.values(), key=lambda n: (n <= last, n))
            # Prioritize recovery without letting an ambiguous intent starve new claims.
            next_recovery = next((name for name in ordered if name in pending), None)
            if next_recovery and next_recovery != previous.get("defer"):
                ordered.remove(next_recovery)
                ordered.insert(0, next_recovery)
            slots = 0
            for name in ordered:
                ready(root, preview)
                path = Path(name)
                last = name
                record = found[path]["claim"]
                observed = Observation(root, path, preview)
                try:
                    # A missing original is normal during recovery. Never
                    # short-circuit an intent, even for a now active claim.
                    if name not in pending:
                        if discovery.metadata(path) is None:
                            if gone.get(name) != record["claim_id"]:
                                reports.append(f"gone {ascii(name)}: claim journal retained")
                                gone[name] = record["claim_id"]
                            continue
                        gone.pop(name, None)
                        if (record["state"] == "claimed"
                                and record["until"].startswith(("job:", "session:", "date:"))
                                and claims.check(home, path, record.copy())["state"] == "claimed"):
                            continue
                    checkpoint()
                    state, reason = inspect_one(home, path, observed)
                except space.ERRORS as exc:
                    intent = root / (claims.journal_name(path) + ".intent")
                    state = "interrupted" if discovery.metadata(intent) else "kept"
                    reason = str(exc)
                reports.append(f"{state} {ascii(name)}: {ascii(reason)}")
                slots += 1
                checkpoint(name if observed.large and state == "interrupted" else None)
                if observed.large or slots >= LIMIT:
                    break
            else:
                checkpoint()
            if problems.warnings:
                reports.extend(problems.warnings)
    except space.ERRORS as exc:
        reports.append("pass skipped or stopped: " + str(exc))
    finally:
        claims.DEADLINE = None
    return reports


def main(home, action):
    root = home / "disk-claims"
    if action in ("on", "off"):
        configure(home, action)
    elif action == "_tick":
        if switch(root) == "on":
            os.nice(19)
            run_pass(home)
    elif action == "preview":
        print("Dry run. Disk sweep is", switch(root), "for", ascii(str(home)))
        if not discovery.metadata(root):
            print("No claims.")
            return
        if root.is_symlink():
            raise ValueError("linked state directory")
        for report in space.load(root / "sweep-last.json").get("reports", []):
            print("Last pass:", ascii(report))
        for report in run_pass(home, preview=True) or ["No claims to inspect this pass."]:
            print(report)
    else:
        raise ValueError("expected disk sweep [on|off]")


if __name__ == "__main__":
    try:
        if len(sys.argv) not in (2, 3):
            raise ValueError("expected disk sweep [on|off]")
        main(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) == 3 else "preview")
    except (EOFError, AttributeError, *space.ERRORS) as error:
        print("disk sweep:", error, file=sys.stderr)
        sys.exit(1)
