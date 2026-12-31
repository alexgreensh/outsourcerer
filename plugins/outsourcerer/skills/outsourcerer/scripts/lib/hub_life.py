"""Whether a Mission Control card still describes something real.

A card, a question and an agent row each belong to a session. The session decides how long they stay:
its report never outlives it, and a question it asked is settled once the person has talked to it since.
Nothing is deleted. Whatever is over is marked, and the page folds it away.
"""

import glob
import json
import os
import re
from datetime import datetime

HOUR, DAY = 3600, 86400
CHUNK = 1 << 20
CLOSED = "done decided answered closed resolved approved settled declined dropped".split()
KEEP_DAYS = os.environ.get("OSRC_HUB_SHIPPED_DAYS", "7")
KEEP = int(KEEP_DAYS if KEEP_DAYS.isdigit() else 7) * DAY
OVER = {"done", "merged", "canceled", "closed", "shipped", "failed"}


def seconds(value):
    if isinstance(value, (int, float)):
        return int(value / 1000 if value > 1e11 else value) if value > 0 else 0
    try:
        return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())
    except (AttributeError, TypeError, ValueError, OSError, OverflowError):
        return 0


# ---- what the sessions themselves say (export only) ----------------------------------------------
def typed(line):
    """When this transcript line is something the person typed: its time, else 0."""
    if b'"user"' not in line:
        return 0
    try:
        row = json.loads(line)
    except ValueError:
        return 0
    if (not isinstance(row, dict) or row.get("type") != "user" or row.get("isMeta") or row.get("isSidechain")
            or row.get("isCompactSummary") or row.get("promptSource") == "system"):
        return 0
    text = (row.get("message") or {}).get("content")
    if isinstance(text, list):
        text = " ".join(p.get("text") or "" for p in text if isinstance(p, dict) and p.get("type") == "text")
    text = text.strip() if isinstance(text, str) else ""
    if not text or text.startswith(("<", "[Request interrupted", "Caveat:", "This session is being continued")):
        return 0
    return seconds(row.get("timestamp"))


def said_since(path, since):
    """Read back to the question, regardless of how much output followed it."""
    found = []
    try:
        with open(path, "rb") as handle:
            at, tail = handle.seek(0, os.SEEK_END), []
            while at > 0:
                step = min(CHUNK, at)
                at -= step
                handle.seek(at)
                lines = handle.read(step).split(b"\n")
                if at and len(lines) == 1:
                    tail.append(lines[0])
                    continue
                lines[-1] += b"".join(reversed(tail))
                tail = [lines.pop(0)] if at else []
                for line in reversed(lines):
                    when = typed(line)
                    if when and when <= since:
                        return found
                    if when:
                        found.append(when)
    except OSError:
        pass
    return found


def records(folder):
    """Each open session's own record: its current name and when it began."""
    found = {}
    for path in glob.glob(os.path.join(glob.escape(folder), "*.json")):
        try:
            if not os.path.islink(path):
                with open(path, encoding="utf-8") as handle:
                    row = json.load(handle)
                if seconds(row.get("startedAt")) >= seconds(found.get(row["sessionId"], {}).get("startedAt")):
                    found[row["sessionId"]] = row
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return found


def norm(value):
    return " ".join(str(value).casefold().split())


def question(row):
    return next((str(row[k]) for k in ("q", "question", "title", "name", "short", "what", "text", "decision")
                 if isinstance(row.get(k), (str, int)) and str(row[k]).strip()), "")


def state(row):
    status = norm(row.get("status", ""))
    if status in ("note", "rule", "info"):
        return "note"
    answer = any(isinstance(row.get(k), str) and norm(row[k]) and not re.fullmatch(
        r"pending|tbd|waiting|none|open|n/?a|[?.-]+", norm(row[k])) for k in ("a", "answer"))
    if status in CLOSED or (not status and answer):
        return "done"
    if (not status and not row.get("q") and not row.get("question") and not row.get("options")
            and not row.get("rec") and not question(row).rstrip().endswith("?")):
        return "note"
    return "wait"


def waits(row):
    return isinstance(row, dict) and state(row) == "wait"


def last_asked(row):
    return max(seconds(row.get("askedAt")), seconds(row.get("confirmedAt")))


def asker(project, row):
    """The session a question belongs to."""
    orchs = project.get("orchestrators") or []
    by_id = {o.get("id"): o for o in orchs}
    return by_id.get(row.get("owner")) or by_id.get(project.get("id")) or (orchs[0] if orchs else None)


