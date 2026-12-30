"""Derive Mission Control facts from a single export snapshot."""

import json
import os
import re
import sys
from collections import Counter, defaultdict

if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hub_cards import Cards, epoch
from hub_life import held, last_asked, norm, observe, question, settle, shipped_at, state


def seconds(value):
    if isinstance(value, (float, int)) and 0 < value < 10**11:
        return int(value)
    return int(epoch(value)) if isinstance(value, str) else 0


def plain(value):
    if not isinstance(value, str):
        return ""
    # The reason file can end halfway through the last line of a stream event.
    text = re.split(r'["\\]*,\s*\\?"[\w.-]+\\?"\s*:|\\?"(?:[,}]\s*\\?"?phase\b|[}\]]+\s*$)', value, maxsplit=1)[0]
    return text.rstrip(' "\\') if text != value else value


def sentence(value):
    """Keep the human part even if a runner appended a JSON envelope."""
    text = re.split(r'[{}]|\s*\\n', plain(value), maxsplit=1)[0]
    text = " ".join(text.split()).strip(' "\\')
    text = re.split(r'(?<=[.!?])\s+', text, maxsplit=1)[0]
    if len(text) > 160:
        text = text[:159].rsplit(" ", 1)[0] + "…"
    return text


def estimate_seconds(label):
    match = re.fullmatch(
        r"(?:about\s+|~\s*)?(\d+(?:\.\d+)?)\s*(minutes?|mins?|m|hours?|hrs?|h|days?|d)",
        label.strip(), re.I)
    if not match:
        return 86400
    unit = match[2][0].lower()
    return float(match[1]) * {"m": 60, "h": 3600, "d": 86400}[unit]


def github(value):
    """Accept an explicit slug or a GitHub remote. Retain only the two labels."""
    if not isinstance(value, str):
        return ""
    match = re.fullmatch(
        r"(?:(?:(?:https?|ssh|git)://)?(?:[^/@\s]+@)?(?:www\.)?github\.com[:/])?"
        r"([a-z0-9][a-z0-9-]*/[a-z0-9_.-]+?)(?:\.git)?/?", value, re.I)
    return match[1] if match and match[1].split("/")[1] not in (".", "..") else ""


def repository(row, default=""):
    slug = github(row.pop("repo", None)) or default
    if slug:
        row["repo"] = slug
    return slug


def plan(row):
    row = dict(row)
    specs = row.get("capSpec", row.get("cap"))
    windows = dict(row["windows"]) if isinstance(row.get("windows"), dict) else {}
    current = row.get("window") or ""
    if isinstance(row.get("used"), (int, float)):
        windows[current] = {"used": row["used"]}
    margins = []
    for name, window in windows.items():
        if not isinstance(window, dict) or not isinstance(window.get("used"), (int, float)):
            continue
        caps = []
        for meter, amount in re.findall(r"([\w-]+)\s*<=\s*([0-9.]+)", str(specs)):
            if (meter == name or meter in ("weekly", "week", "7d", "w") and re.search("7d|wk|week", name)
                    or meter in ("5h", "5-hour", "five-hour") and "5h" in name or not name):
                if amount.count(".") <= 1 and amount != "." and 0 <= float(amount) <= 100:
                    caps.append(float(amount))
        if isinstance(specs, (int, float)) and name == current:
            caps.append(specs)
        cap = min(caps, default=100)
        margins.append((max(0, round(cap - window["used"], 6)), cap, bool(caps)))
    if margins:
        usable, cap, capped = min(margins)
        row["usable"] = 0 if row.get("cap_tripped") else usable
        if capped:
            row.update(cap=cap, capSpec=specs)
    return row


