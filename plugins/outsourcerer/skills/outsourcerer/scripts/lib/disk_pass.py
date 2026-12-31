"""Bounded disk sweep. Only inspect_folder can start removal of build output."""
from contextlib import contextmanager, nullcontext
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_own as own
import disk_lanes as lanes
import disk_remove as tree
import disk_scan as scan
import disk_space as space
import disk_sweep as claims

BUDGET = 25
LIMIT = 3
INTENT_LIMIT = 256 << 20
OFF_HINT = "Disk sweep is off. Run disk sweep own to turn on cleanup of Outsourcerer's own output."


def sync_dir(root):
    if os.name == "nt":
        return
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
    if sys.platform not in ("darwin", "linux"):
        return state
    try:
        file = root / "sweep.on"
        info = file.lstat()
        if (root.is_symlink() or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600):
            return state
        raw = space.read_bytes(file, 64)
        if raw == b"disk sweep own\n":
            state = "own"
        elif raw == b"disk sweep on\n":
            state = "on"
    except space.ERRORS:
        pass
    return state


def configure(home, action):
    root = claims.private(home / "disk-claims")
    file = root / "sweep.on"
    if action in ("own", "on"):
        if (not sys.stdin.isatty() or not sys.stdout.isatty()
                or os.tcgetpgrp(0) != os.getpgrp() or os.getenv("OUTSOURCERER_DEPTH", "0") != "0"
                or any(os.getenv(key) for key in ("OSRC_JOB_DIR", "OSRC_TASK_REF", "OSRC_PLAN_ID",
                                                   "OSRC_JOB_ID", "CLAUDECODE", "CODEX_THREAD_ID"))):
            raise ValueError("enable from a foreground terminal outside a job, agent or plan")
        tree.primitive()
        print("Enable automatic removal for", ascii(str(home)))
        if action == "own":
            confirmation = "disk sweep own"
            print("Only Outsourcerer's own eligible output can be permanently removed. "
                  "Hand claims, adopted folders and watched output stay in place.")
        else:
            confirmation = "disk sweep on"
            print("Heartbeats can permanently remove claimed, marked build output after the claim "
                  "ends and one quiet hour, including output outside watched roots.")
        print("Both scopes include clean, merged worktrees of lanes ended at least seven days ago.")
        if input(f"Type {confirmation} to confirm: ") != confirmation:
            raise ValueError("cancelled, switch unchanged")
        save(file, (confirmation + "\n").encode("ascii"))
    elif action == "off":
        save(file, b"disk sweep off\n")
    if switch(root) != action:
        raise ValueError("could not verify switch")
    print("Disk sweep", action, "for", ascii(str(home)))


def busy():
    if not hasattr(os, "getloadavg"):
        raise ValueError("load unknown, sweep unavailable")
    cores = os.cpu_count()
    limit = float(os.getenv("OSRC_MAC_LOAD_MAX_PC") or "2")
    factory_limit = float(os.getenv("OSRC_FACTORY_LOAD_MAX") or "2")
    if not all(math.isfinite(n) and n >= 0 for n in (limit, factory_limit)) or not cores:
        raise ValueError("unknown launch limit or core count")
    load = os.getloadavg()[0]
    if not math.isfinite(load) or load < 0:
        raise ValueError("load unknown")
    return load / cores > (min(limit, factory_limit) if factory_limit else limit)


def idle_priority():
    if os.nice(19) < 19:
        raise ValueError("cannot lower CPU priority")
    if sys.platform == "darwin":
        import ctypes
        # IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE
        if ctypes.CDLL(None).setiopolicy_np(0, 0, 3) == 0:
            return
    elif sys.platform == "linux":
        result = subprocess.run(["ionice", "-c", "3", "-p", str(os.getpid())],
                                timeout=claims.remaining(), stderr=subprocess.DEVNULL)
        if result.returncode == 0:
            return
    raise ValueError("cannot lower disk priority")


