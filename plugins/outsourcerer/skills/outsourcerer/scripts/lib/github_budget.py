"""One FIFO and core REST allowance per GitHub host and active sign-in."""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from budget_store import locked, replace

TTL = 300
RETRY = 60
DEFER = 75


def gh(args, timeout):
    # Bound local config reads too. Kill the whole process group on timeout.
    if args[0] == "api" and os.getenv("GH_HOST"):
        args = [*args, "--hostname", os.environ["GH_HOST"]]
    proc = subprocess.Popen(["gh", *args], start_new_session=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=dict(os.environ, GH_NO_UPDATE_NOTIFIER="1"))
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            if os.name == "nt":
                proc.kill()
            else:
                os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.stdout.close()
        proc.stderr.close()
        proc.wait()
        return 124, b"", b"timed out"
    return proc.returncode, out, err


def record_path(home, timeout):
    host = (os.getenv("GH_HOST") or "github.com").lower()
    public = host == "github.com" or host.endswith(".ghe.com")
    keys = ("GH_TOKEN", "GITHUB_TOKEN") if public else ("GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN")
    identity = next((os.environ[k].encode() for k in keys if os.getenv(k)), None)
    if not identity:
        # Local gh config only. auth status would make an extra authenticated request.
        rc, user, _ = gh(["config", "get", "user", "--host", host], min(1, timeout))
        identity = user.strip().lower() if not rc and re.fullmatch(rb"[\w.-]+", user.strip()) else b""
    key = hashlib.sha256(host.encode() + b"\0" + identity).hexdigest()
    return home / "github-allowance" / (key + ".json")


def valid(rate, now):
    return (isinstance(rate, dict)
            and all(type(rate.get(k)) is int for k in ("limit", "remaining", "reset"))
            and 0 <= rate["remaining"] <= rate["limit"] and rate["limit"] > 0
            and now < rate["reset"])


def probe(now, timeout):
    rc, out, err = gh(["api", "rate_limit"], min(3, timeout))
    if rc:
        return {} if rc != 124 and b"HTTP 404" in err else None   # {}: this server has no limit
    try:
        data = json.loads(out)
        rate = data.get("rate") or data["resources"]["core"]
        if valid(rate, now):
            return {k: rate[k] for k in ("remaining", "limit", "reset")}
    except (ValueError, KeyError, TypeError, AttributeError, RecursionError):
        pass
    return None


def load(path, now):
    try:
        data = json.loads(path.read_bytes())
        if (isinstance(data, dict) and isinstance(data.get("queue"), dict)
                and all(re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", k) and type(v) is int
                        for k, v in data["queue"].items())
                and all(type(data.get(k)) is int and data[k] >= 0
                        for k in ("read_at", "next", "slots", "retry", "remaining", "reset", "limit"))
                and data["read_at"] <= now + 5 and data["retry"] <= now + RETRY + 5
                and type(data.get("cool", 0)) is int and data.get("cool", 0) <= now + RETRY + 5
                and (valid(data, data["read_at"]) or data["limit"] == data["remaining"] == 0)):
            return data
    except (FileNotFoundError, ValueError, RecursionError):
        pass
    return dict(queue={}, read_at=0, next=0, slots=0, retry=0, limit=0, remaining=0, reset=0)


def refresh(data, now, timeout, interval):
    if now < data["retry"]:
        return
    if not data["retry"] and valid(data, now) and now - data["read_at"] < TTL:
        return
    rate = probe(now, timeout)
    data["open"] = rate == {}
    if not rate:
        data["retry"] = now + RETRY
        if valid(data, now):
            data["retry"] = min(data["retry"], data["reset"])
        data["slots"] = 0
        # A long gap planned from the last reading must not delay finding out what broke.
        data["next"] = min(data["next"], now + interval)
        return
    # A routine refresh must not bring forward a sparse turn in the same window.
    if rate["reset"] != data["reset"] or rate["remaining"] > data["remaining"]:
        data.update(next=0, slots=0)
    data.update(rate, read_at=now, retry=0)


