"""Read only the rollout named by this job's native thread.started event."""
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path


def read(path):
    return json.loads(path.read_bytes())


def count(n):
    if type(n) is not int or n < 0:
        raise ValueError("missing or invalid token count")
    return n


def pair(row, key="in_tokens"):
    return count(row.get(key)), count(row.get("out_tokens" if key == "in_tokens" else "output_tokens"))


def task_paths(pd):
    with os.scandir(pd / "tasks") as entries:
        for entry in entries:
            if entry.name.startswith("t") and entry.name.endswith(".json"):
                yield Path(entry.path)


def task_usage(pd, cache):
    """Only decode changed tasks. Keep job references, never task text."""
    index = cache.setdefault("tasks", {})
    for path in task_paths(pd):
        stat = path.stat()
        stamp = [stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns]
        entry = index.get(path.name)
        if not entry or entry[0] != stamp:
            task = read(path)
            if task["id"] != path.stem:
                raise ValueError("wrong task id")
            entry = [stamp, {k: task[k] for k in ("id", "jobs", "job", "state") if k in task}]
            index[path.name] = entry
        yield entry[1]


def ledger_usage(path, jobs, cache):
    """Verify the previous boundary before reading an append or rebuilding after replacement."""
    if not jobs or not path.exists():
        return {}
    prior = cache.get("ledger", {})
    offset = prior.get("offset", 0)
    receipts = prior.get("receipts", {})

    def totals():
        return {j: n for j, n in receipts.items() if j in jobs and n is not None and n >= 0}

    stat = path.stat()
    if (prior.get("key") == [stat.st_dev, stat.st_ino] and jobs <= receipts.keys()
            and offset == stat.st_size and prior.get("mtime") == stat.st_mtime_ns
            and prior.get("ctime") == stat.st_ctime_ns):
        return totals()
    with path.open("rb") as stream:
        stat = os.fstat(stream.fileno())
        key = [stat.st_dev, stat.st_ino]

        def boundary(pos):
            stream.seek(max(0, pos - 512))
            return hashlib.sha256(stream.read(min(pos, 512))).hexdigest()

        if (prior.get("key") != key or jobs - receipts.keys() or offset > stat.st_size
                or offset == stat.st_size
                or boundary(offset) != prior.get("boundary")):
            offset = 0
            receipts = dict.fromkeys(jobs)
        stream.seek(offset)
        for line in stream:
            if not line.endswith(b"\n"):
                raise ValueError("incomplete ledger receipt")
            row = json.loads(line)
            job = row.get("run_id")
            if job in receipts and row.get("verb") != "fallback":
                try:
                    receipts[job] = count(receipts[job] or 0) + sum(pair(row))
                except ValueError:
                    receipts[job] = -1
        offset = stream.tell()
        cache["ledger"] = dict(key=key, offset=offset, mtime=stat.st_mtime_ns, ctime=stat.st_ctime_ns,
                               boundary=boundary(offset), receipts=receipts)
        return totals()


def live_meter(jd, state):
    # Allow three default polling intervals. A delayed poll can reopen the gate.
    try:
        if not 0 <= time.time() - state["checked_at"] <= 30:
            return False
        pid = (jd / "supervisor_pid").read_text(encoding="utf-8").strip()
        start = (jd / "supervisor_pid_start.utc").read_text(encoding="utf-8").strip()
        if not re.fullmatch(r"[1-9][0-9]*", pid) or not start:
            return False
        row = subprocess.check_output(
            ["ps", "-o", "stat=,lstart=", "-p", pid], stderr=subprocess.DEVNULL,
            env=dict(os.environ, LC_ALL="C", TZ="UTC0"), timeout=3)
        status, born = row.decode("ascii").split(None, 1)
        return status[0] in "RISUD" and " ".join(born.split()) == start
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, OverflowError):
        return False


