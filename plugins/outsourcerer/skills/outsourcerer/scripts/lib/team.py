"""One launcher's admission record. Only the live lead can enqueue a task."""
from contextlib import contextmanager
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import loop_guard as guard
import team_mail as mail
from loop_guard import require
from native_path import bash

LEASE = 15
LIVE = ("reserved", "running")
WORKING = ("running", "stalled?", "exploring?", "no-progress-writes")
ID = r"[A-Za-z0-9][A-Za-z0-9_.-]{0,99}"


def job(home, name):
    require(re.fullmatch(ID, name), "invalid lead id")
    path = home / name
    require(path.is_dir() and not path.is_symlink(), "no such lead job")
    return path


def save(path, data):
    tmp = path.with_suffix(".new")
    tmp.write_text(json.dumps(data), encoding="ascii")
    os.replace(tmp, path)


@contextmanager
def locked(jd):
    # Kernel releases the lock even if the caller crashes during reservation.
    with (jd / "team.lock").open("a+b") as lock:
        if os.name == "nt":
            import msvcrt
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX)
        team = json.loads((jd / "team.json").read_bytes())
        require(team["id"] == jd.name, "wrong lead record")
        before = json.dumps(team)
        yield team
        if before != json.dumps(team):
            save(jd / "team.json", team)


def stamp(pid):
    start = guard.identity(pid)
    require(start, "process already gone")
    return [pid, start]


def alive(pair):
    return bool(pair and pair[0] > 1 and pair[1] and guard.identity(pair[0]) == pair[1])


class NoProcessTable(ValueError):
    pass


def process_table():
    if os.name == "nt":
        import ctypes as ct
        from ctypes import wintypes as wt
        class Entry(ct.Structure):
            _fields_ = [(k, wt.DWORD) for k in ("size", "usage", "pid")] + [
                ("heap", ct.c_size_t), ("module", wt.DWORD), ("threads", wt.DWORD),
                ("parent", wt.DWORD), ("priority", wt.LONG), ("flags", wt.DWORD),
                ("exe", wt.WCHAR * 260)]
        k = guard.kernel
        k.CreateToolhelp32Snapshot.restype = wt.HANDLE
        snap = wt.HANDLE(k.CreateToolhelp32Snapshot(2, 0))
        parents = {}
        try:
            entry = Entry(ct.sizeof(Entry))
            require(k.Process32FirstW(snap, ct.byref(entry)))
            while True:
                parents[entry.pid] = entry.parent
                if not k.Process32NextW(snap, ct.byref(entry)):
                    break
        finally:
            k.CloseHandle(snap)
        return parents, {}
    try:
        out = subprocess.check_output(["ps", "-A", "-o", "pid=,ppid=,stat=,lstart="],
                                      env=dict(os.environ, LC_ALL="C", TZ="UTC0"),
                                      stderr=subprocess.PIPE, encoding="utf-8", errors="replace", timeout=10)
    except subprocess.TimeoutExpired:
        raise NoProcessTable("ps timed out after 10 seconds while checking delegation, try again") from None
    except FileNotFoundError:
        raise NoProcessTable("ps is not installed, so delegation cannot be checked") from None
    except (PermissionError, subprocess.CalledProcessError) as exc:
        if isinstance(exc, PermissionError) or "permitted" in (exc.stderr or "").lower() or "denied" in (exc.stderr or "").lower():
            raise NoProcessTable("this sandbox blocks ps, start the job from a terminal outside the sandbox") from None
        raise NoProcessTable(f"ps failed while checking delegation: {exc.stderr.strip()}") from None
    parents, starts = {}, {}
    for line in out.splitlines():
        pid, parent, state, *start = line.split()
        require(len(start) == 5, "ps returned an incomplete process start time")
        if not state.startswith("Z"):
            parents[int(pid)] = int(parent)
            starts[int(pid)] = " ".join(start)
    require(os.getpid() in parents, "ps cannot see the current process")
    return parents, starts


def ancestors(parents=None, pid=None):
    if parents is None:
        parents, _ = process_table()
    pid = pid or os.getpid()
    chain = []
    while pid > 1 and pid not in chain:
        chain.append(pid)
        pid = parents.get(pid, 0)
    return chain


