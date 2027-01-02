"""One replaceable receipt per background check. Never schedule work from here."""
import json
import os
from pathlib import Path
import re
import sys
import time
import uuid


def read(path):
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 65536:
            return {}
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def path_for(home, name):
    if re.fullmatch(r"plan/[@A-Za-z0-9_-][@A-Za-z0-9_.-]*", name):
        path = home / "plans" / name[5:] / "quiet.json"
    elif re.fullmatch(r"[a-z-]+", name):
        path = home / "heartbeat" / f"check-{name}.json"
    else:
        raise ValueError(name)
    if path.parent.is_symlink() or ("/" in name and path.parent.parent.is_symlink()):
        raise ValueError(name)
    return path


def boot_id():
    try:
        if sys.platform == "darwin":
            import ctypes
            buf = ctypes.create_string_buffer(128)
            size = ctypes.c_size_t(len(buf))
            if not ctypes.CDLL(None).sysctlbyname(b"kern.bootsessionuuid", buf, ctypes.byref(size), None, 0):
                return buf.value.decode("ascii")
        else:
            return Path("/proc/sys/kernel/random/boot_id").read_text(encoding="utf-8").strip()
    except (OSError, ValueError, AttributeError):
        pass
    return None


def owner_age(stamp):
    # A replacement may have started before sleep, with no monotonic receipt yet.
    start = stamp / 1e9
    if sys.platform == "darwin":
        import ctypes
        tv = (ctypes.c_long * 2)()
        size = ctypes.c_size_t(ctypes.sizeof(tv))
        if not ctypes.CDLL(None).sysctlbyname(b"kern.waketime", tv, ctypes.byref(size), None, 0):
            start = max(start, tv[0])
    return max(0, min(time.monotonic(), time.time() - start))


def hold_server(path):
    f = None
    try:
        import fcntl
        f = open(path, encoding="utf-8")
        # A brief reader may have opened the newly published file first.
        for attempt in range(21):
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return f
            except BlockingIOError:
                if attempt == 20:
                    raise
                time.sleep(0.01)
    except (OSError, ImportError):
        if f is not None:
            f.close()
        return None


def owner_stamp(home, name):
    env = os.environ
    if name in ("hub-refresh", "hub-limits"):
        # An exclusive lock lasts exactly as long as the server, including on Ctrl-C.
        import fcntl
        with (home / "hub/serve.json").open(encoding="utf-8") as f:
            try:
                fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return os.fstat(f.fileno()).st_mtime_ns
            return None
    if name == "watcher":
        if (home / "watchsvc/stopping").exists():
            return None
        path = home / "watchsvc/run.lock/pid"
    elif name == "disk":
        settings = home / "disk-policy/settings"
        if settings.is_file() and "OSRC_DISK_POLICY_OFF=1" in settings.read_text(encoding="utf-8").splitlines():
            return None
        path = home / "disk-policy/monitor.lock/owner"
    elif (env.get("OSRC_HEARTBEAT_DISABLED") == "1" or env.get("OSRC_FLEET_SUPERVISION") == "0"
          or env.get("OSRC_PLATFORM") == "windows"):
        return None
    elif name.startswith("plan/"):
        root = home / "plans" / name[5:]
        auto = read(root / "auto.json")
        if env.get("OSRC_PLAN_AUTO") == "0" or auto.get("finished") or auto.get("mode") not in ("on", "check", "capped"):
            return None
        path = root / "keeper.lock/owner"
    elif name in ("heartbeat", "cleanup"):
        path = home / "heartbeat/leader/owner.json"
        if not read(path).get("token"):
            return None
    else:
        return None
    return path.stat().st_mtime_ns if path.is_file() and path.stat().st_size else None


def record(home, name, token, interval, result="", timeout=0):
    # Lock replacement only. The token fences late finishers.
    import fcntl
    home = Path(home)
    path = path_for(home, name)
    if "/" not in name:
        path.parent.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        row = read(path)
        now = int(time.time())
        if result:
            if row.get("token") != token or row.get("finished") is not None:
                return
            row.update(finished=now, result=result, awake=time.monotonic())
            if not result.startswith("skipped"):
                row.pop("pending_failure", None)
        else:
            count = row.get("count", 0)
            try:
                owner = owner_stamp(home, name)
            except OSError:
                owner = None
            boot = boot_id()
            # Starting again cannot extend the last completion deadline.
            same_owner = (boot, owner) == (row.get("boot"), row.get("owner"))
            awake = row.get("awake") if same_owner else None
            failed = row.get("pending_failure") or row.get("result") == "failed"
            if awake is None:
                awake = time.monotonic() - (owner_age(owner) if owner and boot else 0)
            row = dict(boot=boot, owner=owner, awake=awake,
                       name=name, token=token, started=now, finished=None, result="started",
                       interval=float(interval), timeout=int(timeout),
                       count=min(999999, 1 + (count if isinstance(count, int) else 0)))
            if same_owner and failed and name in ("hub-refresh", "hub-limits"):
                row["pending_failure"] = True
        tmp = path.with_suffix(".new")
        if tmp.exists() or tmp.is_symlink():
            tmp.unlink()
        with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                               0o600), "w", encoding="utf-8") as stream:
            json.dump(row, stream)
        os.replace(tmp, path)
    finally:
        os.close(fd)


class Check:
    def __init__(self, home, name, interval, timeout=0, on_error=None):
        self.on_error = on_error
        self.args = home, name, uuid.uuid4().hex, interval
        self.timeout = timeout
        self.result = "nothing found"

    def write(self, result):
        try:
            record(*self.args, result, self.timeout)
        except (OSError, ValueError, ImportError):
            pass  # Monitoring must never prevent the job.

    def __enter__(self):
        self.write("")
        return self

    def __exit__(self, kind, exc, trace):
        if kind is None or isinstance(exc, Exception):
            self.write("failed" if kind else self.result)
            if kind and self.on_error:
                self.on_error(exc)
                return True


def warning(home):
    home = Path(home)
    boot, now = boot_id(), time.monotonic()
    if not boot:
        return ""
    problems = []
    for pattern in ("heartbeat/check-*.json", "plans/*/quiet.json"):
        for path in sorted(home.glob(pattern)):
            row = read(path)
            try:
                name = row["name"]
                if path_for(home, name) != path or not row["boot"] or not row["owner"]:
                    continue
                owner = owner_stamp(home, name)
                if not owner:
                    continue
                if owner != row["owner"]:
                    # A replacement owner gets a full first pass. Monotonic time excludes sleep.
                    age = owner_age(owner)
                elif boot != row["boot"]:
                    continue
                elif row.get("pending_failure"):
                    problems.append("failed: " + name)
                    continue
                elif row["finished"] is not None and row["result"].startswith("failed"):
                    problems.append("failed: " + name + row["result"][6:])
                    continue
                else:
                    age = now - row["awake"]
                if age > row["interval"] + row["timeout"]:
                    problems.append("overdue: " + name)
            except (KeyError, AttributeError, TypeError, ValueError, OverflowError, OSError, ImportError):
                continue
    return "Background check " + ", ".join(problems[:5]) if problems else ""


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    home, action, *args = sys.argv[1:]
    if action == "warning":
        line = warning(home)
        if line:
            print(line)
    elif action == "start":
        token = uuid.uuid4().hex
        record(home, args[0], token, args[1], timeout=args[2])
        print(token)
    else:
        record(home, args[0], args[1], 0, args[2])