def observe(doc, sessions, transcripts):
    """Add to every orchestrator what only its own files know."""
    known = records(sessions)
    for project in doc.get("projects") or []:
        for orch in project.get("orchestrators") or []:
            sid = str(orch.get("id") or "")
            row = known.get(sid) if orch.get("state") != "gone" else None
            if row:
                name = " ".join(str(row.get("name") or "").split())[:80]
                orch.update(startedAt=seconds(row.get("startedAt")), nameSince=seconds(row.get("nameSince")))
                if name:
                    orch["name"] = name
            asked = [d for d in project.get("decisions") or [] if waits(d) and asker(project, d) is orch]
            if asked:
                paths = glob.glob(os.path.join(glob.escape(transcripts), "*", glob.escape(sid) + ".jsonl"))
                since = min(filter(None, map(last_asked, asked)), default=0)
                said = [t for path in paths if since for t in said_since(path, since)]
                orch["saidAt"] = max(said, default=0)
                for row in asked:    # the first words after it was asked: later talk must not reopen it
                    row["saidAt"] = min((t for t in said if t > last_asked(row)), default=0)
    doc["projects"] = [card for p in doc.get("projects") or [] for card in split(p)]
    return doc


def shipped_at(project):
    """A job can change the displayed status. Only a restore cancels a reported shipment."""
    if "shipped" not in (project.get("status"), (project.get("reported") or {}).get("status")):
        return 0
    shipped = seconds(project.get("shippedAt")) or seconds(project.get("reportedAt"))
    return shipped if shipped > seconds(project.get("restoredAt")) else 0


def workers(project):
    """A board's tracks have no job state. Its workers belong to the reporting session."""
    return (sum(o.get("boardWorkers", 0) for o in project.get("orchestrators") or [])
            + sum(r.get("state") == "working" and r.get("attention", "working") == "working" and not r.get("ended")
                  for r in project.get("lanes") or []))


def occupied(project):
    """A job that went quiet or hit a limit is still running, though it does not count as working."""
    return workers(project) or any(r.get("state") == "working" and r.get("attention") in ("stalled", "limit") and not r.get("ended")
                                   for r in project.get("lanes") or [])


def split(project):
    """A session that began after the project shipped is new work, so it gets its own card."""
    said = project.get("reported") or {}
    shipped = shipped_at(project)
    orchs = project.get("orchestrators") or []
    fresh = [o for o in orchs if o.get("state") != "gone" and o.get("name") and o.get("id") != project.get("id")
             and shipped and seconds(o.get("startedAt")) > shipped]
    if not fresh:
        return [project]
    cards, gone = [], {o["id"] for o in fresh}
    for orch in fresh:
        mine = {key: [r for r in project.get(key) or [] if r.get("owner" if key == "decisions" else "orch") == orch["id"]]
                for key in ("lanes", "decisions", "jobsWaiting", "alerts")}
        own = dict(mine, orchestrators=[orch])
        running, busy = workers(own), occupied(own)
        card = {k: project[k] for k in ("folder", "repo", "order", "exported_at", "cardStaleMin", "decisionStaleH") if k in project}
        card.update(mine, id=orch["id"], name=orch["name"], status="building" if busy or orch.get("state") == "working" else "idle",
                    orchestrators=[orch], liveLanes=int(bool(busy)), sessionsNow=running, quiet=False,
                    updatedAt=datetime.fromtimestamp(orch.get("lastAt") or 0).astimezone().isoformat())
        cards.append(card)
    rest = dict(project, orchestrators=[o for o in orchs if o.get("id") not in gone],
                members=[m for m in project.get("members") or [] if m not in gone])
    for key, tag in (("lanes", "orch"), ("decisions", "owner"), ("jobsWaiting", "orch"), ("alerts", "orch")):
        if key in rest:
            rest[key] = [r for r in rest[key] or [] if r.get(tag) not in gone]
    busy = occupied(rest)
    rest.update(liveLanes=int(bool(busy)), sessionsNow=workers(rest))
    if not busy and rest.get("status") != "shipped":
        rest.update({k: said[k] for k in ("pct", "next", "summary") if said.get(k)}, status="shipped", source="report")
    return cards + [rest]


# ---- what that means now (every read) ------------------------------------------------------------
def heard(project, orch):
    """The last sign of life from this session. Its own report counts."""
    own = orch.get("id") == project.get("id") or len(project.get("orchestrators") or []) == 1
    return max(orch.get("lastAt") or 0, seconds(project.get("reportedAt")) if own else 0)


def last_sign(project):
    """When anything of this card last moved. A session that left no trace of its own is as recent as its work."""
    last = max((heard(project, o) for o in project.get("orchestrators") or []), default=0)
    return last or max((seconds(r.get("activeAt")) for r in project.get("lanes") or [] if isinstance(r, dict)), default=0)


