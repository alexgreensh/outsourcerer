"""Summarize retained records and decide whether a capped plan can claim another job."""
import json
import re
import runpy
import sys
import time
from collections import defaultdict
from decimal import Decimal, InvalidOperation
from pathlib import Path

cost = runpy.run_path(str(Path(__file__).with_name("survival_cost.py")))


def amount(value):
    try:
        n = Decimal(str(value))
        if n.is_finite() and n >= 0 and -30 <= n.adjusted() <= 30:
            return n
    except InvalidOperation:
        pass
    return None


RECEIPT_GRACE = 60


def recent_end(home, job):
    path = home / "jobs" / job / "status"
    try:
        age = time.time() - path.stat().st_mtime
        return 0 <= age < RECEIPT_GRACE and path.read_text(encoding="utf-8").strip() in (
            "done", "done?", "failed", "blocked", "permission-blocked", "timeout",
            "wedged", "interrupted", "canceled")
    except (OSError, UnicodeError):
        return False


def usage(home, tasks, plan=None):
    plan = plan or {}
    ids = set()
    for task in tasks:
        history = task.get("jobs", [])
        if not isinstance(history, list):
            raise ValueError("invalid job history")
        jobs = cost["jobs"](task)
        if any(job not in jobs for job in history) or (task.get("job") and task["job"] not in jobs):
            raise ValueError("invalid job id")
        ids.update(jobs)
    receipts = set()
    windows = defaultdict(list)
    charges = defaultdict(Decimal)
    uncertain = set()
    weekly = Decimal(0)
    known = bool(ids)
    for row in cost["read_rows"](home / "ledger.jsonl") if ids else ():
        job = row.get("run_id")
        if not isinstance(job, str) or row.get("verb") == "fallback":
            continue
        lane = row.get("lane")
        if lane in ("cx", "cc"):
            start, duration = amount(row.get("started_epoch")), amount(row.get("wall_seconds"))
            if start is not None and duration is not None:
                windows[lane].append((start, start + duration, job))
        if job not in ids:
            continue
        receipts.add(job)
        price = row.get("cost_usd")
        if price in (None, "") and row.get("billing") in ("subscription", "free"):
            price = 0
        charge = amount(price)
        if charge is None:
            uncertain.add(job)
        else:
            charges[job] += charge
        share = amount(row.get("weekly_pct"))
        if share is None:
            known = False
        else:
            weekly += share
    # A manual entry is the whole job's price. A complete receipt takes precedence.
    entered, waiting, unknown = {}, [], []
    for job in sorted((ids - receipts) | uncertain):
        actual = amount(plan.get("job_costs", {}).get(job))
        if actual is not None:
            charges[job] = actual
            entered[job] = format(actual, "f")
        elif job not in receipts and recent_end(home, job):
            waiting.append(job)
        else:
            unknown.append(job)
    cash = None if not ids or unknown or waiting else format(sum(charges.values()), "f")
    return dict(jobs=len(ids), cash_usd=cash, recorded_costs=entered, waiting_jobs=waiting,
                unpriced_jobs=unknown,
                weekly_pct=format(weekly, "f") if receipts == ids and known and not ids.intersection(
                    cost["overlapping"](windows)) else None)


def gate(plan, tasks, totals):
    if "cash_cap" not in plan:
        return ""
    cap = amount(plan["cash_cap"])
    if not cap:
        raise ValueError("invalid saved cash cap")
    name = plan["name"]
    if any(t["state"] in ("running", "verifying") for t in tasks):
        return f"Waiting for the running worker before using more of the ${cap} cash cap."
    if not totals["jobs"]:
        return ""
    cash = Decimal(totals["cash_usd"]) if totals["cash_usd"] is not None else None
    if cash is None:
        if totals["waiting_jobs"] and not totals["unpriced_jobs"]:
            return f"Waiting for the receipt for {totals['waiting_jobs'][0]} (up to {RECEIPT_GRACE} seconds)."
        job = totals["unpriced_jobs"][0]
        return (f"Plan held: cash unknown for {job}. Record the actual dollars with "
                f"outsourcerer plan cost {name} {job} <amount>, then run outsourcerer plan run {name}.")
    if cash >= cap:
        return (f"Plan held: ${cash} spent, cash cap ${cap}. Raise it with "
                f"outsourcerer plan start {name} <same-list> --cash-cap <higher-amount>.")
    return ""


def coverage(plan, tasks):
    if not plan.get("items"):
        return None
    states = {}
    for task in tasks:
        # plan start reuses the first task with this key.
        states.setdefault(task.get("title"), task.get("state"))
    assigned, finished = set(), set()
    for key, items in plan["covers"].items():
        if key in states:
            assigned.update(items)
        if states.get(key) == "done":
            finished.update(items)
    return dict(covered=len(assigned), finished=len(finished), total=len(plan["items"]))


