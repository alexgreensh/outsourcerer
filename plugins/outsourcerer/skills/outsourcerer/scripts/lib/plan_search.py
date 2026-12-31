"""Search retained task summaries and reports. Never open a job log or a stored path."""
import argparse
import json
import os
import re
import runpy
import sys
from itertools import islice
from pathlib import Path

SECRET = runpy.run_path(str(Path(__file__).with_name("secret_rules.py")))["SECRET"]
MAX_FILE = 256 * 1024
MAX_TASKS = 2000


def bounded(path, tail=False):
    try:
        if path.is_symlink() or not path.is_file():
            return ""
        with path.open("rb") as stream:
            if tail:
                stream.seek(max(0, path.stat().st_size - MAX_FILE))
            raw = stream.read(MAX_FILE + 1)
            if len(raw) > MAX_FILE:
                # Never expose a partial secret assignment across the cut.
                raw = raw[:MAX_FILE].rpartition(b"\n")[0]
            return raw.decode("utf8", "ignore")
    except OSError:
        return ""


def record(text):
    try:
        data = json.loads(text)
        return data if isinstance(data, dict) else {}
    except (ValueError, RecursionError):
        return {}


def entries(folder, pattern, limit):
    if folder.is_symlink():
        return
    try:
        with os.scandir(folder) as items:
            for item in islice(items, limit):
                if not item.is_symlink() and re.fullmatch(pattern, item.name):
                    yield Path(item.path)
    except OSError:
        return


def excerpt(value, query):
    if not isinstance(value, str) or query not in value.lower():
        return ""
    # Redact before selecting the window, including credentials that start outside it.
    clean = SECRET.sub("[REDACTED]", value)
    at = clean.lower().find(query)
    if at < 0:
        return ""
    start = max(0, at - 60)
    window = re.sub(r"[\x00-\x1f\x7f]", " ", clean[start:start + 180])
    return ("..." if start else "") + window + ("..." if len(clean) > start + 180 else "")


def search(root, repo, query):
    left = MAX_TASKS
    for pd in entries(root, r"[A-Za-z0-9_-][A-Za-z0-9_.-]{0,63}", 512):
        if not pd.is_dir():
            continue
        plan = record(bounded(pd / "plan.json"))
        if plan.get("name") != pd.name:
            continue
        if repo is not None and plan.get("repo") not in repo:
            continue
        notes = {}
        for raw in bounded(pd / "events.jsonl", tail=True).splitlines():
            event = record(raw)
            if event.get("to") in ("done", "failed", "canceled") and isinstance(event.get("task"), str):
                notes[event["task"]] = event.get("note")
        for path in entries(pd / "tasks", r"t[1-9][0-9]*\.json", 4096):
            left -= 1
            if left < 0:
                return
            task = record(bounded(path))
            tid = path.stem
            if task.get("id") != tid or task.get("plan", pd.name) != pd.name:
                continue
            folder = path.with_suffix("")
            report = folder / "report.md"
            body = "" if folder.is_symlink() else bounded(report)
            parts = (("report", body), ("closing note", task.get("result")),
                     ("closing note", notes.get(tid)), ("goal", task.get("prompt")),
                     ("goal", task.get("goal")), ("goal", plan.get("goal")), ("title", task.get("title")))
            for rank, (part, value) in enumerate(parts):
                hit = excerpt(value, query)
                if not hit:
                    continue
                state = task.get("state")
                if state not in ("todo", "running", "verifying", "held", "failed", "done", "canceled"):
                    state = "unknown"
                evidence = task.get("evidence")
                if not isinstance(evidence, str) or not evidence:
                    ev = folder / "evidence.json"
                    evidence = str(ev if not folder.is_symlink() and ev.is_file() else report if body else path)
                row = dict(id=tid, plan=pd.name, status=state, part=part, excerpt=hit,
                           evidence=re.sub(r"[\x00-\x1f\x7f]", " ", SECRET.sub("[REDACTED]", evidence)))
                yield rank, str(task.get("updated", "")), row
                break


def main():
    parser = argparse.ArgumentParser(prog="task search")
    parser.add_argument("root", type=Path)
    parser.add_argument("project")   # every checkout of this repo, one per line
    parser.add_argument("words")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    query = args.words.strip().lower()
    if not query:
        parser.error("enter some text to search for")
    hits = list(search(args.root, None if args.all else args.project.split("\n") if args.project else [], query))
    hits.sort(key=lambda x: x[1], reverse=True)
    hits.sort(key=lambda x: x[0])
    rows = [hit[2] for hit in hits[:50]]
    if args.json:
        print(json.dumps(rows))
    elif not rows:
        print("No matching tasks." if args.all or args.project else "Outside a Git project. Use task search --all.")
    else:
        for row in rows:
            print("{plan}/{id} [{status}] {part}: {excerpt}  {evidence}".format(**row))


if __name__ == "__main__":
    main()