def balance(pd, tasks, current=None, own_task=None):
    """One receipt per leg. Carry belongs to the job limit only."""
    path = pd / "token-cache.json"
    try:
        cache = read(path)
    except (FileNotFoundError, ValueError):
        cache = {}
    before = json.dumps(cache)
    terminal = cache.setdefault("terminal", {})
    ids = set()
    waiting = set()
    for task in task_usage(pd, cache) if tasks is None else tasks:
        history = task.get("jobs", [])
        if not isinstance(history, list):
            raise ValueError("invalid job history")
        ids.update(history)
        if task.get("job"):
            ids.add(task["job"])
        elif task.get("state") == "running" and task["id"] != own_task:
            waiting.add(task["id"])
    if current:
        ids.add(current)
    try:
        legs = os.scandir(pd / "token-legs")
    except FileNotFoundError:
        # The first reservation creates this directory.
        if (pd / "token-legs").is_symlink():
            raise
    else:
        with legs:
            ids.update(marker.name for marker in legs)
    home = pd.parent.parent
    known = {}
    for job in ids:
        if not re.fullmatch(r"[\w-]+", job):
            raise ValueError("invalid job id")
        jd = home / "jobs" / job
        if (jd / ".token-unknown").exists() or (jd / "kill-survivors-remain").exists():
            terminal.pop(job, None)
            waiting.add(job)
            continue
        if job in terminal:
            known[job] = count(terminal[job])
            continue
        if (jd / "never-started").exists():
            terminal[job] = known[job] = 0
            continue
        receipt = jd / "tokencap.json"
        if receipt.exists():
            state = read(receipt)
            if state.get("in_tokens") is None:
                waiting.add(job)
                continue
            value = sum(pair(state))
            if state.get("final") is True:
                terminal[job] = value
            elif job != current:
                status = jd / "status"
                if ((jd / "cancel-requested").exists() or not live_meter(jd, state)
                        or not status.exists() or status.read_text(encoding="utf-8").strip() not in (
                            "running", "launching", "stalled?", "exploring?", "no-progress-writes")):
                    waiting.add(job)
            known[job] = value
    missing = ids - known.keys() - waiting
    known.update(ledger_usage(home / "ledger.jsonl", missing, cache))
    # Concurrent readers may replace an older snapshot. Each validates task
    # stamps and the ledger cursor, so a lost cache update only costs a reread.
    after = json.dumps(cache)
    if before != after:
        tmp = path.with_suffix(f".{os.getpid()}.tmp")
        tmp.write_text(after, encoding="utf-8")
        tmp.replace(path)
    return sum(known.values()), sorted((ids - known.keys()) | waiting)


def gate(pd, plan, tasks):
    cap = count(plan["token_cap"])
    total, missing = balance(pd, tasks)
    if missing:
        return f"Plan held: token usage unknown for {missing[0]}. Wait for a reading or restore its receipt."
    if total >= cap:
        return f"Plan held: {total} tokens used of {cap}. Raise --token-cap with plan start {pd.name} <same-list>."
    return ""


def events(path, state, cursor, field, final=False):
    # Leave a partial line for the next poll. Never save transcript data.
    with path.open("rb") as stream:
        if field == b"token_count":
            stat = os.fstat(stream.fileno())
            identity = [stat.st_dev, stat.st_ino]
            if state.setdefault("rollout_id", identity) != identity:
                raise ValueError("rollout replaced")
            if final and "last_usage" in state:
                start, digest = state["last_usage"]
                stream.seek(start)
                if hashlib.sha256(stream.readline()).hexdigest() != digest:
                    raise ValueError("last token reading changed")
        stream.seek(state.get(cursor, 0))
        if stream.tell() > path.stat().st_size:
            raise ValueError("token meter was truncated")
        for line in stream:
            if not line.endswith(b"\n"):
                if final:
                    raise ValueError("incomplete final usage record")
                break
            state[cursor] = stream.tell()
            if field in line:
                try:
                    event = json.loads(line)
                except (ValueError, UnicodeError):
                    if field == b"token_count":
                        raise ValueError("unreadable token event") from None
                    continue
                if isinstance(event, dict):
                    if field == b"token_count" and event.get("type") == "event_msg":
                        payload = event.get("payload")
                        if isinstance(payload, dict) and payload.get("type") == "token_count" and payload.get("info"):
                            state["last_usage"] = [stream.tell() - len(line), hashlib.sha256(line).hexdigest()]
                    yield event


