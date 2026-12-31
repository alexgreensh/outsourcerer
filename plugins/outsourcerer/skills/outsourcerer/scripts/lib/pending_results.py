"""Keep one small record per unhandled revision under the waiter's delivery lock."""
import hashlib
import json
import os
import shlex
import sys
import time
from pathlib import Path

READ_KEEP = 2 * 3600       # a result somebody read needs no more than a nudge
UNREAD_KEEP = 7 * 86400


def clock():
    return int(os.environ.get("OSRC_NOW") or time.time())


def live(records, now):
    """Drop what no longer needs a reminder, so the list can never grow without end."""
    return {k: r for k, r in records.items()
            if now - (r["read_at"] if r["state"] == "read" else r["ts"])
            < (READ_KEEP if r["state"] == "read" else UNREAD_KEEP)}


def remember(records, rows):
    current = {r["target"]: k for k, r in records.items() if r["current"]}
    for row in rows:
        if not row.strip():
            continue
        _, timestamp, kind, target, _, command, revision = row.rstrip("\n").split("\t", 6)
        if kind != "done" or target in ("all", "supervise"):
            continue
        key = hashlib.sha256((target + "\0" + revision).encode()).hexdigest()[:20]
        if key not in records:
            # A later read addresses only the newest revision. Handling it
            # must not make an older revision current again.
            previous = current.get(target)
            if previous:
                records[previous]["current"] = False
            current[target] = key
            records[key] = dict(target=target, ts=int(timestamp), state="pending", current=True,
                                command=command if command != "-" and len(command) <= 300 else "")
            if not (Path(os.environ.get("OSRC_JOBS") or "jobs") / target).is_dir():
                records[key]["direct"] = True   # `result` cannot open it, so acting on it is enough


def adopt(records, path, only):
    """Take over another session's unhandled results. Returns what stays with it."""
    theirs = load(path)
    for key, record in list(theirs.items()):
        if only and record["target"] != only:
            continue
        del theirs[key]
        if key not in records:
            record["current"] = record["current"] and not latest(records, record["target"])
            records[key] = record
    return theirs


def latest(records, target):
    return next((k for k, r in records.items() if r["current"] and r["target"] == target), "")


def change(records, operation, key):
    if operation == "ack":
        if key not in records:
            matches = [k for k, r in records.items() if r["target"] == key]
            if len(matches) != 1:
                sys.exit("Use the --ack id from one pending result." if matches
                         else "No matching pending result for this session.")
            key = matches[0]
        del records[key]
    elif key in records:
        if operation == "read":
            records[key]["state"] = "read"
            records[key]["read_at"] = clock()
        elif operation == "handled" and (records[key]["state"] == "read" or records[key].get("direct")):
            del records[key]


def reminders(records, now, script, scope, ids):
    command = shlex.quote(script) + " supervise" + scope
    if ids:
        command += " " + " ".join(map(shlex.quote, ids.split()))
    ordered = sorted(reversed(list(records)), key=lambda k: records[k]["ts"], reverse=True)
    recent = [k for k in ordered if records[k]["ts"] >= now - 86400]
    older = len(ordered) - len(recent)
    for key in recent[:3]:
        item = records[key]
        summary = item["state"] if item["current"] else "earlier revision"
        follow = f' · {item["command"]}' if item["current"] and item["command"] else ""
        print(f'PENDING {item["target"]} finished ({summary}){follow} · {command} --ack {key}')
    rest = len(recent) - 3
    if older or rest > 0:
        counts = [f"{rest} more"] if rest > 0 else []
        if older:
            key = ordered[len(recent)]
            counts.append(f'{older} older, latest {records[key]["target"]} · {command} --ack {key}')
        print("PENDING " + ", ".join(counts))


def load(path):
    try:
        records = json.loads(path.read_text(encoding="utf-8"))
        if all(isinstance(r["target"], str) and isinstance(r["command"], str) and type(r["ts"]) is int
               and type(r["current"]) is bool
               and (r["state"] == "pending" or r["state"] == "read" and type(r["read_at"]) is int)
               for r in records.values()):
            return records
    except FileNotFoundError:
        return {}
    except (ValueError, AttributeError, KeyError, TypeError, RecursionError):
        pass
    # Finished jobs keep their own output. A broken reminder list must not stop the watch.
    aside = path.with_suffix(".damaged")
    try:
        os.replace(path, aside)
    except FileNotFoundError:
        pass   # another reader moved it first
    print(f"[outsourcerer] The list of unread results was damaged. Starting a new one; the old file is {aside}",
          file=sys.stderr)
    return {}


def save(path, records):
    temp = path.with_suffix(".%s.new" % os.getpid())
    temp.write_text(json.dumps(records) + "\n", encoding="utf-8")
    os.replace(temp, path)


def main(path, operation, *args):
    records = load(path)
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    if operation == "show":
        reminders(live(records, int(args[0])), int(args[0]), *args[1:])
        return
    if operation == "latest":
        print(latest(records, args[0]))
        return
    if operation == "remember":
        records = live(records, clock())
        sys.stdin.reconfigure(encoding="utf-8")
        remember(records, sys.stdin)
    elif operation == "adopt":
        theirs = adopt(records, Path(args[0]), args[1])
        save(path, records)   # ours first: a crash here leaves a duplicate, never a loss
        save(Path(args[0]), theirs)
        return
    else:
        change(records, operation, args[0])
    save(path, records)


if __name__ == "__main__":
    main(Path(sys.argv[1]), *sys.argv[2:])