def take(data, lane, mode, now, interval):
    queue = data["queue"]
    if mode == "interactive":
        queue.pop(lane, None)
    else:
        if mode == "turn":
            # Updating a timestamp in place keeps insertion order across JSON writes.
            queue[lane] = now
            if next(iter(queue)) != lane:
                if not data.get("open"):
                    return False
        if now < data.get("cool", 0):
            return False
        if data.get("open"):
            queue.pop(lane, None)   # no limit to share, so nobody waits
            return True
        spent = valid(data, now) and data["remaining"] <= max(1, (data["limit"] + 99) // 100)
        if not data["limit"] or (data["retry"] and not spent):
            # One diagnostic turn per poll interval keeps auth and transport errors
            # visible when the endpoint gives no reading, or has stopped giving one.
            if now >= data["next"]:
                data.update(slots=1, next=now + interval)
        else:
            free = data["remaining"] - max(1, (data["limit"] + 99) // 100)
            if free <= 0 or not valid(data, now):
                return False
            if now >= data["next"]:
                # Share calls evenly across the remaining poll intervals. With
                # fewer calls than intervals, space single turns farther apart.
                seconds = data["reset"] - now
                data["slots"] = max(1, free * interval // seconds)
                data["next"] = now + max(interval, (seconds + free - 1) // free)
        if mode == "turn":
            if not data["slots"]:
                return False
            del queue[lane]
        # A branch lookup, tree or RESULT is part of this turn, but consumes
        # its own call. The reserve still applies even mid-poll.
        data["slots"] = max(0, data["slots"] - 1)
    data["remaining"] = max(0, data["remaining"] - 1)
    return True


def admit(path, lane, mode, now, interval, timeout):
    with locked(path):
        data = load(path, now)
        if mode != "interactive":
            refresh(data, now, timeout, interval)
            queue = data["queue"]
            while queue:
                first = next(iter(queue))
                if (now - queue[first] <= max(2 * interval, TTL)
                        and (path.parent.parent / "remote" / (first + ".json")).is_file()):
                    break
                del queue[first]
        allowed = take(data, lane, mode, now, interval)
        replace(path, json.dumps(data, separators=(",", ":")))
        return allowed


def diagnostic(err):
    # Only fixed messages reach the lane record, even with gh debug logging.
    for phrase in (b"Unable to read current working directory", b"timed out",
                   b"rate limit", b"secondary rate", b"abuse detection",
                   b"HTTP 429", b"HTTP 401", b"Bad credentials", b"gh auth login",
                   b"authentication", b"not logged", b"HTTP 403", b"HTTP 404",
                   b"Not Found", b"HTTP 422", b"No commit found"):
        if phrase.lower() in err.lower():
            return phrase.decode()
    return "GitHub request failed"


def main(home, lane, mode, clock, period, bound, *args):
    timeout = float(bound)
    now = int(clock)
    path = record_path(Path(home), timeout)
    try:
        if not admit(path, lane, mode, now, max(1, int(period)), timeout):
            return DEFER
    except OSError:
        if mode != "interactive":
            print("cannot update GitHub allowance", file=sys.stderr)
            return DEFER if mode == "follow" else 1
    rc, out, err = gh(["api", *args], timeout)
    if rc:
        message = diagnostic(err)
        if message in ("HTTP 429", "rate limit", "secondary rate", "abuse detection"):
            with locked(path):
                data = load(path, now)
                retry = now + RETRY
                if valid(data, now):
                    retry = min(retry, data["reset"])
                data.update(slots=0, retry=retry, next=retry, cool=retry)
                replace(path, json.dumps(data))
            if mode == "follow":
                return DEFER
        print(message, file=sys.stderr)
        return 1
    sys.stdout.buffer.write(out)
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
