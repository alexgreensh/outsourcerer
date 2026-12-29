"""Landing receipts and the heartbeat's due queue. Costs stay in the job ledger."""
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from survival_git import History, Unavailable
from survival_cost import attribution, report, read_rows

DAY = 86400
SHA = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")


def queue(home):
    path = home / "land" / "survival.sqlite"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    db = sqlite3.connect(str(path), timeout=3)
    db.execute("""CREATE TABLE IF NOT EXISTS checks(
        repo TEXT, branch TEXT, sha TEXT, plan TEXT, landed INTEGER, due INTEGER, data TEXT,
        PRIMARY KEY(repo, branch, sha))""")
    db.execute("CREATE INDEX IF NOT EXISTS due ON checks(due)")
    db.execute("CREATE INDEX IF NOT EXISTS related ON checks(repo, branch, plan)")
    return db


def register(db, home, repo, plan, task, job, land, intent):
    sha = land["merged_sha"]
    branch = land["into"]
    if land.get("verdict") != "landed" or not SHA.fullmatch(sha):
        return
    repo = os.path.realpath(repo)
    with db:
        db.execute("BEGIN IMMEDIATE")
        key = (repo, branch, sha)
        if db.execute("SELECT 1 FROM checks WHERE repo=? AND branch=? AND sha=?", key).fetchone():
            return
        prior = [json.loads(row[0]) for row in db.execute(
            "SELECT data FROM checks WHERE repo=? AND branch=? AND plan=?", (repo, branch, plan))]
        record = attribution(home, plan, task, job, prior)
        record["state"] = "waiting"
        record.update(sha=sha, branch=branch, plan=plan, task=task)
        before = land.get("target_before") or intent.get("target_before")
        if before and SHA.fullmatch(before):
            record["before"] = before
        stamp = intent.get("ts") or land.get("ts")
        landed = int(datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp())
        record["landed"] = landed
        db.execute("INSERT INTO checks VALUES (?,?,?,?,?,?,?)",
                   (*key, plan, landed, landed + DAY, json.dumps(record)))


def measure(record, counts):
    total, kept, planned = counts
    lost = total - kept - planned
    record.update(added=total, remaining=kept, remaining_share=kept / total, followed_up=planned, rewritten=lost)
    if not lost and planned:
        record["state"] = "followed_up"
    elif not lost:
        record["state"] = "kept"
    elif lost * 2 > total - planned:
        record["state"] = "mostly_rewritten"
    else:
        record["state"] = "partly_rewritten"


def check(record, repo, day, siblings, deadline):
    record["day"] = day
    record.pop("unavailable", None)
    if day == 1:
        record["state"] = "day_one"
    elif day == 7:
        record["state"] = "day_seven"
    try:
        history = History(repo, deadline)
        tip = history.verify(record["branch"], record["sha"])
        reverted = history.reverted(record["sha"], tip)
        if time.monotonic() > deadline:
            raise Unavailable
        if reverted:
            record["state"] = "reverted"
        elif day == 14:
            record["state"] = "day_fourteen"
            counts = history.counts(record, tip, siblings)
            if time.monotonic() > deadline:
                raise Unavailable
            measure(record, counts)
    except (Unavailable, OSError, ValueError, StopIteration, subprocess.SubprocessError):
        record["unavailable"] = True
        if day == 14:
            record["state"] = "unknown"


def teach(home, record, deadline=None):
    # The queue's write lock serializes reporters. After a crash between append and
    # checkpoint commit, the existing monthly outcome is the idempotency receipt.
    if not record.get("verified_worker") or os.getenv("OSRC_LEARN_REVERTS") != "1":
        return
    job = record["job"]
    for path in [home / "outcomes.jsonl", *home.glob("outcomes-*.jsonl")]:
        for row in read_rows(path):
            if deadline is not None and time.monotonic() > deadline:
                return
            if row.get("run_id") == job and row.get("outcome") in ("blocked", "abandoned"):
                return
            if row.get("outcome") == "reverted" and (
                    row.get("run_id") == job or row.get("survival_sha") == record["sha"]):
                return
    now = datetime.datetime.now(datetime.timezone.utc)
    row = dict(schema=2, event="outcome", outcome="reverted", run_id=job,
               ts=now.strftime("%Y-%m-%dT%H:%M:%SZ"), survival_sha=record["sha"],
               model=record["model"], lane=record["lane"], task_class=record["kind"],
               repo_key=record["repo_key"])
    with (home / now.strftime("outcomes-%Y%m.jsonl")).open("ab") as stream:
        stream.write((json.dumps(row, separators=(",", ":")) + "\n").encode())
        stream.flush()
        os.fsync(stream.fileno())


