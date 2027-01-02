"""Worker decisions, with exact review snapshots in the existing rules database."""
import argparse
from contextlib import nullcontext
import functools
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rules
import choice_history as history
from budget_store import locked
from choice_inbox import Refusal, claim, enqueue, load_request, publish, read_bytes, requests

HOME = rules.HOME = Path(sys.argv[1])
JOBS = HOME / "jobs"


def read(path):
    return path.read_text(encoding="utf-8").strip()


def task_ref(job):
    path = job / "task_ref"
    if not path.exists():
        return "", ""
    plan, task = read(path).split("/")
    if plan in ("", ".", "..") or not re.fullmatch(r"t[0-9]+", task):
        raise Refusal("Invalid job task reference.")
    return plan, task


RUNNING = ("running", "exploring?", "stalled?", "no-progress-writes")


def job_root(job, meta):
    # Auto-isolation moves the worker after metadata records the launch folder.
    worktree = meta.get("worktree")
    receipt = job / "worktree.json"
    if not worktree and receipt.exists():
        worktree = json.loads(read(receipt)).get("path")
    return Path(worktree or meta["cwd"]).resolve()


def running_owner(cwd, supplied=None):
    # Never fall back to a parent checkout from an isolated worktree.
    roots = set()
    for root in (cwd, *cwd.parents):
        roots.add(root)
        if root.parent.name == "worktrees" and root.parent.parent.name == ".outsourcerer":
            break
    matches = {}
    for job in JOBS.iterdir():
        try:
            if job.is_symlink() or read(job / "status") not in RUNNING:
                continue
            root = job_root(job, json.loads(read(job / "meta.json")))
            if root in roots:
                matches.setdefault(root, []).append(job)
        except ERRORS:
            continue
    if not matches:
        raise Refusal("Run this from a running job's worktree.")
    root = max(matches, key=lambda p: len(p.parts))
    jobs = matches[root]
    if len(jobs) == 1:
        return jobs[0]
    from team import NoProcessTable, ancestors
    owners = {}
    for job in jobs:
        for name in ("pid", "supervisor_pid"):
            try:
                owners.setdefault(read(job / name), set()).add(job)
            except FileNotFoundError:
                continue
    try:
        chain = ancestors()
    except NoProcessTable:
        # Some sandboxes hide the process table. The job named by the launcher must still match this folder.
        for job in jobs:
            if supplied is not None and job.resolve() == supplied.resolve():
                return job
        raise
    for pid in chain:
        found = owners.get(str(pid))
        if found:
            if len(found) == 1:
                return next(iter(found))
            break
    raise Refusal("Several running jobs share this folder. Cannot identify the worker.")


def worker():
    cwd = Path.cwd()
    supplied = os.getenv("OSRC_JOB_DIR")
    if supplied:
        return identity(Path(supplied), cwd)
    if not any(p.parent.name == "worktrees" and p.parent.parent.name == ".outsourcerer"
               for p in (cwd, *cwd.parents)):
        raise Refusal("Run this from a running job's worktree.")
    return identity(running_owner(cwd))


def identity(job, cwd=None):
    if job.is_symlink() or job.resolve().parent != JOBS.resolve():
        raise Refusal("Invalid job directory.")
    meta = json.loads(read(job / "meta.json"))
    if meta["id"] != job.name:
        raise Refusal("Invalid job identity.")
    root = job_root(job, meta)
    if cwd is not None and running_owner(cwd, job).resolve() != job.resolve():
        raise Refusal("This directory does not belong to the running job.")
    plan, task = task_ref(job)
    scope = history.project(Path(rules.scope({"plan": plan})) if plan else root)
    model = meta.get("model") or ""
    if any(not isinstance(v, str) or len(v) > 500 for v in (job.name, plan, task, scope, model)):
        raise Refusal("Invalid job metadata.")
    return dict(job=job.name, plan=plan, task=task, scope=scope,
                decided_by=dict(kind="agent", id=job.name, model=model))


def directories(plan, task, job):
    if job:
        yield JOBS / job / "choices"
    if plan and task:
        yield HOME / "plans" / plan / "tasks" / task / "choices"


