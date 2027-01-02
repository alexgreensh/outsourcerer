"""Drive only job-owned T3 Code threads. The CLI is the sole source of remote state."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hub_cards import Cards, answer_state, read, scan_words, stamp, valid, write

ID = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.:-]{0,199}")
FAILED = {"failed", "cancelled", "interrupted", "rolled_back", "stopped", "canceled"}
STOP = "Stop requested. Press Stop in T3. Waiting for confirmation."
LOST = "May have started. Check T3. Do not retry the launch."
LET_GO = "Let go. T3 was not stopped and may still be running."
UNKNOWN = "Server unavailable or thread missing. Restore T3, then resume this job."


def clean(value, length=160):
    return " ".join("".join(c if c.isprintable() else " " for c in str(value or "")).split())[:length]


def cli(*args, data="", timeout=8):
    # No job consent, account overrides, session tokens or shell hooks in the engine environment.
    keep = ("PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "TEMP", "TMP",
            "USERPROFILE", "SystemRoot", "SYSTEMROOT", "LOCALAPPDATA", "APPDATA", "PATHEXT",
            "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "T3CODE_HOME", "T3CODE_BASE_DIR")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(OUTSOURCERER_DEPTH="1", OUTSOURCERER_MAX_DEPTH="1", DO_NOT_TRACK="1")
    try:
        p = subprocess.run(["t3", *args], input=data.encode(), env=env, timeout=timeout,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except (OSError, subprocess.TimeoutExpired):
        return -1, None, ""
    err = p.stderr.decode(errors="replace")
    if "--help" in args:
        return p.returncode, p.stdout.decode(errors="replace"), err
    try:
        return p.returncode, json.loads(p.stdout), err
    except (ValueError, UnicodeError):
        return p.returncode, None, err


def doctor():
    if not shutil.which("t3"):
        return "not installed"
    rc, helptext, _ = cli("thread", "start", "--help", timeout=4)
    if rc or not all(x in helptext for x in ("--local", "--json", "--provider", "--model", "--title")):
        return "version too old for thread start"
    rc, rows, err = cli("thread", "list", "--json", timeout=4)
    if rc == 0 and isinstance(rows, list):
        return "ready"
    if re.search("unknown (command|option)|update t3|no .* tool|unexpected .* result", err, re.I):
        return "version too old for this server"
    if "project" in err.lower() and "server" not in err.lower():
        return "ready (open this project in T3 first)"
    return "installed but no server running or reachable. Start it with t3 serve"


def threads():
    rc, rows, _ = cli("thread", "list", "--json", timeout=4)
    return [r for r in rows if isinstance(r, dict) and isinstance(r.get("threadId"), str) and ID.fullmatch(r["threadId"])] \
        if rc == 0 and isinstance(rows, list) else []


def external(jobs):
    owned, titles, seen = set(), set(), set()
    for path in jobs.glob("*/t3.json"):
        try:
            info = read(path, {})
            owned.add(info.get("id"))
            titles.add(info.get("title"))
        except (OSError, ValueError, AttributeError):
            continue
    for row in threads():
        tid = row["threadId"]
        if tid in owned or tid in seen or clean(row.get("title")) in titles:
            continue
        seen.add(tid)
        status = clean(row.get("status"), 32)
        state = "blocked" if row.get("waitingForInput") else {
            "running": "working", "completed": "done", "waiting": "blocked"
        }.get(status, "failed" if status in FAILED else status or "unknown")
        yield dict(schema_version="1", session_id="t3:" + tid, owner="external", harness="t3",
                   lane=None, requested_model=model(row), observed_model="unknown", effort=None,
                   endpoint=None, harness_pid=None, pid_start=None, started_at=None, state=state,
                   state_evidence="T3 Code (read-only)", composer_state="unknown", claim=None,
                   task_summary="T3 (read-only) " + clean(row.get("title"), 96),
                   last_receipt=None, source_generation=None, read_only=True)


def model(row):
    return clean(row.get("providerInstanceId"), 80) + "/" + clean(row.get("model"), 128)


def show(tid):
    if not ID.fullmatch(tid):
        return None
    rc, doc, _ = cli("thread", "show", tid, "--json")
    if rc not in (0, 1, 2) or not isinstance(doc, dict):
        return None
    t = doc.get("thread")
    if not isinstance(t, dict) or t.get("threadId") != tid:
        return None
    if rc == 2:
        t["waitingForInput"] = True
    if rc == 1 and t.get("status") not in FAILED:
        return None
    return doc


def phase(job, info, state, note):
    if (job / "t3-stop").exists() and state not in ("failed", "checking"):
        state, note = "stop_requested", STOP
    if ((info.get("phase"), info.get("note")) == (state, note)
            and read(job / "t3.json", {}) == info):
        return
    info.update(phase=state, note=note)
    write(job / "t3.json", info)
    tmp = job / "t3-progress"
    tmp.write_text("T3 " + note + "\n", encoding="utf-8")
    os.replace(tmp, job / "progress")
    print(">>> [T3] " + note, flush=True)


def request_stop(job):
    (job / "t3-stop").touch()
    print(STOP, flush=True)


def recover(job, info):
    rows = [r for r in threads() if r.get("title") == info["title"]]
    if len(rows) == 1:
        tid = rows[0]["threadId"]
        doc = show(tid)
        if (doc and doc["thread"].get("title") == info["title"] and model(doc["thread"]) == info["model"]
                and any(m.get("role") == "user" and isinstance(m.get("text"), str)
                        and digest(m["text"]) == info["promptHash"] for m in messages(doc))):
            info["id"] = tid
            phase(job, info, "watching", "Recovered " + tid)
            return
    phase(job, info, "uncertain", LOST)


def digest(prompt):
    return hashlib.sha256(prompt.strip().encode()).hexdigest()


def launch(job, selected, prompt):
    provider, slug = selected.split("/", 1)
    info = dict(model=selected, title="Outsourcerer " + uuid.uuid4().hex, cwd=os.getcwd(),
                promptHash=digest(prompt))
    # Persist the unique title before any request. Resume only ever lists and reads.
    phase(job, info, "starting", "Starting " + selected)
    if (job / "t3-stop").exists():
        phase(job, info, "failed", "Stop requested before launch")
        return info
    rc, result, _ = cli("thread", "start", ".", "-", "--local", "--provider", provider,
                        "--model", slug, "--title", info["title"], "--json", data=prompt, timeout=30)
    if (isinstance(result, dict) and isinstance(result.get("threadId"), str)
            and ID.fullmatch(result["threadId"]) and rc in (0, 1, 2)):
        info.update(id=result["threadId"], run=result.get("runId"))
        phase(job, info, "watching", "Thread " + info["id"])
        if rc == 1 and result.get("status") in FAILED:
            phase(job, info, "failed", "Thread " + info["id"] + " " + result["status"])
    else:
        recover(job, info)
    return info


def messages(doc):
    return [m for m in doc.get("messages") or [] if isinstance(m, dict)]


def question(doc):
    t = doc["thread"]
    if not (t.get("pendingRequestCount") or t.get("waitingForInput")
            or (t.get("status") == "waiting" and "pendingRequestCount" not in t)):
        return None
    run = t.get("activeRunId") or t.get("latestRunId")
    latest = next((m.get("text") for m in reversed(messages(doc)) if m.get("role") == "assistant"
                   and (not run or m.get("runId") in (None, run))), "")
    text = clean(latest, 700) or "T3 is waiting for input. Check the question in T3."
    # The CLI may omit request IDs. Never use a clock or a whole response as an identity.
    request = t.get("pendingRequestId") or t.get("pendingRequestIds")
    identity = [t["threadId"], request or [run, latest]]
    key = "T3" + hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()[:24]
    return key, text


def sync_question(cards, owner, info, current):
    key = current[0] if current else None
    if info.get("question") == key:
        return
    with cards.lock(owner):
        path = cards.path("decisions", owner)
        path.parent.mkdir(mode=0o700, exist_ok=True)
        rows = read(path, [])
        for row in rows:
            if row.get("id") == info.get("question"):
                row.update(status="done", doneAt=stamp(time.time()))
        if key and not any(r.get("id") == key for r in rows):
            rows.append(dict(id=key, q=current[1], status="wait", askedAt=stamp(time.time()),
                             thread=key, short="T3 needs input", risk="Sent to T3",
                             why="Job " + owner + " · " + info["model"],
                             rec="Check T3 first. Answer in one place only.", options=[]))
        write(path, rows)
        info["question"] = key


def answer(job, info, cards, key):
    owner = job.name
    if key in info.get("claimed", []):
        return "Delivery unconfirmed. Answer in T3 if still needed."
    with cards.lock(owner):
        row = cards.questions(owner).get(key)
        if not row:
            return ""
        rec = cards.answered(owner, row)
        if answer_state(row, rec) != "answered" or rec.get("questionRevision") is None:
            return ""
        words = rec.get("note") or rec.get("choice")
        if not words:
            return ""
        scan_words(words)
        fresh = show(info["id"])
        if not fresh or question(fresh) != (key, row["q"]):
            return ""
        if fresh["thread"].get("pendingRequestCount", 1) != 1:
            return "Multiple requests. Answer in T3."
        if model(fresh["thread"]) != info["model"] or (job / "t3-stop").exists():
            return "Model changed or stop requested. Check T3."
        # A crash between the claim and delivery costs a manual check, never a second send.
        info.setdefault("claimed", []).append(key)
        write(job / "t3.json", info)
        rc, result, _ = cli("thread", "send", info["id"], "-", "--json", data=words)
        if (rc == 0 and isinstance(result, dict) and result.get("delivery") == "answered"
                and result.get("threadId") == info["id"]):
            rec.update(deliveredAt=stamp(time.time()))
            write(cards.hub / "answers" / (owner + "--" + key + ".json"), rec)
            return "Answer sent. Waiting for T3."
        return "Delivery unconfirmed. Check T3 before answering there."


def observe(job, info, cards):
    tid = info["id"]
    doc = show(tid)
    if not doc:
        phase(job, info, "unknown", UNKNOWN)
        return
    t = doc["thread"]
    status = t.get("status")
    turns = messages(doc)
    if any(m.get("role") == "user" and m.get("creationSource") in ("web", "mobile") for m in turns):
        info["steered"] = True
    current = None if (job / "t3-stop").exists() or status in FAILED else question(doc)
    previous = info.get("question")
    sync_question(cards, job.name, info, current)
    if current:
        note = "Input needed. See hub waiting or T3."
        if info.get("phase") != "waiting" or previous != current[0]:
            phase(job, info, "waiting", note)
        if not (job / "t3-stop").exists():
            msg = answer(job, info, cards, current[0])
            if msg:
                phase(job, info, "waiting", msg)
        return
    if status not in FAILED and (t.get("activeRunId") or status in ("running", "queued", "starting", "working", "waiting")):
        phase(job, info, "watching", ("Steered in T3. " if info.get("steered") else "") + tid)
        return
    if status in FAILED:
        phase(job, info, "failed", tid + " " + status)
        return
    if status != "completed":
        phase(job, info, "unknown", "Unconfirmed T3 state. Check " + tid)
        return
    latest = t.get("latestRunId")
    reply = next((m.get("text") for m in reversed(turns) if m.get("role") == "assistant"
                  and (not latest or m.get("runId") == latest)), None)
    if not isinstance(reply, str) or not reply.strip():
        phase(job, info, "failed", "No assistant result for the last T3 turn")
        return
    by = model(t) if model(t) != "/" else info["model"]
    label = "T3 Code " + tid + " · " + by + (" · steered in T3" if info.get("steered") else "")
    if by != info["model"]:
        label += " (requested " + info["model"] + ")"
    result = label + "\n" + reply.rstrip() + "\n"
    (job / "last.txt").write_text(result, encoding="utf-8")
    print(result, end="", flush=True)
    phase(job, info, "checking", "Returned for checks. " + tid)


def monitor(job, home, selected=None):
    cards = Cards(home)
    valid(job.name)
    with cards.lock("monitor-" + job.name):
        info = read(job / "t3.json", None)
        if info is None:
            if not selected:
                raise ValueError("No saved T3 launch")
            info = launch(job, selected, sys.stdin.buffer.read().decode("utf-8"))
        else:
            os.chdir(info["cwd"])
        while info["phase"] not in ("failed", "checking"):
            if info.get("id"):
                observe(job, info, cards)
            else:
                recover(job, info)
            # One last look first: a real ending always wins over letting go.
            if info["phase"] not in ("failed", "checking") and (job / "t3-let-go").exists():
                sync_question(cards, job.name, info, None)
                phase(job, info, "failed", LET_GO)
            if info["phase"] not in ("failed", "checking"):
                time.sleep(3 if info["phase"] in ("watching", "waiting") else 10)
        return 0 if info["phase"] == "checking" else 1


def main():
    os.umask(0o077)
    action, home, *args = sys.argv[1:]
    if action == "doctor":
        print(doctor())
    elif action == "external":
        print(json.dumps(list(external(Path(home) / "jobs"))))
    elif action == "stop":
        request_stop(Path(args[0]))
    elif action == "monitor":
        return monitor(Path(args[0]), home, *args[1:])
    else:
        raise ValueError("Unknown T3 action")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        print("T3 observation interrupted (%s). Check the thread and resume the job." %
              type(exc).__name__, file=sys.stderr)
        sys.exit(1)