def measure(jd, state, sessions, final):
    if not state.get("thread"):
        for event in events(jd / "out.log", state, "log_offset", b"thread.started"):
            if event.get("type") == "thread.started":
                thread = event["thread_id"]
                if not re.fullmatch(r"[0-9a-fA-F-]{36}", thread):
                    raise ValueError("invalid thread id")
                state["thread"] = thread
                break
    if not state.get("thread"):
        return
    if "rollout" not in state:
        matches = list(sessions.glob("*/*/*/rollout-*-" + state["thread"] + ".jsonl"))
        if len(matches) != 1:
            return
        state["rollout"] = str(matches[0].relative_to(sessions))
    path = sessions / state["rollout"]
    path.resolve().relative_to(sessions.resolve())
    for event in events(path, state, "offset", b"token_count", final):
        payload = event.get("payload") or {}
        if event.get("type") != "event_msg" or not isinstance(payload, dict) or payload.get("type") != "token_count":
            continue
        info = payload.get("info")
        if info is None and isinstance(payload.get("rate_limits"), dict) and payload["rate_limits"]:
            continue
        if not isinstance(info, dict) or not info.get("total_token_usage"):
            raise ValueError("missing token usage update")
        inp, out = pair(info["total_token_usage"], "input_tokens")
        # input_tokens already includes cached_input_tokens.
        state["in_tokens"] = max(inp, state.get("in_tokens", 0))
        state["out_tokens"] = max(out, state.get("out_tokens", 0))


def save(jd, state):
    tmp = jd / "tokencap.json.tmp"
    tmp.write_text(json.dumps(state), encoding="utf-8")
    tmp.replace(jd / "tokencap.json")


def main(op, directory, root, *args):
    jd, sessions = Path(directory), Path(root)
    if op == "arm":
        cap, carry, source, plan, *refs = args
        state = dict(cap=count(int(cap or 0)), carry=count(int(carry)), resumed_from=source,
                     explicit=len(refs) > 1 and refs[1] == "explicit",
                     plan=plan, parked=False, started=time.time(), final=False)
        if state["cap"] and state["carry"] >= state["cap"]:
            raise ValueError("token cap is already exhausted")
        if not sessions.is_dir() or not os.access(sessions, os.R_OK | os.X_OK):
            raise ValueError("cx needs a readable Codex sessions folder")
    else:
        state = read(jd / "tokencap.json")
        state["checked_at"] = time.time()
        measure(jd, state, sessions, op == "finish")
        if op == "finish" and ("in_tokens" not in state or "last_usage" not in state):
            raise ValueError("no verified final usage")
        if state["plan"]:
            save(jd, state)
    total = 0
    missing = []
    if state["plan"]:
        pd = jd.parent.parent / "plans" / state["plan"]
        limit = count(read(pd / "plan.json")["token_cap"])
        own = refs[0].partition("/")[2] if op == "arm" and refs else None
        total, missing = balance(pd, None, jd.name, own)
        state.update(plan_cap=limit, plan_used=None if missing else total)
        if op == "arm":
            if set(missing) - {jd.name} or total >= limit:
                raise ValueError("plan token budget exhausted or unknown")
            legs = pd / "token-legs"
            legs.mkdir(exist_ok=True)
            save(jd, state)
            (legs / jd.name).touch(exist_ok=False)
            return
    if op == "arm":
        save(jd, state)
        return
    used = None if "in_tokens" not in state else sum(pair(state)) + state["carry"]
    state["used"] = used
    state["final"] = op == "finish"
    save(jd, state)
    # A partial plan total can prove exhaustion but never authorizes a launch.
    if used is None and (op == "finish" or time.time() - state["started"] >= 90):
        print("unknown 0 0")
    elif state["plan"] and total >= state["plan_cap"]:
        print("plan", total, state["plan_cap"])
    elif state["cap"] and used is not None and (
            not state["plan"] or used * state["plan_cap"] >= total * state["cap"]):
        print("job", used, state["cap"])
    elif state["plan"]:
        print("plan", total, state["plan_cap"])
    else:
        print("pending 0 0")


if __name__ == "__main__":
    sys.stdout.reconfigure(newline="\n")
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        sys.exit(f"Cannot verify token usage: {error}")
