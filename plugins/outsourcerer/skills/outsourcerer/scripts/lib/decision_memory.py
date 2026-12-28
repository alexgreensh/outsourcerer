"""Personal history in rules.sqlite. A lookup can only produce display text."""
import datetime
import hashlib
import json
import re
import unicodedata
import uuid


HEDGE = re.compile(
    r"\b(?:for now|maybe|i guess|probably|perhaps|not sure|i think|might|this time|"
    r"once|one[- ](?:off|time)|temporarily|today only|for today|"
    r"for (?:this|the) (?:one|run|task|case|moment)|just this|only this)\b", re.I)
APPROVAL = re.compile(
    r"^(?:please[:,]? )?(?:y(?:es|ep|up)?|ok(?:ay)?|sure|fine|go ahead|do it|proceed|allow|approved?|"
    r"i approve|sounds good|agreed|confirmed|go for it|please do|let.s do it|you can)\b", re.I)
STOP = set("a an and are be can do for how i in is it of on or should the to we what which with you".split())


def upgrade(db):
    # SQLite DDL needs an explicit transaction too. A failed index must undo the table.
    with db:
        db.execute("BEGIN")
        db.execute("CREATE TABLE IF NOT EXISTS rules (id TEXT PRIMARY KEY, data TEXT NOT NULL)")
        db.execute("""CREATE TABLE IF NOT EXISTS decisions (
            id TEXT PRIMARY KEY, scope TEXT NOT NULL, topic TEXT NOT NULL,
            state TEXT NOT NULL, replaces TEXT, data TEXT NOT NULL)""")
        db.execute("""CREATE UNIQUE INDEX IF NOT EXISTS decision_head ON decisions(scope, topic)
                      WHERE state IN ('current', 'not_reusable')""")
        db.execute("SELECT id, data FROM rules LIMIT 0")
        db.execute("SELECT id, scope, topic, state, replaces, data FROM decisions LIMIT 0")


def normalize(text):
    return " ".join(text.split()).casefold().rstrip("? ")


def topic(text):
    return hashlib.sha256(normalize(text).encode()).hexdigest()


def original(task):
    h = task["hold"]
    return task["title"] if h.get("generated") and h.get("learn") else h.get("reason", "")


def options(task):
    h = task["hold"]
    values = h.get("options") or h.get("choices") or task.get("options") or task.get("choices") or []
    if not isinstance(values, list):
        values = [values]
    return [v if isinstance(v, str) else json.dumps(v, ensure_ascii=False) for v in values]


def display(value):
    return "".join(c if c.isprintable() else " " if c.isspace() else "" for c in value)


def caution(question, *answers):
    for value in (question,) + answers:
        text = " ".join(unicodedata.normalize("NFKC", display(value)).split())
        if HEDGE.search(text):
            return "tentative or one-time choice"
    for answer in answers:
        text = unicodedata.normalize("NFKC", display(answer)).strip().lstrip("\"'“‘")
        if APPROVAL.match(text) or text.startswith(("👍", "✅")):
            return "one-time approval"
        if not text or text.endswith("?") or not answer.isprintable():
            return "uncertain answer"
    if len(question) > 500 or any(len(a) > 500 for a in answers):
        return "long answer or question"
    return ""


def checked(db, did, state, data):
    row = db.execute("SELECT state, data FROM decisions WHERE id=?", (did,)).fetchone()
    if row != (state, data):
        raise ValueError("could not verify decision")


def record_decision(db, project, question, said, source, reason, choices=(), relay=None):
    if not normalize(question) or not said[:500].strip():
        raise ValueError("provide a question and the person's exact words")
    key = topic(question)
    old = db.execute("""SELECT id, data FROM decisions WHERE scope=? AND topic=?
                        AND state IN ('current','not_reusable')""", (project, key)).fetchone()
    if old:
        state = "superseded"
        if db.execute("UPDATE decisions SET state=? WHERE id=?", (state, old[0])).rowcount != 1:
            raise ValueError("decision changed")
        checked(db, old[0], state, old[1])
    state = "current"
    if reason:
        state = "not_reusable"
    did = uuid.uuid4().hex[:16]
    data = json.dumps(dict(question=question[:500], said=said[:500], options=[v[:500] for v in choices],
                           date=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
                           source=source, relayed_by=relay, reason=reason))
    if db.execute("INSERT INTO decisions(id,scope,topic,state,replaces,data) VALUES (?,?,?,?,?,?)",
                  (did, project, key, state, old[0] if old else None, data)).rowcount != 1:
        raise ValueError("decision not saved")
    checked(db, did, state, data)
    return did


def forget_decision(db, project, did):
    # Keep only a tombstone so an earlier answer can never become current again.
    state = "forgotten"
    change = db.execute("""UPDATE decisions SET state=?, data='{}'
                           WHERE scope=? AND id=? AND state!='forgotten'""", (state, project, did))
    if change.rowcount != 1:
        raise ValueError("no such decision in this scope")
    checked(db, did, state, "{}")
    # A learned rule may also hold the answer and its relay quote.
    for rid, raw in db.execute("SELECT id, data FROM rules").fetchall():
        rule = json.loads(raw)
        if rule.get("scope") == project and did in rule.get("decisions", []):
            if (db.execute("DELETE FROM rules WHERE id=?", (rid,)).rowcount != 1 or
                    db.execute("SELECT 1 FROM rules WHERE id=?", (rid,)).fetchone()):
                raise ValueError("could not clear dependent rule")


def words(text):
    return set(re.findall(r"[^\W_]+", normalize(text))) - STOP


def find(db, project, query, current_only=False):
    if not normalize(query):
        raise ValueError("provide a question")
    key, terms = topic(query), words(query)
    found = []
    rows = db.execute("""SELECT id, topic, state, replaces, data FROM decisions
                         WHERE scope=? AND state!='forgotten' ORDER BY rowid DESC""", (project,))
    for did, qkey, state, replaces, raw in rows:
        if current_only and state == "superseded":
            continue
        data = json.loads(raw)
        exact = key == qkey
        other = words(data["question"])
        common = terms & other
        if not exact and not common:
            continue
        score = 1 if exact else len(common) / len(terms | other)
        row = {k: display(v) if isinstance(v, str) else v for k, v in data.items()}
        row.update(id=did, scope=display(project), state=state, replaces=replaces,
                   options=[display(v) for v in data["options"]], reusable=exact and state == "current",
                   match="exact" if exact else "partial")
        found.append(((exact, score, state != "superseded"), row))
    return [row for _, row in sorted(found, key=lambda pair: pair[0], reverse=True)]


def quote(s):
    return json.dumps(s, ensure_ascii=False)


def remind(rows, warning=""):
    # An exact match makes the similar questions noise.
    rows = [r for r in rows if r["match"] == "exact"] or rows[:2]
    lines = []
    for row in rows:
        reason = row["reason"] or warning
        lines.append("You decided before: {} -> {} ({}{}{}, id {})".format(
            quote(row["question"]), quote(row["said"]), "" if row["match"] == "exact" else "similar question, ",
            row["date"][:10], ", asks every time: " + reason if reason else "", row["id"]))
    return lines


def describe(row):
    text = "{} {} {} {} {} -> {}".format(row["id"], row["match"], row["date"], row["source"],
                                         quote(row["question"]), quote(row["said"]))
    if row["state"] == "superseded":
        text += " (superseded)"
    if row["replaces"]:
        text += " (replaces " + row["replaces"] + ")"
    if row["reason"]:
        text += " (asks every time: " + row["reason"] + ")"
    return text
