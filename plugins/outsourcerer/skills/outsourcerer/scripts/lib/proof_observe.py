"""Local report-only proof history. Never writes a gate, a task or a checkout."""
import argparse
import fnmatch
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

DAY = 86400
RETIRE_AFTER = 30
RETIRE_AGE = 30 * DAY
RULE_FILE = ".outsourcerer/guards/.proof-checks.json"
SHA = re.compile(r"(?:[a-f0-9]{40}|[a-f0-9]{64})")
HANDINS = ("ship", "ready", "contract", "handin")
REASONS = {
    "missing": "no code check", "failed": "proof failed", "contract": "ship contract failed",
    "stale": "proof for another checkout, base or head", "summary": "check reported failures",
    "dirty": "checkout dirty or head moved", "guards": "guard findings",
    "pending": "no hand-in yet", "cancelled": "check runner stopped", "stopped": "lane stopped",
    "interrupted": "worker stopped before verification", "forced": "completed by hand without a check",
    "124": "check timed out", "125": "check unavailable",
}


def history(home):
    root = Path(home) / "proof"
    root.mkdir(parents=True, exist_ok=True)
    path = root / "observations.sqlite3"
    if path.is_symlink():
        raise ValueError("refusing a linked history file")
    db = sqlite3.connect(path, timeout=2)
    db.row_factory = sqlite3.Row
    db.executescript("""
        CREATE TABLE IF NOT EXISTS observations(
          id INTEGER PRIMARY KEY, ts INTEGER, seen INTEGER, stage TEXT, subject TEXT, job TEXT,
          head TEXT, base TEXT, result TEXT, verdict TEXT, reasons TEXT, checks TEXT,
          review TEXT DEFAULT 'unreviewed',
          UNIQUE(stage,subject,job,head,base,result,reasons));
        CREATE INDEX IF NOT EXISTS by_time ON observations(ts);
        CREATE TABLE IF NOT EXISTS hits(
          rule TEXT, head TEXT, fired INTEGER, evaluated_at INTEGER, PRIMARY KEY(rule,head));
    """)
    # Older heads have no reliable age. Start their clock at migration.
    if not any(row[1] == "evaluated_at" for row in db.execute("PRAGMA table_info(hits)")):
        with db:
            db.execute("BEGIN IMMEDIATE")
            if not any(row[1] == "evaluated_at" for row in db.execute("PRAGMA table_info(hits)")):
                db.execute("ALTER TABLE hits ADD COLUMN evaluated_at INTEGER")
                db.execute("UPDATE hits SET evaluated_at=?", (int(time.time()),))
    return db


def git(directory, *args):
    return subprocess.run(["git", "--no-replace-objects", "-C", directory, *args],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          check=True, timeout=5).stdout


def blob(directory, sha, path):
    entry = git(directory, "ls-tree", "--full-tree", "-z", sha, "--", path)
    if not entry:
        return None
    if (not entry.startswith((b"100644 blob ", b"100755 blob "))
            or entry.split(b"\t", 1)[1] != path.encode() + b"\0"):
        raise ValueError("check requires a regular file")
    oid = entry.split(b"\t", 1)[0].split()[-1].decode("ascii")
    if int(git(directory, "cat-file", "-s", oid)) > 262144:
        raise ValueError("check file exceeds 256 KiB")
    return git(directory, "cat-file", "blob", oid).decode("utf-8")


def rules_at(directory, base):
    raw = blob(directory, base, RULE_FILE)
    rules = [] if raw is None else json.loads(raw)
    if not isinstance(rules, list) or len(rules) > 20:
        raise ValueError("expected up to 20 rules")
    for rule in rules:
        if not isinstance(rule, dict) or set(rule) != {"trigger", "check", "incident"}:
            raise ValueError("expected trigger, check and incident")
        if not all(isinstance(v, str) and 0 < len(v.strip()) <= 300 and v.isprintable()
                   for v in rule.values()):
            raise ValueError("invalid rule text")
        kind, _, spec = rule["check"].partition(":")
        if not spec or kind not in ("changed", "contains"):
            raise ValueError("expected changed:glob or contains:path:text")
        if kind == "contains":
            path, _, text = spec.partition(":")
            if not path or not text or path.startswith(("/", ":")) or ".." in path.split("/"):
                raise ValueError("invalid contains check")
    return rules