def decisions(project, cards):
    result, closed = [], {}
    for source in project.get("decisions") or []:
        if not isinstance(source, dict):
            continue
        row = dict(source)
        owner = row.get("owner")
        if not owner or owner not in (project.get("members") or []):
            owner = project.get("id")
        kind = state(row)
        row.pop("ask", None)
        if kind == "note" or row.get("mainWait") or not question(row).strip():
            result.append(row)
            continue
        saved = cards.answered(owner, row) if cards else {}
        if saved:
            row.update(status="done", answer=saved.get("choice") or saved.get("note"),
                       answeredAt=saved.get("at"))
            row.setdefault("doneAt", saved.get("at"))
        elif kind == "wait":
            if not row.get("left"):
                row["ask"] = "owner"
            result.append(row)
            continue
        answer = row.get("answer") or row.get("a")
        if isinstance(answer, str) and state({"answer": answer}) == "done":
            row["answer"] = answer
            row.pop("closedBy", None)
            if not row.get("answeredAt") and row.get("doneAt"):
                row["answeredAt"] = row["doneAt"]
        else:
            row.pop("answer", None)
            row.pop("answeredAt", None)
            row["closedBy"] = "session"
        key = question(row).strip()
        # A later choice can differ. Never merge two distinct recorded answers.
        index = closed.get(key)
        if index is not None:
            prior = result[index]
            if not prior.get("answer") or not row.get("answer") or prior["answer"] == row["answer"]:
                if row.get("answer") and (not prior.get("answer") or
                        seconds(row.get("answeredAt")) > seconds(prior.get("answeredAt"))):
                    result[index] = row
                continue
        closed[key] = len(result)
        result.append(row)
    return result


REASONS = {
    "stalled": "The task stopped making progress.",
    "proof": "The checks failed and the task stopped.",
    "review": "The review ended without a verdict.",
    "limit": "The task reached a usage limit.",
    "question": "The session that started this task needs to answer a question.",
    "approval": "The task is waiting for approval.",
    "failed": "The task failed.",
    "finished": "The task ended.",
    "ready": "The work is ready for review.",
    "waiting": "The task is waiting.",
    "working": "The last report showed work in progress.",
}
STUCK = {"stalled", "proof", "review", "limit", "question", "failed"}
MODEL_NAME = re.compile(r"^to[\s_-]+(?:opus|sonnet|haiku|gpt|codex|gemini|claude)[\d._-]*(?:\s|$)", re.I)


RUN_NAME = re.compile(r"^\s*(?:\S+ )?(\w+) [0-9a-f]{12}$")


def readable(row, task):
    """A name a person can recognise, from the brief, the session's own label or the start time."""
    short = str(row.get("short", ""))
    if MODEL_NAME.match(short):
        title = sentence(task)
        if title and not MODEL_NAME.match(title):
            return title
        rest = MODEL_NAME.sub("", short).strip()
        return {"orch": "Coordination"}.get(rest.lower(), rest[:1].upper() + rest[1:]) or "Unnamed task"
    run, day = RUN_NAME.match(short), re.match(r"(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)", str(row.get("id", "")))
    if run and day and 1 <= int(day[2]) <= 12:
        month = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()[int(day[2]) - 1]
        return f"{run[1].capitalize()} run from {int(day[3])} {month}, {day[4]}:{day[5]}"
    return short