def lineage(jid, seen, active):
    if jid in seen:
        return
    if jid in active or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", jid):
        raise Refusal("Landing blocked. Broken choice resume chain.")
    job = JOBS / jid
    if job.is_symlink() or not job.is_dir():
        raise Refusal("Landing blocked. Missing job in choice resume chain.")
    active.add(jid)
    for name in ("cashcap.json", "tokencap.json", "worktree-owner"):
        path = job / name
        if path.is_symlink():
            raise Refusal("Landing blocked. Invalid resume link.")
        if not path.exists():
            continue
        if name == "worktree-owner":
            parent = read(path)
        else:
            parent = json.loads(read(path)).get("resumed_from", "")
            if parent == "":
                continue
        if not isinstance(parent, str) or not parent:
            raise Refusal("Landing blocked. Invalid resume job.")
        lineage(parent, seen, active)
    active.remove(jid)
    seen.add(jid)


def witness(path):
    for part in (path, *path.parents):
        if part == HOME:
            break
        if part.is_symlink():
            raise Refusal("Linked choice history. Restore the original files before landing.")
    return path


def gate(plan, task, job):
    if job and not plan:
        plan, task = task_ref(JOBS / job)
    jobs = collect(job, plan, task, final=True)
    ids = set()
    witnesses = [JOBS / jid / "choices" for jid in jobs]
    for directory in witnesses + list(directories(plan, task, "")):
        if witness(directory).exists():
            ids.update(witness(p).name for p in directory.iterdir())
    if not ids:
        return
    if not rules.database_path().is_file():
        raise Refusal("Choice history missing. Restore rules.sqlite before landing.")
    with rules.database() as db:
        db.execute("BEGIN")
        accepted = []
        for cid in sorted(ids):
            row = db.execute("SELECT state,data FROM choices WHERE id=?", (cid,)).fetchone()
            if not row:
                raise Refusal("Incomplete choice history. Restore rules.sqlite before landing.")
            state, raw = row
            data = json.loads(raw)
            if (state not in ("open", "flagged", "reviewed", "resolved", "withdrawn")
                    or data["undo"] not in ("yes", "no", "unsure")):
                raise Refusal("Damaged choice history. Restore rules.sqlite before landing.")
            if not (data["job"] in jobs or (plan and (data["plan"], data["task"]) == (plan, task))):
                raise Refusal("Choice history does not match this task.")
            if data["undo"] != "yes" and not (state in ("reviewed", "resolved") and data["reviewed_at"]):
                raise Refusal("Landing blocked. A person must review or resolve " + ascii(cid) +
                              ". Run outsourcerer choice list --since-review.")
            if state not in ("withdrawn", "flagged"):
                accepted.append(data)
    return accepted


def schema(db):
    db.execute("""CREATE TABLE IF NOT EXISTS choices (
        id TEXT PRIMARY KEY, scope TEXT, state TEXT, created INTEGER, data TEXT)""")


def withdraw(cid):
    job = JOBS / worker()["job"]
    if not re.fullmatch("[0-9a-f]{32}", cid):
        raise Refusal("Invalid choice ID.")
    for directory in ("choice-inbox", "choice-pending"):
        try:
            reversible = json.loads(read_bytes(job / directory / cid).decode("utf-8"))["undo"] == "yes"
            break
        except FileNotFoundError:
            continue
    else:
        reversible = False
        if witness(job / "choices" / cid).is_file():
            with sqlite3.connect(rules.database_path().absolute().as_uri() + "?mode=ro", uri=True) as db:
                row = db.execute("SELECT data FROM choices WHERE id=? AND state='open'", (cid,)).fetchone()
                if row:
                    data = json.loads(row[0])
                    reversible = data["job"] == job.name and data["undo"] == "yes"
    if not reversible:
        raise Refusal("Only the author can withdraw an open reversible choice.")
    enqueue(job, "withdraw-" + cid, {})
    return "Withdrawal queued."


def apply_withdrawal(job, path):
    cid = path.name[len("withdraw-"):]
    if read_bytes(path) != b"{}":
        raise Refusal("Invalid withdrawal request.")
    with rules.database() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT state,data FROM choices WHERE id=?", (cid,)).fetchone()
        if not row or row[0] not in ("open", "withdrawn", "reviewed", "flagged", "resolved"):
            raise Refusal("Choice no longer open.")
        data = json.loads(row[1])
        if data["job"] != job.name or data["undo"] != "yes":
            raise Refusal("Only the author can withdraw a reversible choice.")
        if row[0] == "open":
            state = "withdrawn"
            changed = db.execute("UPDATE choices SET state=? WHERE id=?", (state, cid))
            if changed.rowcount != 1 or db.execute("SELECT state FROM choices WHERE id=?", (cid,)).fetchone() != (state,):
                raise Refusal("Cannot verify withdrawal.")