def admit(root):
    # Called under sweep.lock. Consume the allowance before touching a folder
    # so concurrent heartbeats and interrupted passes cannot spend it twice.
    file = root / "busy.json"
    if not busy():
        if discovery.metadata(file):
            forget(file)
        return False
    now = time.time()
    since = space.load(file).get("since")
    if type(since) not in (float, int) or not 0 < since <= now:
        save(file, json.dumps(dict(since=now)).encode())
        raise ValueError("machine busy")
    if now - since < 86400:
        raise ValueError("machine busy")
    idle_priority()
    save(file, json.dumps(dict(since=now)).encode())
    return True


def ready(root, scope, slow):
    claims.remaining()
    if scope and switch(root) != scope:
        raise ValueError("sweep off or scope changed")
    if scope and busy() and not slow:
        raise ValueError("machine busy")


class Observation:
    def __init__(self, root, path, preview, scope, slow):
        self.root = root
        self.preview = preview
        self.scope = scope
        self.slow = slow
        self.renew = root / (claims.journal_name(path) + ".renew")
        self.entries = {}
        self.large = False

    def ready(self):
        ready(self.root, None if self.preview else self.scope, self.slow)

    def poll(self):
        self.ready()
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


def check_aliases(found, path, expected):
    for other, entry in found.items():
        alias = entry.get("claim", {})
        if other != path and alias.get("state") == "claimed" and alias["identity"] == expected:
            raise ValueError("another claim holds the same folder")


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
    # After the rename, another spelling of the old name can no longer
    # acquire this inode. Catch claims published during the initial scan.
    original = Path(data["path"])
    found, problems = {}, discovery.Problems()
    discovery.recorded(root.parent, found, problems, held_path=original)
    problems.check_record(original)
    if problems.journals:
        raise ValueError("cannot verify other claims")
    check_aliases(found, original, expected)
    entries = tree.snapshot(parent, path, expected, observed.poll, prior=data["entries"])
    if (data["phase"] == "moving" and entries != data["entries"]
            or any(data["entries"].get(k) != v for k, v in entries.items())):
        raise ValueError("contents changed since intent")
    observed.entries = entries
    scan.check_open_files(path, expected, observed)
    observed.ready()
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
            observed.ready()
            verify_log(root, log)
            if not tree.match(tree.lookup(parent, path.name), expected):
                raise ValueError("private directory changed")
        count += 1

    guard()
    tree.remove_contents(parent, path, expected, entries, guard)
    data["phase"] = "empty"
    data["entries"] = {}
    write_intent(file, data)
    observed.ready()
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
        observed.ready()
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
        return observed.scope, "original intact, retry on a later pass"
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
    watched = discovery.watched(home, problems)
    source = found.get(path, {})
    if "claim" not in source:
        raise ValueError("claim unavailable, inspect disk scan warnings")
    name = str(path).casefold()  # macOS and Windows reach one folder under several spellings
    if any(name in (str(p).casefold() for p in other.parents) for other in found):
        source["nested"] = True
    with claims.journal(home, path, False) as stream:
        record = source["claim"]
        verify_journal(stream, record)
        check_aliases(found, path, record["identity"])
        if observed.scope == "own" or record.get("automatic") is True:
            own.check_scope(home, path, record, found, problems, watched if observed.scope == "own" else {})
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
    scope = switch(root)
    if not preview and scope == "off":
        return []
    if not preview:
        claims.private(root)
    elif scope == "off":
        scope = "own"
    reports = []
    claims.DEADLINE = time.monotonic() + BUDGET
    try:
        lock = root / "sweep.lock"
        with (nullcontext() if preview and not discovery.metadata(lock)
              else claims.locked(lock, create=not preview, wait=0)):
            slow = False if preview else admit(root)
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
            names = list(paths.values())
            for path, source in found.items():
                if source.get("manifest") != "worktree" or "claim" in source or slow:
                    continue
                try:
                    if not lanes.old_enough(home, source["owner"]):
                        raise ValueError("lane end less than seven days ago or unknown")
                    names.append(str(path))
                except space.ERRORS as exc:
                    if preview:
                        reports.append(f"kept {ascii(str(path))}: {ascii(str(exc))}")
            ordered = sorted(names, key=lambda n: (n <= last, n))
            # Prioritize recovery without letting an ambiguous intent starve new claims.
            next_recovery = next((name for name in ordered if name in pending), None)
            if next_recovery and next_recovery != previous.get("defer"):
                ordered.remove(next_recovery)
                ordered.insert(0, next_recovery)
            slots = 0
            for name in ordered:
                ready(root, None if preview else scope, slow)
                path = Path(name)
                last = name
                record = found[path].get("claim")
                observed = Observation(root, path, preview, scope, slow)
                try:
                    if record is None:
                        checkpoint()
                        with log_stream(home, preview):
                            state, reason = lanes.reclaim(home, path, found, problems, preview, scope)
                    elif scope == "own" and not (record.get("automatic") is True or
                                                 record.get("build_dir") is True):
                        if preview:
                            reports.append(f"kept {ascii(name)}: hand or adopted claim requires typed disk sweep on")
                        continue
                    # A missing original is normal during recovery. Never
                    # short-circuit an intent, even for a now active claim.
                    elif name not in pending:
                        if discovery.metadata(path) is None:
                            if gone.get(name) != record["claim_id"]:
                                reports.append(f"gone {ascii(name)}: claim journal retained")
                                gone[name] = record["claim_id"]
                            continue
                        gone.pop(name, None)
                        if record["state"] == "claimed" and record["until"].startswith(("job:", "session:", "date:")):
                            result = claims.check(home, path, record.copy())
                            if result["state"] == "claimed":
                                if preview:
                                    reports.append(f"kept {ascii(name)}: {result['reason']}")
                                continue
                    if record is not None:
                        checkpoint()
                        state, reason = inspect_one(home, path, observed)
                        if preview and scope == "on" and not (record.get("automatic") or record.get("build_dir")):
                            reason += " (all claims only, kept in own)"
                except space.ERRORS as exc:
                    intent = root / (claims.journal_name(path) + ".intent")
                    state = "interrupted" if discovery.metadata(intent) else "kept"
                    reason = str(exc)
                reports.append(f"{state} {ascii(name)}: {ascii(reason)}")
                slots += 1
                checkpoint(name if observed.large and state == "interrupted" else None)
                if observed.large or (not preview and slots >= (1 if slow else LIMIT)):
                    if preview:
                        for deferred in ordered[ordered.index(name) + 1:]:
                            reports.append(f"kept {ascii(deferred)}: deferred after large folder")
                    break
            else:
                checkpoint()
            if preview:
                for watched in discovery.watched(home, problems):
                    for path, marker in own.marked(home, watched, watching=True):
                        if path not in found:
                            reports.append(f"kept {ascii(str(path))}: watched {marker}, no claim")
            reports.extend(problems.warnings)
    except space.ERRORS as exc:
        reports.append("pass skipped or stopped: " + str(exc))
    finally:
        claims.DEADLINE = None
    return reports