def track(source, repo, alert, reported, marked, shipped):
    row = dict(source)
    repository(row, repo)
    task = row.pop("_task", None) or row.get("task")
    if row.get("short"):
        row["short"] = readable(row, task)
        if row["short"] == "Unnamed task":
            row["unnamed"] = True
    if "note" in row:
        row["note"] = plain(row["note"])
    reason = row.get("attention") or row.get("state") or "waiting"
    stopped = seconds(alert.get("since")) if reason == "stalled" else 0
    # A stopped session can still write a heartbeat, so its stop time wins over its last sign of life.
    since = (stopped or seconds(row.get("activeAt")) or seconds(alert.get("since"))
             or seconds(row.get("since")) or seconds(row.get("startedAt")) or reported)
    if reason == "stalled" and marked and seconds(alert.get("since") or since) <= marked:
        reason = "waiting"
        row.update(attention=reason, attentionState=reason)
    settled = reason == "approval" and shipped and since <= shipped   # shipping answered what was open then
    owner = held(dict(row, activeAt=since), shipped)
    # A cached export can be restored before the next screen read.
    if settled and held(row):
        row["heldAtShip"] = True
    else:
        row.pop("heldAtShip", None)
    if owner:
        row["attentionState"] = "needs-you"
    elif reason in STUCK or reason == "approval":
        row["attentionState"] = "stuck"
    if row.get("left") or settled:
        row.pop("attentionState", None)
    note = sentence(row.get("prompt") or row.get("note"))
    if re.fullmatch(r"(?:interactive session|auto-detached run|[\w-]+)(?:;.*)?", note, re.I):
        note = ""
    # The alert's own text is written for the watching session, so the page gets the plain reason.
    why = REASONS[reason] if reason in ("limit", "proof", "review", "stalled") else ""
    if row.get("left"):
        why = "Not finished when its session moved on."
    row.update(ask="owner" if owner else "lead", since=since,
               why=why or note or REASONS.get(reason, "No reason was reported."))
    return row


def counts(project, working):
    """Count live sessions separately from the board's last reported stages."""
    rows = project.get("lanes", [])
    tasks = rows + project.get("jobsWaiting", [])
    asks = [r for r in project["decisions"] if r.get("ask") == "owner" and not r.get("snooze")]
    asks += [r for r in tasks if r["ask"] == "owner"]
    stuck = [r for r in tasks if r.get("attentionState") == "stuck"]
    ids = {str(r.get("id")) for r in tasks} | {str(r.get("lane")) for r in rows}
    stuck += [a for a in project.get("alerts") or [] if a.get("kind") == "stalled" and a.get("lane") not in ids]
    stages, seen = Counter(), set()
    for row in rows:
        # Board pieces with identical labels, stage and percent share a display row.
        if project.get("boardTracks") and not any(row.get(k) for k in ("session", "unnamed", "team", "state")):
            key = tuple(str(row.get(k)) for k in ("orch", "short", "status", "pct", "attention"))
            if key in seen:
                continue
            seen.add(key)
        reason = row.get("attention")
        if reason == "finished":
            stages["finished"] += 1
        elif reason == "waiting":
            stages["notStarted"] += 1
        elif reason in ("working", "ready"):
            stages["inProgress"] += 1
    project["counts"] = dict(decide=len(asks), stuck=len(stuck), working=working,
                             inProgress=stages["inProgress"], notStarted=stages["notStarted"],
                             finished=stages["finished"], total=sum(stages.values()))
    return asks, stuck