def retired_rules(db, key=None):
    query = "SELECT rule FROM hits"
    args = []
    if key is not None:
        query += " WHERE rule=?"
        args.append(key)
    query += " GROUP BY rule HAVING count(*)>=? AND sum(fired)=0 AND min(evaluated_at)<=?"
    return db.execute(query, (*args, RETIRE_AFTER, int(time.time()) - RETIRE_AGE))


def retired(db, key):
    return retired_rules(db, key).fetchone() is not None


def evaluate(db, directory, base, head):
    rules = rules_at(directory, base)
    if not rules:
        git(directory, "cat-file", "-e", head + "^{commit}")
        return []
    # Keep deletions as triggers, but deleting a matching test cannot satisfy changed:.
    diff = git(directory, "diff", "--no-relative", "--no-ext-diff", "--no-textconv", "--no-renames",
               "--name-status", "-z", base + "..." + head, "--").decode("utf-8", "replace")
    fields = diff.split("\0")
    paths = list(zip(fields[::2], fields[1::2]))
    # Identical rules on unrelated projects must not retire one another.
    origin = git(directory, "log", "-1", "--format=%H", base, "--", ":(top)" + RULE_FILE).strip().decode()
    checks = []
    for rule in rules:
        key = json.dumps([origin, rule], sort_keys=True)
        triggered = not retired(db, key) and any(fnmatch.fnmatchcase(p, rule["trigger"]) for _, p in paths)
        fired = False
        if triggered:
            kind, _, spec = rule["check"].partition(":")
            if kind == "changed":
                fired = not any(s != "D" and fnmatch.fnmatchcase(p, spec) for s, p in paths)
            else:
                path, _, text = spec.partition(":")
                fired = text not in (blob(directory, head, path) or "")
        checks.append((key, rule, triggered, fired))
    return checks