def status(jd):
    path = jd / "status"
    state = path.read_text(encoding="utf-8").strip()
    if not state:  # The shell may be between truncation and a write.
        time.sleep(.02)
        state = path.read_text(encoding="utf-8").strip()
    return state


def boundary(home, action):
    # A child can delete depth from its environment. The dispatch shell stays
    # in its ancestry even when a provider strips all Outsourcerer variables.
    directory = home / "delegates"
    entering = action == "enter"
    if entering:
        directory.mkdir(mode=0o700, exist_ok=True)
    elif not directory.is_dir():
        return
    entries = [p for p in directory.iterdir() if p.name.isascii() and p.name.isdigit()]
    if not entering and not entries:
        return
    try:
        parents, starts = process_table()
    except NoProcessTable:
        # Codex sandboxes and slim images have no usable ps. Ordinary jobs keep the
        # depth guard they always had. A team member is still refused.
        if os.environ.get("OSRC_TEAM_JOB"):
            raise
        return
    chain = ancestors(parents)[1:]
    for path in entries:
        pid = int(path.name)
        if not entering and pid not in chain:
            continue
        try:
            pair = json.loads(path.read_bytes())
        except FileNotFoundError:
            continue
        require(pair[0] == pid, "invalid delegate record")
        live = pid in parents and (alive(pair) if os.name == "nt" else starts[pid] == pair[1])
        if entering and not live:
            path.unlink(missing_ok=True)
        elif not entering and live:
            raise ValueError("a delegate cannot launch another job")
    if entering:
        pid = os.getppid()
        require(pid in parents and pid > 1)
        save(directory / str(pid), stamp(pid) if os.name == "nt" else [pid, starts[pid]])
        print(pid)


def running(jd, team):
    return (team["state"] == "active" and not team.get("stop") and time.time() < (team["deadline"] or 0)
            and status(jd) in WORKING
            and not any((jd / key).exists() for key in
                        ("cancel-requested", "WRAPUP_NOW", ".cashcap.req", "disk-paused")))


def active(jd, team):
    return running(jd, team) and alive(team.get("broker")) and alive(team.get("lead"))


def caller(jd, team):
    require(active(jd, team), "team is no longer accepting work")
    chain = ancestors()
    require(team["broker"][0] in chain, "outside this team")
    if team["lead"][0] in chain:
        return "lead"
    for name, worker in team["workers"].items():
        if worker["state"] == "running" and worker["guard"][0] in chain and alive(worker["guard"]):
            return name
    raise ValueError("not a member of this team")


def reconcile(team):
    for worker in team["workers"].values():
        if worker["state"] == "reserved":
            if team["state"] != "active" or time.time() >= worker["until"]:
                worker["state"] = "abandoned"
        elif worker["state"] == "running" and not alive(worker["guard"]):
            if guard.survivors(worker["guard"][0]):
                continue
            if "exit" in worker:
                worker["state"] = "finished"
            else:
                worker["state"] = "stopped"


def close_team(jd, team):
    state = status(jd)
    if team["state"] in ("closed", "expired"):
        reconcile(team)
        return
    if team["deadline"] is not None:
        team["remaining"] = max(0, team["deadline"] - time.time())
        team["deadline"] = None
    if state == "timeout" or not team["remaining"]:
        team["state"] = "expired"
    elif state in ("done", "done?", "canceled") or (jd / "cancel-requested").exists():
        team["state"] = "closed"
    else:
        team["state"] = "parked"
    reconcile(team)


def request_stop(jd, pid):
    # The live group leaders do the signaling. A stale job record can only
    # produce an unacknowledged request, never a kill of a reused PID.
    with locked(jd) as team:
        broker = team.get("broker")
        if not broker:
            close_team(jd, team)
            return
        if os.name != "nt":
            require(broker[0] == int(pid))
        if alive(broker):
            team["stop"] = team["nonce"]
    end = time.monotonic() + 5
    while True:
        with locked(jd) as current:
            require(current["broker"] == broker and current["nonce"] == team["nonce"])
            reconcile(current)
            if not alive(broker) and not any(w["state"] == "running" for w in current["workers"].values()):
                require(not guard.survivors(broker[0]), "lead group still alive without a proven leader")
                return
        if time.monotonic() >= end:
            for name, worker in current["workers"].items():
                if worker["state"] == "running" and not alive(worker["guard"]):
                    raise ValueError(f"worker {name} still has a group without a proven leader")
            raise ValueError("team did not acknowledge shutdown")
        time.sleep(.1)