def project_facts(source, cards, now, extra):
    p = dict(source)
    history = p.get("history")
    if isinstance(history, dict):
        history = p["history"] = dict(history)
    repo = repository(p, repository(history) if isinstance(history, dict) else "")
    reported = seconds(p.get("reportedAt"))
    eta = p.get("eta") or (p.get("reported") or {}).get("eta")
    if reported and isinstance(eta, str) and eta:
        p.update(etaSaid=reported, etaPast=now >= reported + estimate_seconds(eta))
    shipped = shipped_at(p)
    marked = shipped if p.get("shippedBy") == "user" else 0
    alerts = {a["lane"]: a for a in p.get("alerts") or [] if a.get("kind") == "stalled" and a.get("lane")}
    if marked:
        p["alerts"] = [a for a in p.get("alerts") or []
                       if a.get("kind") != "stalled" or seconds(a.get("since")) > marked]
    for key in ("lanes", "jobsWaiting", "proofStops"):
        if key in p:
            rows = [track(r, repo, alerts.get(r.get("id"), {}), reported, marked, shipped)
                    for r in p[key] or [] if isinstance(r, dict)]
            if key == "jobsWaiting":
                rows = [r for r in rows if r.get("attention") != "waiting"]
            p[key] = rows
    p["decisions"] = decisions(p, cards)
    working = sum(o.get("state") == "working" for o in p.get("orchestrators") or []) + extra
    running = sum(r.get("state") == "working" and r.get("attention") == "working" and not r.get("ended")
                  for r in p.get("lanes", []))
    if p.get("boardTracks") or not p.get("lanes"):
        running = max(running, p.get("sessionsNow") or 0)
    if p.get("liveLanes") and not running and not any(r.get("state") for r in p.get("lanes", [])):
        running = 1
    working += running
    p["active"] = bool(working or p.get("liveLanes"))
    asks, stuck = counts(p, working)
    p.pop("reopened", None)
    if shipped or (p.get("status") == "shipped" and not p.get("restoredAt")):
        if p["active"]:
            p["reopened"] = "Work has started again."
        elif any((last_asked(r) or seconds(r.get("since"))) > shipped for r in asks):
            p["reopened"] = "A new question needs your answer."
        elif not marked and any(seconds(r.get("since")) > shipped for r in stuck):
            p["reopened"] = "A task has stopped since this shipped."
    if p["active"] or p.get("reopened") or (stuck and p.get("status") != "shipped"):
        p["quiet"] = False
    return p


def facts(doc, now, cards=None):
    out = dict(doc)
    if "limits" in doc:
        out["limits"] = [plan(r) for r in doc["limits"]]
    if "projects" not in doc:
        return out
    labels, extra = defaultdict(set), Counter()
    projects = [p for p in (settle(p, now) for p in doc["projects"]) if p]
    for p in projects:
        repo = github(p.get("repo")) or github((p.get("history") or {}).get("repo"))
        short = re.sub("[-_]+", " ", repo.split("/")[-1])
        for label in (p.get("name"), p.get("folder"), p.get("projectKey"), repo, short):
            if label and p.get("id") and p["id"] != "unowned" and p.get("life") != "left":   # work elsewhere does not revive it
                labels[norm(label)].add(p.get("id"))
    if "also" in doc:
        out["also"] = []
        for source in doc["also"]:
            item = dict(source)
            item.pop("projectId", None)
            matches = labels[norm(item.get("project") or item.get("name") or "")]
            if len(matches) == 1:
                item["projectId"] = next(iter(matches))
                if item.get("state") == "working":
                    extra[item["projectId"]] += 1
            out["also"].append(item)
    out["projects"] = [project_facts(p, cards, now, extra[p.get("id")]) for p in projects]
    return out


def refusal(error):
    for prefix, message in (
        ("Question withdrawn or unknown", "This question was withdrawn."),
        ("Question withdrawn", "This question was withdrawn or already closed."),
        ("Question changed", "The question changed. Read it again before answering."),
        ("Already delivered", "The session already received your answer."),
        ("Open the original", "Open the original session to answer this question."),
        ("Possible secret", "Your answer may contain a secret. Remove it and try again."),
        ("Give the person", "Choose an answer or write a note."),
        ("Empty answer", "Choose an answer or write a note."),
        ("forbidden", "Reopen Mission Control to answer."),
    ):
        if error.startswith(prefix):
            return message + " Nothing was sent."
    return "Your answer could not be saved. Nothing was sent."


if __name__ == "__main__":
    data = json.load(sys.stdin.buffer)
    cards = Cards(sys.argv[1])
    if "projects" in data:
        data = cards.deck(data, export_at=data["generated_at"])
        home = os.path.expanduser("~/.claude/")
        observe(data, os.environ.get("OSRC_CLAUDE_SESSIONS_DIR") or home + "sessions",
                os.environ.get("OSRC_CLAUDE_PROJECTS_DIR") or home + "projects")
    print(json.dumps(facts(data, data["generated_at"], cards), separators=(",", ":")))