def ingest(job, final):
    who = None
    with locked(job / "choice-import"):
        for path in requests(job, final):
            who = who or identity(job)
            actor = dict(who)
            if path.name.startswith("withdraw-"):
                apply_withdrawal(job, path)
                path.unlink()
                continue
            fields = load_request(path, actor)
            created = int(time.time())
            scope = actor.pop("scope")
            data = dict(actor, **fields, flag=None, reviewed_at=None)
            cid = path.name
            with rules.database() as db:
                db.execute("BEGIN IMMEDIATE")
                schema(db)
                row = db.execute("SELECT data FROM choices WHERE id=?", (cid,)).fetchone()
                if row:
                    # The project name can differ once a checkout is gone. Job, plan and task cannot.
                    saved = json.loads(row[0])
                    if any(saved[k] != v for k, v in {**actor, **fields}.items()):
                        raise Refusal("Conflicting choice ID.")
                else:
                    state = "open"
                    values = (cid, scope, state, created, json.dumps(data))
                    written = db.execute("INSERT INTO choices VALUES (?,?,?,?,?)", values)
                    if written.rowcount != 1 or db.execute(
                            "SELECT * FROM choices WHERE id=?", (cid,)).fetchone() != values:
                        raise Refusal("Could not verify the saved choice.")
                # Trusted witnesses survive database loss and replacement jobs.
                for directory in directories(actor["plan"], actor["task"], job.name):
                    marker = witness(directory / cid)
                    directory.mkdir(parents=True, exist_ok=True)
                    try:
                        marker.touch(exist_ok=False)
                    except FileExistsError:
                        # A replay never needs to touch an existing witness.
                        if marker.is_symlink() or not marker.is_file():
                            raise Refusal("Invalid choice witness.")
            path.unlink()

    # Git can be slow here, and nobody who wants to list choices should wait for it. A landing does wait.
    if final and witness(job / "choices").is_dir() and rules.database_path().is_file():
        with locked(job / "choice-files"), rules.database() as db:
            history.save_files(job, db)


ERRORS = (Refusal, OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError,
          sqlite3.Error, subprocess.SubprocessError)


def collect(jid="", plan="", task="", final=False, errors=None, repo=None):
    jobs = set()
    if jid:
        lineage(jid, jobs, set())
    if JOBS.exists() and (plan or errors is not None):
        for job in JOBS.iterdir():
            if plan:
                if job.is_symlink() or not (job / "task_ref").is_file() or read(job / "task_ref") != plan + "/" + task:
                    continue
            # Task witnesses survive cleanup of earlier attempts and their parents.
            jobs.add(job.name)
    for name in sorted(jobs, key=lambda name: name != jid):
        job = JOBS / name
        if not (final and (job / "choices").exists()) and not any(
                os.path.lexists(job / key) for key in ("choice-inbox", "choice-pending", "choice-overflow")):
            continue
        try:
            if job.is_symlink() or job.resolve().parent != JOBS.resolve():
                raise Refusal("Invalid job.")
            ingest(job, final)
        except ERRORS as exc:
            reason = str(exc) if isinstance(exc, Refusal) else "Check the request and rules.sqlite."
            message = ("Landing blocked. Cannot import choice for " + ascii(name) + ". " + reason +
                       " Inspect choice-pending and choice-inbox, then retry.")
            if errors is None:
                raise Refusal(message) from exc
            try:
                actor = identity(job)
            except ERRORS:
                actor = dict(job=name, plan="", task="", decided_by=dict(kind="agent", id=name, model=""))
            scope = actor.pop("scope", None)
            if repo and scope is not None and scope != repo:
                continue
            errors.append(dict(actor, id="error-" + digest(name), state="open", created=int(time.time()),
                               choice=message[:500], undo="unsure", rejected=[], touches=[], why="",
                               commit=None, flag=None, reviewed_at=None))
    return jobs


def digest(value):
    return hashlib.sha256(json.dumps(value).encode("utf-8")).hexdigest()[:32]


def home_of(db):
    """Each project name on file and its repository. 0.26.0 filed a choice under the checkout it was made in."""
    names = {row[0] for row in db.execute("SELECT DISTINCT scope FROM choices")}
    homes = {}
    for name in names:
        found = checkouts(name)
        if found[0] != name:
            homes[name] = found[0]
        # Git still lists a deleted checkout, which cannot speak for itself.
        homes.update((old, found[0]) for old in found[1:] if old in names and not os.path.isdir(old))
    return {**{name: name for name in names}, **homes}