def life(project, now):
    """live: a session or a running job is behind it. closed: it ended today. left: nobody is coming back."""
    orchs = project.get("orchestrators") or []
    if not orchs:
        return ""          # nothing known about its session, so nothing is claimed
    state = "live" if project.get("liveLanes") or any(o.get("state") != "gone" for o in orchs) else "closed"
    if state == "closed" and not last_sign(project):
        return ""
    if state == "closed" and now - last_sign(project) >= DAY:
        state = "left"
    return state


def question_left(row, orch, now, last):
    """Why and since when an open question no longer needs an answer: ended, talked, or "" while it does."""
    if orch.get("state") == "gone" and last and now - last >= DAY:
        return "ended", last
    asked = last_asked(row)
    said = seconds(row.get("saidAt", orch.get("saidAt")))
    # The hour is the session's time to ask again if the talk was about something else.
    if asked and said > asked and now - said >= HOUR:
        return "talked", said
    return "", 0


def questions(p, now):
    """The card's questions, each open one marked when nobody waits for its answer any more."""
    rows, last = [], last_sign(p)
    for row in p.get("decisions") or []:
        orch = asker(p, row) if waits(row) else None
        if orch:
            row = {k: v for k, v in row.items() if k not in ("left", "leftAt")}
            why, at = question_left(row, orch, now, heard(p, orch) or last)
            if why:
                row.update(left=why, leftAt=at)
        rows.append(row)
    return rows


def activity(row):
    return seconds(row.get("activeAt")) or seconds(row.get("since")) or seconds(row.get("startedAt"))


def held(row, shipped=0, reported=0):
    """A permission prompt only a person can clear. Shipping answered the ones that were open then."""
    owner = row.get("ask") == "owner" or row.get("heldAtShip") is True
    return (row.get("attention") == "approval" and owner and not row.get("ended")
            and (not shipped or (activity(row) or reported) > shipped))


def settle(source, now):
    p = dict(source)
    if p.get("id") == "unowned":
        return loose(p, now)
    state, orchs = life(p, now), p.get("orchestrators") or []
    if not state:
        return p
    last = last_sign(p)
    shipped, reported = shipped_at(p), seconds(p.get("reportedAt"))
    left = state == "left"
    if left and any(held(r, shipped, reported) for key in ("lanes", "jobsWaiting") for r in p.get(key) or [] if isinstance(r, dict)):
        state = "closed"    # its session is gone, but a prompt still waits for a person
    p["life"] = state
    if state != "live":
        p["endedAt"] = last
        if state == "left" and not p.get("exportError") and now - max(last, *(seconds(p.get(k)) for k in ("shippedAt", "restoredAt"))) >= KEEP:
            return None    # its saved card stays on disk and comes back when the session does
    by_id = {o.get("id"): o for o in orchs}
    p["decisions"] = questions(p, now)
    lead = by_id.get(p.get("id")) or max(orchs, key=lambda o: o.get("lastAt") or 0)
    moved = state == "live" and lead.get("state") != "gone" and reported and (lead.get("lastAt") or 0) - reported >= DAY
    if moved:
        # The session went on without updating its card: its plan and percent describe older work.
        p["movedOn"] = True
        stale = ("freeze", "flow", "themes", "boardTracks", "tagline")
        if p.get("source") != "live":    # else these already come from its running jobs (lib/hub-truth.sh)
            stale += ("pct", "eta", "etaNote", "next", "summary")
        for key in stale:
            p.pop(key, None)
    if lead.get("name") and lead.get("state") != "gone" and p.get("status") != "shipped" \
            and (moved or not reported or seconds(lead.get("nameSince")) > reported):
        p["name"] = lead["name"]
    if left or moved:
        for key in ("lanes", "jobsWaiting"):
            if key in p:
                p[key] = [parked(r) if isinstance(r, dict) and (left or not r.get("state")) else r
                          for r in p[key] or []]
    if left:
        p["alerts"] = []
    return p


def parked(row):
    """An unfinished row nobody leads any more. A permission prompt stays: only a person can clear it."""
    if row.get("ended") or row.get("attention") in ("finished", "approval") or str(row.get("status")).lower() in OVER:
        return row
    row = {k: v for k, v in row.items() if k != "attentionState"}
    row.update(attention="waiting", left=True)
    return row


def loose(p, now):
    """Runs without a session: news for a day, whatever way they ended."""
    def current(row):
        seen = activity(row)
        return (row.get("state") in ("working", "queued", "approval") and not row.get("ended")) or not seen or now - seen < DAY
    for key in ("lanes", "jobsWaiting"):
        if key in p:
            # A run that ended by asking its lead has no lead here: over, not stuck.
            p[key] = [parked(r) if r.get("attention") == "question" else r
                      for r in p[key] or [] if isinstance(r, dict) and current(r)]
    return p if p.get("liveLanes") or any(r.get("attention") not in ("finished", "ready", "waiting")
                                          for r in (p.get("lanes") or []) + (p.get("jobsWaiting") or [])) else None