def record(db, stage, subject, directory, head, base, result, job=""):
    problems = []
    outcomes = []
    if not SHA.fullmatch(head):
        problems.append("head unavailable")
    if not SHA.fullmatch(base):
        problems.append("pinned base unavailable")
    if not problems and not directory:
        problems.append("checkout unavailable")
    if not problems:
        try:
            outcomes = evaluate(db, directory, base, head)
        except (ValueError, OSError, subprocess.SubprocessError, RecursionError):
            problems.append("cannot read base checks or diff")
    # All git work precedes the short writer transaction. One eligible head counts once,
    # even across retries or simultaneous readers of a lane.
    db.execute("BEGIN IMMEDIATE")
    if stage == "handin" and result == "missing" and head and base and job:
        last = db.execute("""SELECT result FROM observations WHERE subject=? AND head=? AND job=?
                          AND base=? AND stage IN ('contract','probe') ORDER BY seen DESC,id DESC LIMIT 1""",
                          (subject, head, job, base)).fetchone()
        if last:
            result = last[0]
            if result == "0":
                db.commit()
                return  # The same successful contract already counted this hand-in.
    if result != "0":
        problems.append(REASONS.get(result, "check exit " + result))
    checks = []
    for key, rule, triggered, fired in outcomes:
        if not fired and retired(db, key):
            status = "retired"
        else:
            status = "miss" if fired else "pass" if triggered else "unmatched"
            if stage in HANDINS:
                db.execute("""INSERT INTO hits VALUES(?,?,?,?) ON CONFLICT(rule,head)
                              DO UPDATE SET fired=1 WHERE excluded.fired=1 AND hits.fired=0""",
                           (key, head, int(fired), int(time.time())))
            if fired:
                problems.append("incident " + rule["incident"] + " requires " + rule["check"])
        checks.append(dict(rule, status=status))

    verdict = "passed"
    if problems:
        verdict = "flagged"
    values = (stage, subject, job, head, base, result, verdict, json.dumps(problems), json.dumps(checks))
    now = time.time_ns()
    db.execute("""INSERT INTO observations(ts,seen,stage,subject,job,head,base,result,verdict,reasons,checks)
                  VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(stage,subject,job,head,base,result,reasons)
                  DO UPDATE SET seen=excluded.seen""", (now // 10**9, now, *values))
    if db.execute("SELECT changes()").fetchone()[0] != 1:
        raise ValueError("observation was not saved")
    db.commit()


def mark(db, number, label):
    row = db.execute("SELECT stage,verdict FROM observations WHERE id=?", (number,)).fetchone()
    if not row or row["stage"] not in HANDINS or row["verdict"] != "flagged":
        raise ValueError("choose a flagged hand-in ID from proof report")
    db.execute("UPDATE observations SET review=? WHERE id=?", (label, number))
    if db.execute("SELECT changes()").fetchone()[0] != 1:
        raise ValueError("review was not saved")
    db.commit()
    saved = db.execute("SELECT review FROM observations WHERE id=?", (number,)).fetchone()[0]
    if saved != label:
        raise ValueError("review changed concurrently")
    print(f"#{number} {saved}")


def report(db, days, as_json):
    now = int(time.time())
    start = db.execute("SELECT min(ts) FROM observations").fetchone()[0]
    rows = []
    for record in db.execute("SELECT * FROM observations WHERE ts>=? ORDER BY id", (now - days * DAY,)):
        row = dict(record)
        for field in ("reasons", "checks"):
            row[field] = json.loads(row[field])
        rows.append(row)
    handins = [row for row in rows if row["stage"] in HANDINS]
    flags = [row for row in handins if row["verdict"] == "flagged"]
    false = sum(row["review"] == "false-alarm" for row in flags)
    real = sum(row["review"] == "real" for row in flags)
    reviewed = real + false
    rate = round(100 * false / reviewed, 1) if reviewed else None
    retired = [dict(json.loads(key)[1], reason="30 distinct heads and 30 days without a miss")
               for key, in retired_rules(db)]
    summary = dict(mode="observe", days=days, first_seen=start, week_ends=start + 7 * DAY if start else None,
                   handins=len(handins), would_stop=len(flags), false_alarms=false, real=real,
                   unreviewed=len(flags) - reviewed, false_alarm_percent=rate, retired=retired)
    if as_json:
        print(json.dumps(dict(summary, observations=rows)))
        return
    print(f"Report only, last {days} days. Enforcement would stop {len(flags)} of {len(handins)} hand-ins.")
    percent = f"{rate}%" if reviewed else "unknown"
    print(f"False alarms {false}/{reviewed} reviewed ({percent}). {len(flags)-reviewed} unreviewed.")
    for row in flags:
        label = json.dumps(row["subject"], ensure_ascii=True)
        reason = json.dumps(", ".join(row["reasons"]), ensure_ascii=True)
        print(f"#{row['id']} {row['stage']} {label} {row['head'][:12] or '?'} {row['review']} {reason}")
    for rule in retired:
        print("Retired after " + rule["reason"] + ": " + json.dumps(rule["incident"]))


def main():
    home, action, *args = sys.argv[1:]
    os.umask(0o077)
    parser = argparse.ArgumentParser(prog="outsourcerer proof " + action)
    if action == "report":
        parser.add_argument("--days", type=int, default=7)
        parser.add_argument("--json", action="store_true")
        options = parser.parse_args(args)
        if not 1 <= options.days <= 36500:
            parser.error("--days must be between 1 and 36500")
        report(history(home), options.days, options.json)
    elif action == "mark":
        parser.add_argument("id", type=int)
        parser.add_argument("label", choices=("real", "false-alarm", "unreviewed"))
        options = parser.parse_args(args)
        mark(history(home), options.id, options.label)
    elif action == "record":
        if args[0] in ("handin", "contract", "probe"):
            contract = Path(home) / "done" / (args[1] + ".json")
            if contract.is_file():
                info = contract.stat()
                args.append(f"{info.st_ino}-{info.st_mtime_ns}")
        record(history(home), *args)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        main()
    except (OSError, ValueError, sqlite3.Error) as error:
        sys.exit("proof: " + str(error))
