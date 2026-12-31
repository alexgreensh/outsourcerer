"""Track actual task progress independently of launch attempts and file rewrites."""
import datetime
import json
import os
import sys
from pathlib import Path


def timestamp(task, directory, now, field="updated"):
    try:
        return int(datetime.datetime.strptime(task[field], "%Y-%m-%dT%H:%M:%SZ")
                   .replace(tzinfo=datetime.timezone.utc).timestamp())
    except (KeyError, ValueError, TypeError):
        try:
            return int((directory / "tasks" / (task["id"] + ".json")).stat().st_mtime)
        except OSError:
            return now


def observe(task, old, tasks, directory, now):
    reason = task.get("derived", task["state"])
    job = task.get("job", "")
    # Claims with no worker can alternate with failed launches and retries.
    # Only a recorded worker ends that wait.
    launching = (reason == "running" and not job) or task.get("launch_failed")
    if launching and old.get("ready_since") is not None:
        return old
    if launching:
        reason = "ready"
    if old.get("reason") == reason and old.get("job") == job:
        return old

    since = timestamp(task, directory, now)
    if reason == "ready":
        if not old and (launching or (task.get("attempts") and not task.get("jobs"))):
            since = timestamp(task, directory, now, "created")
        for dep in task.get("deps", []):
            if dep in tasks:
                since = max(since, timestamp(tasks[dep], directory, now))
    if old:
        since = max(since, old["last_progress"])
    return {"reason": reason, "job": job, "last_progress": min(now, since),
            "ready_since": min(now, since) if reason == "ready" else None}


def evaluate(directory, now, limit, reserved=False):
    path = directory / "task-clocks.json"
    tasks = {t["id"]: t for t in json.load(sys.stdin.buffer)}
    try:
        previous = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        previous = {}
    clocks = {key: observe(t, previous.get(key, {}), tasks, directory, now)
              for key, t in tasks.items()}
    if reserved:
        for key, task in tasks.items():
            if task.get("derived") == "ready":
                clocks[key] = dict(clocks[key], ready_since=now)
    if clocks != previous:
        temp = path.with_suffix(".%s.new" % os.getpid())
        temp.write_text(json.dumps(clocks) + "\n", encoding="utf-8")
        os.replace(temp, path)
    due = [key for key, t in tasks.items() if not reserved and t.get("derived") == "ready"
           and now - clocks[key]["ready_since"] >= limit]
    print(",".join(due[:6]))


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    evaluate(Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), "reserved" in sys.argv[4:])