def resume(jd, old, team):
    with locked(old) as prior:
        require(status(old) in ("blocked", "interrupted", "failed", "permission-blocked", "wedged"),
                "only a parked or failed lead can resume")
        close_team(old, prior)
        require(prior["state"] == "parked" and not prior.get("successor"), "expired or already resumed")
        require(not any(w["state"] in LIVE for w in prior["workers"].values()), "workers still stopping")
        require(team["route"] == prior["route"], "resume needs the original lane, model and verb")
        require(Decimal(team["carry"]) >= Decimal(prior["spent"]), "missing previous spend")
        require(Decimal(team["cap"]) >= Decimal(prior["cap"]), "cannot discard the old cap")
        team.update(limit=prior["limit"], total=prior["total"], used=prior["used"],
                    remaining=prior["remaining"], deadline=None, previous=old.name, owner=prior["owner"],
                    exclude=prior["exclude"] + "," + team["exclude"])
        team["state"] = "active"
        prior["successor"] = jd.name
        save(jd / "team.json", team)


def create(jd, limit, total, seconds, old, owner, lane, model, dispatch, verb, cap, carry, paid):
    require(verb in ("run", "edit", "research"), "team leads support run, research or edit")
    require((lane, dispatch) in (("cc", "ccnative"), ("cx", "cxnative"), ("or", "ccor"),
                                ("or", "codexor")), "use Codex edit or Claude edit for team leads")
    if dispatch in ("cxnative", "codexor"):
        require(verb != "run", "read-only Codex cannot lead a team, use edit or research")
        mail.check_home(jd.parent.parent)
    else:
        require(verb != "research", "Claude research cannot lead a team, use Claude edit")
    require((lane == "or") == (paid == "1"), "paid teams need explicit spend approval")
    require(Decimal(cap) >= 0 and Decimal(carry) >= 0, "invalid team budget")
    if paid == "1":
        require(Decimal(cap) > Decimal(carry), "no cash budget left")
    team = dict(id=jd.name, owner=owner or "team-" + jd.name, workers={}, used=0,
                route=[lane, model, dispatch, verb], paid=paid == "1", cap=cap, carry=carry,
                spent=carry, exclude=os.environ.get("OSRC_EXCLUDE_MODELS", ""))
    team["state"] = "active"
    if old:
        resume(jd, job(jd.parent, old), team)
    else:
        require(all(re.fullmatch("[1-9][0-9]{0,5}", n) for n in (limit, total, seconds)),
                "team limits must be positive integers")
        require(int(limit) <= 32 and int(total) <= 500, "maximum 32 at once and 500 total")
        team.update(limit=int(limit), total=int(total), remaining=int(seconds), deadline=None)
        save(jd / "team.json", team)
    print(summary(team), file=sys.stderr)


def reserve(jd, team, name, task, *, who=None):
    require((who or caller(jd, team)) == "lead", "only the lead can launch a worker")
    require(re.fullmatch(ID, name) and name != "lead", "choose a short worker name")
    require(task.strip() and len(task) <= 32000, "give the worker a task of 1 to 32000 characters")
    reconcile(team)
    workers = team["workers"]
    require(name not in workers, "choose a fresh worker name")
    require(sum(w["state"] in LIVE for w in workers.values()) < team["limit"], "team full")
    require(team["used"] + sum(w["state"] == "reserved" for w in workers.values())
            < team["total"], "team launch budget spent")
    if team["paid"]:
        require(Decimal(team["spent"]) < Decimal(team["cap"]), "team cash cap reached")
    directory = jd / "workers" / name
    directory.mkdir(parents=True)
    (directory / "task").write_text(task, encoding="utf-8")
    worker = dict(until=time.time() + LEASE, nonce=os.urandom(16).hex(), model=team["route"][1])
    worker["state"] = "reserved"
    workers[name] = worker
    print(name)