@functools.lru_cache(maxsize=None)
def checkouts(name):
    path = Path(name)
    if os.path.isdir(name):
        return history.checkouts(path)
    return [str(history.outside(path)) if path.is_absolute() else name]


def snapshot(db, repo):
    # A row boundary and digest reconstruct the exact open set without expiring older pages.
    end = db.execute("SELECT coalesce(max(rowid),0) FROM choices").fetchone()[0]
    scope = digest(repo) if repo else "*"
    ids = shown(db, end, scope)
    return f"{end}.{scope}.{digest(ids)}"


def shown(db, end, scope):
    homes = {} if scope == "*" else home_of(db)
    return [cid for cid, repo in db.execute(
        "SELECT id,scope FROM choices WHERE state='open' AND rowid<=? ORDER BY rowid", (end,))
        if scope == "*" or digest(homes.get(repo, repo)) == scope]


def listing(db, args, errors):
    homes = home_of(db) if args.repo else {}
    groups = dict(blocking=errors, open=[], flagged=[])
    if not args.since_review:
        groups["history"] = []
    last = None
    for cid, state, created, raw, scope in db.execute(
            "SELECT id,state,created,data,scope FROM choices ORDER BY created DESC,rowid DESC"):
        if args.repo and homes.get(scope, scope) != args.repo:
            continue
        data = json.loads(raw)
        if data["reviewed_at"]:
            last = max(last or 0, data["reviewed_at"])
        if state in ("open", "flagged"):
            group = "blocking" if state == "open" and data["undo"] != "yes" else state
            groups[group].append(dict(data, id=cid, state=state, created=created))
        elif not args.since_review:
            groups["history"].append(dict(data, id=cid, state=state, created=created))
    groups["blocking"].sort(key=lambda row: row["created"], reverse=True)
    token = snapshot(db, args.repo)
    if args.json:
        return json.dumps(dict(groups, token=token, generated_at=int(time.time()), last_review_at=last))
    lines = [name + " " + json.dumps(row) for name, rows in groups.items() for row in rows]
    return "\n".join(lines + ["Review with outsourcerer choice review --seen " + token])


def change(db, action, args, relay):
    flags = {}
    if action == "review":
        if not re.fullmatch(r"[0-9]{1,19}\.(?:[*]|[0-9a-f]{32})\.[0-9a-f]{32}", args.seen):
            raise Refusal("Unknown or used review. List choices again.")
        end, scope, checksum = args.seen.split(".")
        ids = shown(db, int(end), scope)
        if not ids or digest(ids) != checksum:
            raise Refusal("Choices changed. Unknown or used review. List choices again.")
        # Restrict the verified snapshot inside the same transaction that consumes it.
        if args.answered is not None:
            selected = set(args.answered)
            if not 1 <= len(args.answered) <= 8 or len(selected) != len(args.answered) or not selected <= set(ids):
                raise Refusal("Choose one to eight different cards from this view.")
            ids = args.answered
        for cid, words in args.flag:
            if cid not in ids or cid in flags or not words.strip():
                raise Refusal("Flag each shown open choice once with a reason.")
            flags[cid] = words
    else:
        ids = [args.id]
    for cid in ids:
        row = db.execute("SELECT state,data FROM choices WHERE id=?", (cid,)).fetchone()
        expected = "flagged" if action == "resolve" else "open"
        if not row or row[0] != expected:
            raise Refusal("Choices changed. List them again.")
        data = json.loads(row[1])
        if action == "resolve":
            state = "resolved"
        elif cid in flags:
            state = "flagged"
            data["flag"] = flags[cid]
        else:
            state = "reviewed"
        data["reviewed_at"] = int(time.time())
        if relay:
            data[action + "_receipt"] = relay
        if db.execute("UPDATE choices SET state=?,data=? WHERE id=? AND state=?",
                      (state, json.dumps(data), cid, expected)).rowcount != 1:
            raise Refusal("Choices changed. List them again.")
    return "Choices saved."


