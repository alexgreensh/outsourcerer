"""Read only the rollout named by this job's native thread.started event."""
import json
import os
import re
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


def balance(pd, tasks, current=None):
    """One receipt per leg. Carry belongs to the job limit only."""
    ids = set()
    waiting = []
    for task in tasks:
        history = task.get("jobs", [])
        if not isinstance(history, list):
            raise ValueError("invalid job history")
        ids.update(history)
        if task.get("job"):
            ids.add(task["job"])
        elif task.get("state") == "running" and not current:
            waiting.append(task["id"])
    if current:
        ids.add(current)
    for marker in (pd / "token-legs").glob("*"):
        ids.add(marker.name)
    home = pd.parent.parent
    known = {}
    for job in ids:
        if not re.fullmatch(r"[\w-]+", job):
            raise ValueError("invalid job id")
        path = home / "jobs" / job / "tokencap.json"
        if (path.parent / ".token-unknown").exists():
            waiting.append(job)
        elif path.exists():
            state = read(path)
            if state.get("in_tokens") is not None:
                known[job] = sum(pair(state))
            elif not state.get("parked"):
                waiting.append(job)
    missing = ids - known.keys() - set(waiting)
    ledger = home / "ledger.jsonl"
    if missing and ledger.exists():
        with ledger.open("rb") as stream:
            for line in stream:
                row = json.loads(line)
                job = row.get("run_id")
                if job in missing and row.get("verb") != "fallback":
                    try:
                        known[job] = known.get(job, 0) + sum(pair(row))
                    except ValueError:
                        waiting.append(job)
    return sum(known.values()), sorted((ids - known.keys()) | set(waiting))


def gate(pd, plan, tasks):
    cap = count(plan["token_cap"])
    total, missing = balance(pd, tasks)
    if missing:
        return f"Plan held: token usage unknown for {missing[0]}. Wait for a reading or restore its receipt."
    if total >= cap:
        return f"Plan held: {total} tokens used of {cap}. Raise --token-cap with plan start {pd.name} <same-list>."
    return ""


def events(path, state, cursor, field):
    # Leave a partial line for the next poll. Never save transcript data.
    with path.open("rb") as stream:
        stream.seek(state.get(cursor, 0))
        if stream.tell() > path.stat().st_size:
            raise ValueError("token meter was truncated")
        for line in stream:
            if not line.endswith(b"\n"):
                break
            state[cursor] = stream.tell()
            if field in line:
                try:
                    event = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if isinstance(event, dict):
                    yield event


def measure(jd, state, sessions):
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
    for event in events(path, state, "offset", b"token_count"):
        payload = event.get("payload") or {}
        if event.get("type") != "event_msg" or not isinstance(payload, dict) or payload.get("type") != "token_count":
            continue
        info = payload.get("info")
        if not info:
            continue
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
        cap, carry, source, plan = args
        state = dict(cap=count(int(cap or 0)), carry=count(int(carry)), resumed_from=source,
                     plan=plan, parked=False, started=time.time())
        if state["cap"] and state["carry"] >= state["cap"]:
            raise ValueError("token cap is already exhausted")
        if not sessions.is_dir() or not os.access(sessions, os.R_OK | os.X_OK):
            raise ValueError("cx needs a readable Codex sessions folder")
    else:
        state = read(jd / "tokencap.json")
        measure(jd, state, sessions)
        if state["plan"]:
            save(jd, state)
    total = 0
    missing = []
    if state["plan"]:
        pd = jd.parent.parent / "plans" / state["plan"]
        limit = count(read(pd / "plan.json")["token_cap"])
        tasks = [read(p) for p in (pd / "tasks").glob("t*.json")]
        total, missing = balance(pd, tasks, jd.name)
        state.update(plan_cap=limit, plan_used=None if missing else total)
        if op == "arm":
            if set(missing) - {jd.name} or total >= limit:
                raise ValueError("plan token budget exhausted or unknown")
            legs = pd / "token-legs"
            legs.mkdir(exist_ok=True)
            (legs / jd.name).touch()
    if op == "arm":
        save(jd, state)
        return
    used = None if "in_tokens" not in state else sum(pair(state)) + state["carry"]
    state["used"] = used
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
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        sys.exit(f"Cannot verify token usage: {error}")