def claim(jd, team, name, nonce):
    reconcile(team)
    worker = team["workers"][name]
    require(active(jd, team) and team["broker"][0] == os.getppid())
    require(worker["state"] == "reserved" and worker["nonce"] == nonce)
    require(team["used"] < team["total"], "launch budget spent")
    if team["paid"]:
        require(Decimal(team["spent"]) < Decimal(team["cap"]), "team cash cap reached")
    worker["guard"] = stamp(os.getpid())
    worker["state"] = "running"
    team["used"] += 1
    return worker["guard"]


def remaining(team):
    if team["deadline"] is not None:
        return max(0, team["deadline"] - time.time())
    return team["remaining"]


def summary(team):
    money = f" | ${team['spent']}/${team['cap']}" if Decimal(team["cap"]) > 0 else ""
    return (f"Team {team['id']} {team['state']} | {team['limit']} at once | "
            f"{team['used']}/{team['total']} launched | {int(remaining(team))}s left"
            f"{money} | {team['route'][0]} {team['route'][1]} {team['route'][3]}")


def public(team):
    view = {k: team[k] for k in ("state", "limit", "used", "total", "deadline", "spent", "cap")}
    view["remaining"] = remaining(team)
    view["workers"] = [dict(name=n, model=w["model"], state=w["state"], exit=w.get("exit"))
                       for n, w in team["workers"].items()]
    return view


def show(team):
    print("  " + summary(team))
    for w in public(team)["workers"]:
        code = "" if w["exit"] is None else f" (exit {w['exit']})"
        print(f"    {w['name']}  {w['model']}  {w['state']}{code}")


def question(who, job_id, kind, text):
    risks = {"money": "paid", "access": "irreversible", "delete": "irreversible",
             "publish": "publish", "work": ""}
    require(kind in risks, "use team ask work|money|delete|access|publish 'question'")
    risk = risks[kind]
    if not risk:
        for label, words in (
            ("paid", r"pay(s|ing|ments?)?|spend(s|ing)?|spent|cash|money|budgets?|cost(s|ing)?|"
                     r"purchas(e[ds]?|ing)|bill(s|ed|ing)?|paid"),
            ("publish", r"(publish|push)(es|ed|ing)?|releas(e[ds]?|ing)|deploy(s|ed|ing|ments?)?|"
                        r"send(s|ing)?|sent|post(s|ed|ing)?"),
            ("irreversible", r"delet(e[ds]?|ing|ions?)|remov(e[ds]?|ing|als?)|eras(e[ds]?|ing)|"
                             r"wip(e[ds]?|ing)|destroy(s|ed|ing)?|access(es|ed|ing)?|grant(s|ed|ing)?|"
                             r"permit(s|ted|ting)?|permissions?|credentials?|admins?|approv(e[ds]?|ing|als?)|"
                             r"authori[sz](e[ds]?|ing|ations?)")):
            if re.search(r"\b(?:" + words + r")\b", text, re.I):
                risk = label
                break
        if re.search(r"\$\s*\d", text):
            risk = "paid"
        if not risk and who != "lead":
            return None
    return ["--ask", text, "--why", f"Team {job_id} needs a {kind} decision before {who} "
            "can continue with this part of the assignment.",
            "--rec", "Keep this step paused until you have checked the request.",
            "--option", "Keep paused", "--option", "Discuss with me"] + (["--risk", risk] if risk else [])


def report(jd, owner, args):
    env = dict(os.environ, CLAUDE_CODE_SESSION_ID=owner, OSRC_HOME=str(jd.parent.parent))
    env.pop("OSRC_TEAM_JOB", None)
    env.pop("OSRC_TEAM_REQUEST", None)
    script = Path(__file__).resolve().parents[1] / "outsourcerer.sh"
    # Pass question fields directly to the report parser, never to global launch flags.
    run = 'OSRC_SOURCED=1 . "$0" && cmd_hub_report "$@"'
    proc = subprocess.run([bash(), "-c", run, str(script), *args], env=env,
                          capture_output=True, encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL, timeout=10)
    require(proc.returncode == 0, proc.stderr.strip() or "cannot send question to Mission Control")
    print(proc.stdout, end="")


