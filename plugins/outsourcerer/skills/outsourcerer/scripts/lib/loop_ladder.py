"""Commit each rung decision and its receipt together. TSV is a rebuildable view."""
from decimal import Decimal, InvalidOperation
import hashlib
import json
import os
from pathlib import Path
import sys
import time


def require(condition, why="damaged ladder checkpoint"):
    if not condition:
        raise ValueError(why)


def replace(path, text):
    temp = path.with_suffix(path.suffix + ".new")
    temp.write_text(text, encoding="utf-8")
    os.replace(temp, path)


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def amount(text):
    value = Decimal(str(text))
    require(value.is_finite() and value >= 0, "invalid cash amount")
    return value


def charge(run_id, billing):
    ledger = Path(os.environ["LOOP_LEDGER"])
    total = None
    if ledger.is_file():
        with ledger.open("rb") as stream:
            for line in stream:
                if run_id.encode() not in line:
                    continue
                row = json.loads(line)
                if row.get("run_id") != run_id or row.get("verb") == "fallback":
                    continue
                try:
                    cost = amount(str(row["cost_usd"]).lstrip("~"))
                except (KeyError, InvalidOperation, ValueError):
                    return None
                total = (total or Decimal(0)) + cost
    if total is None and billing in ("free", "subscription"):
        return "0"
    return str(total) if total is not None else None


def save(directory, data):
    replace(directory / "ladder.json", json.dumps(data) + "\n")
    rows = data["results"]
    if rows:
        replace(directory / "receipts.tsv", "".join(
            "\t".join(map(str, r["receipt"])) + "\n" for r in rows))
    replace(directory / "rung", str(min(data["rung"] + 1, len(data["routes"]))) + "\n")


def finish(directory, meta, data, result, elapsed, signature):
    pending = data.pop("pending")
    n, rung = pending["attempt"], data["rung"]
    _, name, _, lane, tier = data["routes"][rung]
    cost = charge(f"{directory.name}-a{n}", pending["billing"])
    data["results"].append(dict(receipt=[n, rung + 1, name, tier, lane, result, elapsed],
                                cash=cost))
    if cost is None:
        data["unpriced"] = True
    else:
        data["spent"] = str(amount(data["spent"]) + amount(cost))
    reason = "stay"
    data["phase"] = "ready"
    if result == "pass":
        data["phase"] = "passed"
    if result == "fail":
        data["feedback"] = n
        data["failures"] += 1
        if signature == data["signature"]:
            reason = "stall"
        elif data["failures"] >= int(meta["per-tier"]):
            reason = "budget"
        data["signature"] = signature
        if reason != "stay":
            data.update(rung=rung + 1, failures=0, signature=None)
            if data["rung"] == len(data["routes"]):
                data["phase"] = "exhausted"
    save(directory, data)
    return reason


def main(directory, action, args):
    raw = (directory / "meta.json").read_bytes()
    meta = json.loads(raw)
    path = directory / "ladder.json"
    if action == "init":
        require(not path.exists())
        if meta["cash"]:
            require(amount(meta["cash"]) > 0, "empty cash cap")
        data = dict(frozen=digest(raw), cwd=os.getcwd(), rung=0, failures=0, signature=None,
                    feedback=0, phase="ready", spent="0", unpriced=False, results=[],
                    routes=[line.split("\t") for line in args[0].splitlines()])
        save(directory, data)
        return
    require(path.is_file(), "old ladder has no checkpoint, cannot resume safely")
    data = json.loads(path.read_bytes())
    require(data["frozen"] == digest(raw), "saved check or ladder settings changed")
    require(os.getcwd() == data["cwd"], "resume from the original working directory")
    rows = data["results"]
    rung = data["rung"]
    require(type(rung) is int and 0 <= rung <= len(data["routes"]))
    require((data["phase"] == "pending") == ("pending" in data))
    if action == "inspect":
        if data["phase"] in ("passed", "exhausted"):
            # A kill can land after the receipt but before the final state.
            require((directory / "state").read_text(encoding="utf-8").strip() == "running", "ladder already finished")
        print(rung, int(data.get("pending", {}).get("attempt", 0)))
        return
    if action == "load":
        report, check, task = args
        signature = digest(sys.stdin.buffer.read())
        require(report == "\n".join("\t".join(r) for r in data["routes"]), "model routes changed")
        require(check == meta["check"] and task == meta["task"], "saved check or task changed")
        if "pending" in data:
            n = data["pending"]["attempt"]
            require(n == len(rows) + 1)
            result = "interrupted"
            job = f"{directory.name}-a{n}-check"
            status = directory / ("exit-" + job)
            if status.is_file():
                rc = int(status.read_text(encoding="utf-8"))
                result = {0: "pass", 125: "notrun"}.get(rc, "fail")
            elif (directory / ("timeout-" + job)).exists():
                result = "fail"
            elapsed = max(0, int(time.time()) - data["pending"]["start"])
            finish(directory, meta, data, result, elapsed, signature)
        else:
            save(directory, data)
        require(data["phase"] in ("ready", "passed", "exhausted"))
        print(len(rows), data["rung"], int(data["feedback"]), data["phase"])
    elif action == "reserve":
        attempt, tier, billing = args
        require("pending" not in data and int(attempt) == len(rows) + 1 and int(tier) == rung)
        require(data["phase"] == "ready" and rung < len(data["routes"]) and len(rows) < int(meta["max"]))
        seconds = amount(meta["max-minutes"]) * 60
        if seconds and int(time.time()) >= int(meta["started"]) + max(1, int(seconds)):
            print("expired")
            return
        if meta["cash"]:
            if data["unpriced"]:
                print("unpriced")
                return
            left = amount(meta["cash"]) - amount(data["spent"])
            if left <= 0:
                print("spent")
                return
            print(format(left, "f"))
        data["phase"] = "pending"
        data["pending"] = dict(attempt=int(attempt), start=int(time.time()), billing=billing)
        save(directory, data)
    elif action == "refused":
        data.pop("pending")
        data["phase"] = "ready"
        save(directory, data)
    elif action == "finish":
        print(finish(directory, meta, data, args[0], int(args[1]), digest(sys.stdin.buffer.read())))
    else:
        raise ValueError("unknown checkpoint action")


if __name__ == "__main__":
    try:
        directory = Path(sys.argv[1])
        # A writer in a pipeline can outlive the runner. Serialize with load,
        # then reject any late receipt once another shell has taken ownership.
        with (directory / ".ladder.lock").open("a+b") as lock:
            if os.name == "nt":
                import msvcrt
                sys.stdout.reconfigure(newline="\n")
                msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
            else:
                import fcntl
                fcntl.flock(lock, fcntl.LOCK_EX)
            if sys.argv[2] not in ("inspect", "init"):
                require((directory / "pid").read_text(encoding="utf-8").strip() == os.environ["LOOP_OWNER"],
                        "another runner owns the ladder")
            main(directory, sys.argv[2], sys.argv[3:])
    except (OSError, KeyError, ValueError, InvalidOperation, TypeError, IndexError) as exc:
        sys.exit(f"loop escalate: {exc}, refusing to continue")
