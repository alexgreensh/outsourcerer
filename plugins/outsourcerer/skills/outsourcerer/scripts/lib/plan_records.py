"""Summarize retained records and decide whether a capped plan can claim another job."""
import json
import runpy
import sys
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


def usage(home, tasks):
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
    cash = weekly = Decimal(0)
    measured = known = bool(ids)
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
        # An estimate cannot establish remaining cash.
        # Keyless and local rows carry no price and take no cash. A blank price anywhere else is unknown.
        charge = amount(row.get("cost_usd") or (0 if lane in ("gm", "local") else None))
        if charge is None:
            measured = False
        else:
            cash += charge
        share = amount(row.get("weekly_pct"))
        if share is None:
            known = False
        else:
            weekly += share
    complete = receipts == ids
    return dict(jobs=len(ids), cash_usd=format(cash, "f") if complete and measured else None,
                weekly_pct=format(weekly, "f") if complete and known and not ids.intersection(
                    cost["overlapping"](windows)) else None)


def gate(plan, tasks, totals):
    if "cash_cap" not in plan:
        return ""
    cap = amount(plan["cash_cap"])
    if not cap:
        raise ValueError("invalid saved cash cap")
    name = plan["name"]
    if any(t["state"] == "running" for t in tasks):
        return f"Waiting for the running worker before using more of the ${cap} cash cap."
    if not totals["jobs"]:
        return ""
    cash = amount(totals["cash_usd"])
    if cash is None:
        return (f"Plan held: cash unknown. Check missing or estimated receipts in ledger.jsonl, "
                f"then run outsourcerer plan run {name}.")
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


def main(op, pd):
    sys.stdout.reconfigure(encoding="utf-8")
    home = pd.parent.parent
    plan = json.loads((pd / "plan.json").read_bytes())
    if op == "gate":
        if "cash_cap" not in plan:
            return
        # The caller holds the claim lock. Unreadable tasks must not drop a receipt.
        tasks = []
        for path in (pd / "tasks").glob("t*.json"):
            task = json.loads(path.read_bytes())
            if task["id"] != path.stem or task.get("plan", pd.name) != pd.name:
                raise ValueError("invalid task")
            tasks.append(task)
        print(gate(plan, tasks, usage(home, tasks)))
        return
    tasks = json.load(sys.stdin.buffer)
    missing = silent(home, plan, tasks)
    if op == "finish":
        if missing:
            print("No shared finding: " + ", ".join(missing))
        return
    totals = usage(home, tasks)
    stop = gate(plan, tasks, totals) if any(t["state"] == "todo" for t in tasks) else ""
    items = coverage(plan, tasks)
    if op == "json":
        print(json.dumps(dict(usage=totals, coverage=items, cash_hold=stop or None, without_findings=missing)))
        return
    cash = "$" + totals["cash_usd"] if totals["cash_usd"] is not None else "unknown"
    weekly = totals["weekly_pct"] + "%" if totals["weekly_pct"] is not None else "unknown"
    cap = f" (cash cap ${plan['cash_cap']})" if "cash_cap" in plan else ""
    unit = "job" if totals["jobs"] == 1 else "jobs"
    print(f"Usage: {totals['jobs']} {unit}, cash {cash}{cap}, weekly plan limit {weekly}")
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