def main(home, action):
    root = home / "disk-claims"
    if action in ("own", "on", "off"):
        configure(home, action)
    elif action == "_status":
        if switch(root) == "off":
            print(OFF_HINT)
    elif action == "_tick":
        if switch(root) != "off":
            try:
                os.nice(19)
            except PermissionError:
                pass  # Busy admission still requires proven idle priority.
            run_pass(home)
    elif action == "preview":
        scope = switch(root)
        print("Dry run.", OFF_HINT if scope == "off" else f"Disk sweep is {scope} for {ascii(str(home))}")
        if scope != "on":
            print("Previewing own output only. Other claims require typed disk sweep on.")
        if root.is_symlink():
            raise ValueError("linked state directory")
        for report in space.load(root / "sweep-last.json").get("reports", []):
            print("Last pass:", ascii(report))
        for report in run_pass(home, preview=True) or ["No claims to inspect this pass."]:
            print(report)
    else:
        raise ValueError("expected disk sweep [own|on|off]")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        if len(sys.argv) not in (2, 3):
            raise ValueError("expected disk sweep [own|on|off]")
        main(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) == 3 else "preview")
    except (EOFError, AttributeError, *space.ERRORS) as error:
        print("disk sweep:", error, file=sys.stderr)
        sys.exit(1)