def member(jd, op, *args, source=None):
    mail.validate([op, *args])
    with locked(jd) as team:
        if source is None:
            require(not mail.sandboxed(team), "use the Codex team request folder")
            who = caller(jd, team)
        else:
            require(mail.sandboxed(team) and team["broker"][0] == os.getpid() and active(jd, team),
                    "team is no longer accepting requests")
            who = source
            if who != "lead":
                row = team["workers"][who]
                require(row["state"] == "running" and alive(row["guard"]), "worker has stopped")
        if op == "worker":
            return reserve(jd, team, *args, who=who)
        if op == "list":
            reconcile(team)
            return show(team)
        if op == "report":
            require(who == "lead", "worker: use team ask work|money|delete|access|publish")
            flags = question(who, jd.name, "work", args[1]) if len(args) == 2 else args
        elif op == "ask":
            flags = question(who, jd.name, *args)
            if flags is None:
                return message(jd, team, op, args[1], who=who)
        else:
            return message(jd, team, op, *args, who=who)
    # Hub work must never hold the admission lock.
    report(jd, team["owner"], flags)


def message(jd, team, op, *args, who=None):
    who = who or caller(jd, team)
    workers = team["workers"]
    if op == "inbox":
        for name, w in workers.items():
            if who in ("lead", name) and "question" in w:
                print(json.dumps([name, w["question"], w.get("answer")], ensure_ascii=False), flush=True)
                if who == "lead" and "answer" not in w:
                    w["lead_read"] = True
    elif op == "ask":
        require(who != "lead" and len(args) == 1 and args[0].strip(), "use hub report --ask")
        w = workers[who]
        require("question" not in w or "answer" in w, "a question is already pending")
        w["question"] = args[0]
        # Each ask starts a new question, even when the text is identical.
        w.pop("lead_read", None)
        w.pop("answer", None)
    elif op == "reply":
        require(who == "lead" and len(args) == 2 and args[1].strip(), "only the lead can reply")
        w = workers[args[0]]
        require("question" in w and "answer" not in w, "no pending question")
        require(w.get("lead_read") is True, "run outsourcerer team inbox before replying")
        w["answer"] = args[1]
    elif op == "result":
        require(who == "lead" and len(args) == 1 and args[0] in workers)
        folder = jd / "workers" / args[0]
        log = folder / "last.txt"
        if not log.is_file():
            log = folder / "out.log"
        with log.open("rb") as stream:
            stream.seek(max(0, log.stat().st_size - 32000))
            print(stream.read().decode("utf-8", "replace"))
    else:
        raise ValueError("unknown team action")


def main(op, jobs, name, *args):
    if op == "home":
        return mail.check_home(Path(jobs).parent)
    if op == "boundary":
        return boundary(Path(jobs).parent, name)
    jd = job(Path(jobs), name)
    if op == "create":
        return create(jd, *args)
    if op == "stop":
        return request_stop(jd, *args)
    if op in mail.ACTIONS or op == "report":
        hint = os.environ.get("OSRC_TEAM_REQUEST")
        if hint:
            require(mail.sandboxed(json.loads((jd / "team.json").read_bytes())),
                    "this lane does not accept request folders")
            return mail.send(jd, Path(hint), [op, *args])
        return member(jd, op, *args)
    with locked(jd) as team:
        if op == "directory":
            require(mail.sandboxed(team))
            mail.check_home(jd.parent.parent)
            print(mail.folder(jd, team, caller(jd, team)))
        elif op == "report-owner":
            require(not mail.sandboxed(team) and caller(jd, team) == "lead",
                    "worker: use team ask work|money|delete|access|publish")
            print(team["owner"])
        elif op == "finish":
            close_team(jd, team)
        elif op == "meter":
            spent = max(Decimal(team["spent"]), Decimal(args[0]))
            team["spent"] = str(spent)
            print(spent)
        elif op in ("json", "show"):
            if (status(jd) not in WORKING + ("launching", "queued", "")
                    or not remaining(team) or
                    (team.get("broker") and not alive(team["broker"]))):
                close_team(jd, team)
            reconcile(team)
            if op == "json":
                print(json.dumps(public(team)))
            else:
                show(team)
        else:
            raise ValueError("unknown team action")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    os.umask(0o077)
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, KeyError, TypeError, ArithmeticError, subprocess.SubprocessError) as exc:
        sys.exit(f"team: {exc}")