def main(action, proof, *argv):
    if action == "check-home":
        from team_mail import check_writable_roots
        try:
            return check_writable_roots(HOME)
        except ValueError as exc:
            raise Refusal(str(exc)) from exc
    if action in ("gate", "reasons"):
        accepted = gate(*argv)
        if action == "reasons" and accepted:
            return history.reasons(accepted)
        return
    if action == "for":
        if not argv or argv in (("--help",), ("-h",)):
            return "usage: choice for [--json] [--] PATH [PATH...]"
        return history.lookup(rules.database_path(), argv)
    if action == "brief":
        root = Path(history.native(argv[0])).resolve()
        files = [history.declared(p) for p in json.load(sys.stdin).get("files", [])]
        return history.brief(history.matches(rules.database_path(), root, files, root))
    if action == "import":
        collect(*argv, final=True)
        return
    if action == "tick":
        job = JOBS / argv[0]
        with locked(job / "choice-import"):
            claim(job)
        return
    if action == "identity":
        return json.dumps(worker(), ensure_ascii=False)
    parser = argparse.ArgumentParser(prog="choice " + action, allow_abbrev=False)
    if action == "add":
        parser.add_argument("--choice", required=True)
        parser.add_argument("--undo", required=True, choices=("yes", "no", "unsure"))
        parser.add_argument("--rejected", action="append", default=[])
        parser.add_argument("--touches", action="append", default=[])
        parser.add_argument("--why", default="")
        parser.add_argument("--revisit", default="")
        parser.add_argument("--commit")
    elif action == "list":
        parser.add_argument("--repo")
        parser.add_argument("--json", action="store_true")
        parser.add_argument("--since-review", action="store_true")
    elif action == "review":
        parser.add_argument("--seen", required=True)
        parser.add_argument("--answered", action="append")
        parser.add_argument("--flags-stdin", action="store_true")
        parser.add_argument("--flag", nargs=2, action="append", default=[])
    elif action in ("withdraw", "resolve"):
        parser.add_argument("id")
    else:
        raise Refusal("Unknown action.")
    args = parser.parse_args(argv)
    if any(len(v) > 500 for v in argv):
        raise Refusal("Keep each field within 500 characters.")
    relay = None
    if action in ("review", "resolve"):
        relay = rules.relay_receipt(action, proof)
        rules.require_person(relay)
    guard = nullcontext()
    if action == "review" and args.flags_stdin:
        from hub_cards import Cards, scan_words
        from hub_choices import COMMIT_LOCK, saved_reply
        cards = Cards(HOME)
        guard = cards.lock(COMMIT_LOCK)
        notes = json.loads(sys.stdin.buffer.read().decode("utf-8"))
        if (args.flag or not isinstance(notes, dict) or
                any(not isinstance(v, str) or len(v) > 500 or "\0" in v
                    for pair in notes.items() for v in pair)):
            raise Refusal("Invalid saved flags.")
        scan_words(*notes, *notes.values())
        args.flag = list(notes.items())
    if action == "add":
        actor = worker()
        if actor != json.loads(proof):
            raise Refusal("The job changed. Retry from its worktree.")
        return publish(JOBS / actor["job"], vars(args))
    if action in ("list", "review"):
        # Apply queued withdrawals before validating the snapshot. New rows are
        # outside its boundary, and failed imports remain visible on the next list.
        errors = []
        if getattr(args, "repo", None):
            args.repo = history.project(Path(args.repo))
        collect(errors=errors, repo=getattr(args, "repo", None))
    elif action == "withdraw":
        return withdraw(args.id)
    if getattr(args, "repo", None) or (action == "review" and ".*." not in args.seen):
        # Ask Git before taking the write lock. The answers are kept for the steps below.
        with rules.database() as db:
            schema(db)
            home_of(db)
    with guard, rules.database() as db:
        db.execute("BEGIN IMMEDIATE")
        schema(db)
        if action == "list":
            return listing(db, args, errors)
        if action == "review" and args.flags_stdin:
            rec = saved_reply(cards, [])
            if (rec.get("state") != "waiting" or rec["id"] != os.getenv("OSRC_CHOICE_REPLY")
                    or not relay or rec.get("owner") != relay["relayed_by"]
                    or rec["seen"] != args.seen or rec["ids"] != args.answered or rec["notes"] != notes):
                raise Refusal("This saved reply is no longer waiting. Check choices.")
        return change(db, action, args, relay)


if __name__ == "__main__":
    os.umask(0o077)
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        result = main(*sys.argv[2:])
        if result is not None:
            print(result)
    except Refusal as exc:
        sys.exit("choice: " + str(exc))
    except ERRORS + (OverflowError,):
        sys.exit("choice: Cannot verify job or choice history. Check the job and rules.sqlite, then retry.")
