"""Join landing receipts to the existing ledger. Missing evidence stays unknown."""
from collections import Counter, defaultdict
import json
import math
import re


def read_rows(path):
    try:
        with path.open("rb") as stream:
            for line in stream:
                try:
                    row = json.loads(line)
                except (UnicodeError, ValueError):
                    continue
                if isinstance(row, dict):
                    yield row
    except FileNotFoundError:
        return


def read_object(path):
    try:
        obj = json.loads(path.read_bytes())
        return obj if isinstance(obj, dict) else {}
    except (ValueError, OSError):
        return {}


def name(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_./:@+-]{1,200}", value) else "unknown"


def jobs(task):
    ids = list(task.get("jobs") or []) + [task.get("job")]
    return list(dict.fromkeys(j for j in ids if isinstance(j, str) and re.fullmatch(r"[\w-]+", j)))


def attribution(home, plan, tid, job, prior):
    directory = home / "plans" / plan / "tasks"
    task = read_object(directory / (tid + ".json")) if tid else {}
    previous = [p for p in prior if p["task"] == tid] if tid else []
    used = {j for p in previous for j in p["jobs"]}
    task["job"] = job
    build = jobs(task)
    attempts = max(len(build), task.get("attempts") or 0)
    attempts = max(0, attempts - sum(p["attempts"] for p in previous))
    reviews = []
    rounds = 0
    failed_reviews = 0
    if tid:
        for path in directory.glob("t*.json"):
            review = read_object(path)
            if review.get("review_target") != tid and not (review.get("require_verdict")
                    and not review.get("review_target") and review.get("deps") == [tid]):
                continue
            ids = jobs(review)
            reviews.extend(ids)
            rounds += max(len(ids), review.get("attempts") or 0)
            failed_reviews += max(0, max(len(ids), review.get("attempts") or 0) - (review.get("state") == "done"))
    rounds = max(0, rounds - sum(p["review_rounds"] for p in previous))
    ids = [j for j in dict.fromkeys(build + reviews) if j not in used]
    failed = max(0, attempts - 1) + max(0, failed_reviews - sum(p["failed_reviews"] for p in previous))
    row = {}
    if job:
        for item in read_rows(home / "ledger.jsonl"):
            if item.get("run_id") == job and item.get("verb") != "fallback":
                row = item
    meta = read_object(home / "jobs" / job / "meta.json") if job in build else {}
    model = name(row.get("model") or meta.get("model") or task.get("model"))
    lane = name(row.get("lane") or meta.get("lane") or row.get("provider") or task.get("provider"))
    kind = name(row.get("task_class") or task.get("task_class") or task.get("shape"))
    key = str(row.get("repo_key") or "")
    verified = (job in ids and model != "unknown" and lane != "unknown"
                and row.get("model") == model and row.get("lane") == lane
                and row.get("task_class") in ("simple", "code", "agentic", "creative", "reasoning")
                and key.isdecimal())
    return dict(job=job, jobs=ids, model=model, lane=lane, kind=kind, repo_key=key if key.isdecimal() else "",
                verified_worker=verified, attempts=attempts, review_rounds=rounds, failed_tries=failed,
                failed_reviews=max(0, failed - max(0, attempts - 1)))


def number(value):
    try:
        n = float(value)
        return n if math.isfinite(n) and n >= 0 and not isinstance(value, bool) else None
    except (ValueError, TypeError, OverflowError):
        return None


def total(items):
    items = list(items)
    return sum(items) if items and None not in items else None


def cash(row):
    value = str(row.get("cost_usd", ""))
    if value.startswith("~"):
        return number(value[1:]) or None
    return number(value)


def weekly(row):
    if "weekly_pct" in row:
        return number(row["weekly_pct"])
    if row.get("lane") in ("or", "gi", "local") or (cash(row) or 0) > 0:
        return 0
    return None


def overlapping(windows):
    """A shared account delta cannot be apportioned across simultaneous jobs."""
    ambiguous = set()
    for intervals in windows.values():
        high, owner = -1, None
        for start, stop, job in sorted(intervals):
            if start < high:
                ambiguous.update((owner, job))
            if stop > high:
                high, owner = stop, job
    return ambiguous