def tick(db, home, now):
    # One landing per repo, at most two per beat. A late heartbeat skips missed days.
    db.execute("PRAGMA busy_timeout=0")
    previous = ""
    for _ in range(2):
        with db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("""SELECT rowid,repo,data FROM checks WHERE due<=? AND repo!=?
                                ORDER BY due LIMIT 1""", (now, previous)).fetchone()
            if not row:
                return
            key, repo, data = row
            previous = repo
            record = json.loads(data)
            age = (now - record["landed"]) // DAY
            day = 14 if age >= 14 else 7 if age >= 7 else 1
            deadline = time.monotonic() + 1.5
            siblings = {}
            if day == 14 and record["plan"]:
                siblings = {sha: json.loads(data).get("before") for sha, data in db.execute(
                    "SELECT sha,data FROM checks WHERE repo=? AND branch=? AND plan=? AND sha!=?",
                    (repo, record["branch"], record["plan"], record["sha"]))}
            check(record, repo, day, siblings, deadline)
            due = None
            if record["state"] == "reverted":
                teach(home, record, deadline)
            elif day < 14:
                due = record["landed"] + (7 if day == 1 else 14) * DAY
            db.execute("UPDATE checks SET data=?,due=? WHERE rowid=?", (json.dumps(record), due, key))


def cancel(db, repo, sha):
    with db:
        db.execute("BEGIN IMMEDIATE")
        rows = db.execute("SELECT rowid,data FROM checks WHERE repo=? AND sha=? AND due IS NOT NULL",
                          (os.path.realpath(repo), sha)).fetchall()
        if len(rows) != 1:
            raise ValueError("expected one pending landing in this repo")
        key, data = rows[0]
        record = json.loads(data)
        record["state"] = "cancelled"
        db.execute("UPDATE checks SET data=?,due=NULL WHERE rowid=?", (json.dumps(record), key))


def main(home, action, args):
    os.umask(0o077)
    now = int(time.time())
    if action == "land":
        land, intent = json.load(sys.stdin)
        register(queue(home), home, *args, land, intent or {})
    elif action == "tick":
        tick(queue(home), home, now)
    elif action in ("report", "export"):
        parser = argparse.ArgumentParser(prog="outsourcerer outcomes", allow_abbrev=False)
        parser.add_argument("--repo", type=os.path.realpath)
        parser.add_argument("--by", choices=("model", "lane", "kind"), default="model")
        parser.add_argument("--since", type=int)
        parser.add_argument("--json", action="store_true")
        parser.add_argument("--cancel", metavar="FULL_SHA")
        opts = parser.parse_args(args)
        if opts.cancel:
            if not opts.repo or not SHA.fullmatch(opts.cancel):
                parser.error("--cancel needs --repo DIR and a full commit id")
            cancel(queue(home), opts.repo, opts.cancel)
            print("Cancelled remaining checks for", opts.cancel)
            return
        if opts.since is not None and not 0 <= opts.since <= 365000:
            parser.error("--since needs a nonnegative number of days up to 365000")
        records = []
        if (home / "land" / "survival.sqlite").exists():
            cutoff = now - opts.since * DAY if opts.since is not None else 0
            records = [json.loads(data) for data, in queue(home).execute(
                """SELECT data FROM checks WHERE landed>=? AND (? IS NULL OR repo=?)
                   ORDER BY landed,sha""", (cutoff, opts.repo, opts.repo))]
        report(home, records, opts.by, opts.json, action == "export")


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]), sys.argv[2], sys.argv[3:])
    except (OSError, ValueError, KeyError, sqlite3.Error) as error:
        sys.exit("outcomes: " + str(error))