def silent(home, plan, tasks):
    group = plan.get("finding_group")
    if not group or plan.get("share", "off") == "off" or not tasks:
        return []
    if any(t.get("state") not in ("done", "canceled") for t in tasks):
        return []
    findings = runpy.run_path(str(Path(__file__).with_name("findings.py")))
    try:
        folder = findings["checked_dir"](home, group)
        posters = {r["from"] for r in findings["records"](folder / "posts.jsonl")
                   if findings["valid_post"](r)}
    except (OSError, ValueError):
        return None
    missing = []
    for task in tasks:
        if task.get("state") != "done" or task.get("share") == "off":
            continue
        for job in cost["jobs"](task):
            marker = home / "jobs" / job / "finding-group"
            try:
                bound = (not marker.parent.is_symlink() and not marker.is_symlink()
                         and marker.is_file() and marker.read_text(encoding="utf-8").strip() == group)
            except (OSError, UnicodeError):
                continue
            if bound and job not in posters:
                missing.append(f"{task.get('title') or task['id']} ({job})")
    return missing


def record(plan, home, tasks, job, value):
    if not re.fullmatch(r"(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)", value) or amount(value) is None:
        sys.exit("Enter the actual cost in dollars, zero or more, for example 0.25.")
    if not any(job in cost["jobs"](t) for t in tasks):
        sys.exit("That job does not belong to this plan. Check plan status.")
    if any(t.get("job") == job and t["state"] in ("running", "verifying") for t in tasks):
        sys.exit("Wait for this job to finish before recording its cost.")
    totals = usage(home, tasks, plan)
    if job in totals["waiting_jobs"]:
        sys.exit("Waiting for the receipt. Check plan status in a minute.")
    if job not in totals["unpriced_jobs"] and job not in totals["recorded_costs"]:
        sys.exit("This job already has a measured price.")
    plan.setdefault("job_costs", {})[job] = format(amount(value), "f")
    print(json.dumps(plan))


def main(op, pd):
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    home = pd.parent.parent
    plan = json.loads((pd / "plan.json").read_bytes())
    if op in ("gate", "cost"):
        if op == "gate" and "cash_cap" not in plan and "token_cap" not in plan:
            return
        # The caller holds the claim lock. Unreadable tasks must not drop a receipt.
        tasks = []
        for path in (pd / "tasks").glob("t*.json"):
            task = json.loads(path.read_bytes())
            if task["id"] != path.stem or task.get("plan", pd.name) != pd.name:
                raise ValueError("invalid task")
            tasks.append(task)
        if op == "cost":
            return record(plan, home, tasks, *sys.argv[3:])
        if "token_cap" in plan:
            meter = runpy.run_path(str(Path(__file__).with_name("tokencap.py")))
            reason = meter["gate"](pd, plan, tasks)
            if reason:
                print(reason)
                return
        if "cash_cap" in plan:
            print(gate(plan, tasks, usage(home, tasks, plan)))
        return
    tasks = json.load(sys.stdin.buffer)
    missing = silent(home, plan, tasks)
    if op == "finish":
        if missing:
            print("No shared finding: " + ", ".join(missing))
        return
    totals = usage(home, tasks, plan)
    stop = gate(plan, tasks, totals) if any(t["state"] == "todo" for t in tasks) else ""
    if "token_cap" in plan:
        meter = runpy.run_path(str(Path(__file__).with_name("tokencap.py")))
        used, unknown = meter["balance"](pd, tasks)
        totals.update(token_cap=plan["token_cap"], tokens_used=None if unknown else used,
                      unknown_token_jobs=unknown)
    items = coverage(plan, tasks)
    if op == "json":
        print(json.dumps(dict(usage=totals, coverage=items, cash_hold=stop or None, without_findings=missing)))
        return
    cash = "$" + totals["cash_usd"] if totals["cash_usd"] is not None else "unknown"
    weekly = totals["weekly_pct"] + "%" if totals["weekly_pct"] is not None else "unknown"
    cap = f" (cash cap ${plan['cash_cap']})" if "cash_cap" in plan else ""
    unit = "job" if totals["jobs"] == 1 else "jobs"
    print(f"Usage: {totals['jobs']} {unit}, cash {cash}{cap}, weekly plan limit {weekly}")
    if "token_cap" in plan:
        print(f"Tokens: {'unknown' if unknown else used}/{plan['token_cap']}")
    for job, value in totals["recorded_costs"].items():
        print(f"Recorded cost for {job}: ${value}")
    if not stop and totals["waiting_jobs"]:
        print("Waiting for the receipt for " + ", ".join(totals["waiting_jobs"]))
    if not stop and totals["unpriced_jobs"]:
        print("Unknown price for " + ", ".join(totals["unpriced_jobs"]))
    if stop:
        print(stop)
    if items:
        print("Items: {covered}/{total} covered, {finished}/{total} finished".format(**items))
    if missing:
        print("No shared finding: " + ", ".join(missing))


if __name__ == "__main__":
    try:
        main(sys.argv[1], Path(sys.argv[2]))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError):
        sys.exit("Cannot read the plan or its receipts. Check plan status and ledger.jsonl.")