def details(home, records):
    needed = {j for r in records for j in r["jobs"]}
    ledger = defaultdict(list)
    windows = defaultdict(list)
    for row in read_rows(home / "ledger.jsonl"):
        job = row.get("run_id")
        if not isinstance(job, str) or row.get("verb") == "fallback":
            continue
        start, duration = number(row.get("started_epoch")), number(row.get("wall_seconds"))
        if row.get("lane") in ("cc", "cx") and start is not None and duration is not None:
            windows[row["lane"]].append((start, start + duration, job))
        if job in needed:
            ledger[job].append(row)
    ambiguous = overlapping(windows)
    for r in records:
        rows = [line for j in r["jobs"] for line in (ledger[j] or [{}])]
        seconds = []
        for j in r["jobs"]:
            duration = number(ledger[j][-1].get("wall_seconds")) if ledger[j] else None
            if duration is None and ledger[j]:
                start = number(read_object(home / "jobs" / j / "meta.json").get("started"))
                end = number(ledger[j][-1].get("epoch"))
                if start is not None and end is not None and end >= start:
                    duration = end - start
            seconds.append(duration)
        item = {k: v for k, v in r.items() if k not in ("jobs", "job", "repo_key", "verified_worker", "failed_reviews")}
        share = None if ambiguous.intersection(r["jobs"]) else total(map(weekly, rows))
        if len(r["jobs"]) < r["attempts"] + r["review_rounds"]:
            rows.append({})
            seconds.append(None)
            share = None
        item.update(cash_usd=total(map(cash, rows)), wall_seconds=total(seconds),
                    estimated=any(str(x.get("cost_usd", "")).startswith("~") for x in rows),
                    weekly_share=share / 100 if share is not None else None)
        yield item


def summarize(label, items):
    counts = Counter(r["state"] for r in items)
    finished = len(items) - counts["reverted"]
    stats = {k: counts[k] for k in ("kept", "partly_rewritten", "mostly_rewritten", "followed_up",
                                    "reverted", "unknown", "cancelled")}
    stats.update(name=label, landed=len(items), finished=finished, pending=len(items) - sum(stats.values()),
                 rewritten=counts["partly_rewritten"] + counts["mostly_rewritten"],
                 estimated=any(r["estimated"] for r in items))
    for field in ("cash_usd", "wall_seconds", "attempts", "review_rounds", "failed_tries"):
        value = total(r[field] for r in items)
        stats[field] = value
        stats[field + "_each"] = value / finished if finished and value is not None else None
    share = total(r["weekly_share"] for r in items)
    stats["weekly_pct_each"] = None
    if finished < 5:
        stats["weekly_note"] = "too few to judge"
    elif share is not None:
        stats.update(weekly_share=share, weekly_pct_each=share * 100 / finished)
    return stats


def display(value, prefix=""):
    return "unknown" if value is None else prefix + format(value, ".4g")


def report(home, records, by, as_json, export):
    buckets = defaultdict(list)
    if records:
        for item in details(home, records):
            buckets[item[by]].append(item)
    groups = [summarize(label, items) for label, items in sorted(buckets.items())]
    if as_json or export:
        data = dict(by=by, groups=groups)
        if not export:
            data["changes"] = [item for items in buckets.values() for item in items]
        print(json.dumps(data, separators=(",", ":")))
        return
    if not groups:
        print("No matching landings recorded.")
        return
    table = [[by.upper(), "LANDED", "FINISHED", "KEPT 14d", "REWRITTEN", "FOLLOWED UP", "REVERTED",
              "PENDING", "UNKNOWN", "CANCELLED", "CASH/EACH", "WEEKLY PLAN/EACH"]]
    for g in groups:
        pct = g["weekly_pct_each"]
        plan = g.get("weekly_note", "unknown" if pct is None else f"~{pct:.4g}%")
        money = display(g["cash_usd_each"], "~$" if g["estimated"] else "$")
        table.append([g["name"], g["landed"], g["finished"], g["kept"], g["rewritten"], g["followed_up"],
                      g["reverted"], g["pending"], g["unknown"], g["cancelled"], money, plan])
    widths = [max(len(str(v)) for v in column) for column in zip(*table)]
    for row in table:
        print("  ".join(str(v).ljust(w) for v, w in zip(row, widths)).rstrip())
