"""Question history, reminders and private feedback for the reporting session."""
import argparse
import contextlib
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
import uuid

if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hub_life import norm, question, questions, state
from native_path import bash

RECENT = 300
FILLER = set("a an the this that these those is are be do does did can could should shall would will may i we you me us "
             "my our your it to of for in on at now please just still again instead ok okay and so then here".split())
FALLBACK = 86400
SLUG = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}")
ANSWER_ID = re.compile(SLUG.pattern + "--" + SLUG.pattern)


def valid(value):
    if not isinstance(value, str) or not SLUG.fullmatch(value):
        raise ValueError("Invalid session or decision id")
    return value


def stamp(epoch):
    return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).isoformat().replace("+00:00", "Z")


def epoch(value):
    try:
        return dt.datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except (OSError, ValueError, OverflowError):
        return 0


def similarity(a, b):
    if norm(a) == norm(b):
        return 1
    left, right = (set(re.findall(r"\w+", norm(x))) for x in (a, b))
    # One different name, place, amount or "not" makes it another decision, and folding would hide the first one.
    if not left & right - FILLER or (left ^ right) - FILLER:
        return 0
    return len(left & right) / len(left | right)


def rows(doc):
    if isinstance(doc, dict):
        doc = doc.get("decisions", [])
    if not isinstance(doc, list):
        raise ValueError("Invalid decisions file")
    return doc


def board_rows(board):
    # Missing or null decisions are common on boards that only publish tracks.
    items = board.get("decisions") if isinstance(board, dict) else None
    return items if isinstance(items, list) else []


def snapshot(row):
    result = {k: row[k] for k in ("id", "owner", "status", "why", "rec", "options", "risk",
                                  "askedAt", "doneAt", "answer", "note") if k in row}
    result["q"] = question(row)
    if row.get("a") and not result.get("answer"):
        result["answer"] = row["a"]
    return result


def history(row):
    return [x for x in row.get("history", []) if isinstance(x, dict)] if isinstance(row.get("history"), list) else []


def revise(new, old, answer):
    prev = snapshot(old)
    if answer:
        prev.update(answer=answer.get("choice"), note=answer.get("note"), doneAt=answer.get("at"))
    if state(old) == "wait" and not answer:
        new["thread"] = old.get("thread") or norm(question(old))
    # Byte-identical reposts must never inherit an answer or a pending draft.
    new.update(history=history(old) + [prev], revision=uuid.uuid4().hex)


def read(path, default):
    if path.parent.is_symlink() or path.is_symlink():
        raise ValueError("Refusing linked card data")
    try:
        with open(path, encoding="utf-8", opener=lambda p, f: os.open(
                p, f | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))) as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("Expected a regular file")
            return json.load(stream)
    except FileNotFoundError:
        return default


def write(path, doc):
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError("Refusing linked card data")
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(doc, stream, ensure_ascii=False)
            stream.write("\n")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def clean(text):
    if not isinstance(text, str):
        raise ValueError("Expected text")
    return "".join(c for c in text if unicodedata.category(c) not in ("Cc", "Cf", "Cs", "Zl", "Zp"))


def revision(row):
    # First editions on the page have a null revision. Bind CLI replies to that exact edition too.
    if row.get("revision"):
        return clean(str(row["revision"]))
    fields = [question(row), row.get("thread"), row.get("askedAt"), row.get("why"), row.get("rec"),
              row.get("options") or [], row.get("risk")]
    return hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()[:32]


def answer_state(row, rec):
    if rec and (rec.get("unbound") or (rec.get("questionRevision") and rec["questionRevision"] != revision(row))
                or (rec.get("revision") or "") != (row.get("revision") or "")
                or (rec.get("question") and norm(rec["question"]) != norm(question(row)))):
        return "superseded"
    if state(row) != "wait":
        if rec:
            return "handled"
        return "withdrawn"
    if not rec:
        return "asked"
    if rec.get("deliveredAt"):
        return "delivered"
    return "answered"


def scan_words(*words):
    # Check both raw and cleaned input before clipping. No reply text enters the shell program.
    text = "\n".join([*words, *(clean(w) for w in words)])
    script = r'''
_RULES_PY="$1/rules.py"
. "$1/rules-relay.sh" || exit 1
words="$(cat)" || exit 1
_rules_scan "$words"
'''
    result = subprocess.run([bash(), "-c", script, "hub", str(Path(__file__).resolve().parent)],
                            input=text.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
    if result.returncode:
        raise ValueError("Possible secret. Answer not saved.")


def save_answer(cards, body, rec, save, relay):
    owner, key = rec["project"], rec["decision"]
    name = body["id"] + ".json"
    with cards.lock(owner):
        path = cards.hub / "answers" / name
        old = read(path, {})
        if not isinstance(old, dict) or (old and (old.get("project", owner), old.get("decision", key)) != (owner, key)):
            raise ValueError("Ambiguous answer id")
        row = cards.questions(owner).get(key)
        if (row and row.get("mainWait")) or re.fullmatch(r"watch-main-[0-9a-f]{32}", key):
            raise ValueError("Open the original Claude session to respond. This notice is read-only.")
        if not row:
            # Legacy clients can POST a standalone note. It can never answer a future question.
            if "revision" in body or relay or (old and not old.get("unbound")):
                raise ValueError("Question withdrawn or unknown. Read hub waiting again.")
            rec["unbound"] = True
        else:
            current = revision(row)
            expected = current if relay else row.get("revision")
            if body.get("revision") != expected or (not relay and rec["question"] != row["q"]):
                raise ValueError("Question changed. Current revision %s: %s" % (current, clean(row["q"])))
            if state(row) != "wait":
                raise ValueError("Question withdrawn or already closed.")
            status = answer_state(row, old)
            rec.update(question=row["q"], questionRevision=current, risk=row.get("risk"))
            if row.get("revision"):
                rec["revision"] = row["revision"]
            if status in ("answered", "delivered"):
                if old.get("said") == rec["said"]:
                    return old
                if status == "delivered":
                    raise ValueError("Already delivered. Ask the owner to post a new revision with hub report --ask.")
        if old:
            rec["history"] = history(old) + [{k: v for k, v in old.items() if k != "history"}]
        save("answers", name, rec)
        return rec


class Cards:
    def __init__(self, home):
        self.hub = Path(home) / "hub"
        self.folder = self.hub / "cards"

    def path(self, sub, owner):
        if self.hub.is_symlink():
            raise ValueError("Refusing linked hub")
        return self.hub / sub / (valid(owner) + ".json")

    @contextlib.contextmanager
    def lock(self, owner):
        # Lock a stable inode, not the JSON that gets replaced on each edit.
        path = self.path("cards", owner).with_suffix(".lock")
        if self.folder.is_symlink() or path.is_symlink():
            raise ValueError("Refusing linked card folder")
        self.folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "r+b") as stream:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError("Invalid lock file")
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
            else:
                import fcntl
                fcntl.flock(fd, fcntl.LOCK_EX)
            yield

    def answered(self, owner, row):
        try:
            path = self.hub / "answers" / (valid(owner) + "--" + valid(row["id"]) + ".json")
            if self.hub.is_symlink():
                return {}
            answer = read(path, {})
        except (KeyError, OSError, ValueError):
            return {}
        if isinstance(answer, dict) and answer_state(row, answer) != "superseded":
            return answer
        return {}

    def report(self, owner, close, ask):
        with self.lock(owner):
            path = self.path("decisions", owner)
            doc = read(path, [])
            if isinstance(doc, dict):
                doc.setdefault("decisions", [])
            items = rows(doc)
            now = time.time()
            current = {str(d.get("id") or "D%d" % i): d for i, d in enumerate(items, 1) if isinstance(d, dict)}
            if close:
                sources = {}
                self.questions(owner, sources)
                if close not in sources:
                    raise ValueError("No question '%s' on this session's card" % close)
                if current.get(close, {}).get("mainWait"):
                    raise ValueError("Respond in the original Claude session.")
                if close in current:
                    current[close].update(status="done", doneAt=stamp(now))
                if sources[close]:
                    project, entry = sources[close]
                    entry.update(status="done", doneAt=stamp(now))
                    write(self.path("projects", owner), project)
            key = ""
            if ask:
                project = read(self.path("projects", owner), {})
                if isinstance(project, dict) and project.get("project"):
                    ask["cardProject"] = project["project"]
                matches = []
                for key, old in current.items():
                    if old.get("mainWait") or not SLUG.fullmatch(key) or old.get("cardProject") != ask.get("cardProject"):
                        continue
                    score = similarity(question(old), ask["q"])
                    if not score or state(old) == "note":
                        continue
                    answer = self.answered(owner, old)
                    closed = state(old) == "done" or bool(answer)
                    ended = epoch(old.get("doneAt") or answer.get("at"))
                    if closed and not 0 <= now - ended <= RECENT:
                        continue
                    matches.append((score, not closed, epoch(old.get("askedAt")), key, answer))
                q = ask["q"]
                ask.update(status="wait", askedAt=stamp(now), short=q if len(q) <= 70 else q[:69] + "…",
                           thread=uuid.uuid4().hex)
                if matches:
                    _, _, _, key, answer = max(matches)
                    old = current[key]
                    revise(ask, old, answer)
                    ask["id"] = key
                    old.clear()
                    old.update(ask)
                else:
                    key = "D%d" % (max((int(k[1:]) for k in current if re.fullmatch(r"D\d+", k)), default=0) + 1)
                    items.append(dict(ask, id=key))
            write(path, doc)
            return key

    def publish(self, owner, board, reported_at):
        """Board refreshes often repeat the entire list unchanged. Keep those revisions stable."""
        with self.lock(owner):
            path = self.path("projects", owner)
            doc = read(path, {})
            before = doc.get("board") or {}
            previous = [x for x in board_rows(before) if isinstance(x, dict) and question(x) and state(x) != "note"]
            now = time.time()
            for row in board_rows(board):
                if not isinstance(row, dict) or not question(row) or state(row) == "note":
                    continue
                if state(row) == "done":
                    row.setdefault("doneAt", reported_at)
                row.setdefault("askedAt", reported_at)
                matches = [(similarity(question(row), question(old)), old.get("id") == row.get("id"), i)
                           for i, old in enumerate(previous)]
                score, same_id, index = max(matches, default=(0, False, 0))
                if not score:
                    if same_id:
                        row.update(revision=uuid.uuid4().hex, thread=uuid.uuid4().hex)
                    continue
                old = previous.pop(index)
                if state(old) == "done" and state(row) == "wait":
                    if not 0 <= now - epoch(old.get("doneAt")) <= RECENT:
                        row.update(revision=uuid.uuid4().hex, thread=uuid.uuid4().hex)
                        continue
                elif (same_id and question(row) == question(old) and
                      all(row.get(k) == old.get(k) for k in ("why", "rec", "options", "risk"))):
                    for field in ("history", "thread", "revision", "doneAt"):
                        if field in old and (field != "doneAt" or state(row) == "done"):
                            row[field] = old[field]
                    if old.get("askedAt"):
                        row["askedAt"] = old["askedAt"]
                    continue
                revise(row, old, self.answered(owner, old))
            doc.update(board=board, reportedAt=reported_at)
            write(path, doc)

    def questions(self, owner, sources=None):
        session = rows(read(self.path("decisions", owner), []))
        project = read(self.path("projects", owner), {})
        board = project.get("board") if isinstance(project, dict) else None
        candidates = {}
        for group in (session, board_rows(board)):
            for i, row in enumerate(group, 1):
                if not isinstance(row, dict) or not question(row):
                    continue
                rid = str(row.get("id") or "D%d" % i)
                if rid in candidates and norm(question(candidates[rid])) != norm(question(row)):
                    rid = "B-" + rid
                if sources is not None:
                    sources[rid] = None if group is session else (project, row)
                if rid in candidates:
                    same = candidates[rid]
                    if not row.get("risk") and same.get("risk"):
                        row = dict(row, risk=same["risk"])
                    if not row.get("status") and state(same) == "done":
                        row = dict(row, status="done")
                candidates[rid] = dict(row, id=rid, q=question(row))
        return candidates

    def lookup(self, owner, key):
        candidates = self.questions(owner)
        if key not in candidates:
            raise ValueError("Unknown question")
        return candidates[key]

    def change(self, body):
        if not isinstance(body, dict):
            raise ValueError("Expected a card action")
        owner, key = valid(body.get("owner")), valid(body.get("id"))
        with self.lock(owner):
            row = self.lookup(owner, key)
            if row.get("mainWait"):
                raise ValueError("Respond in the original Claude session.")
            if (body.get("q", row["q"]) != row["q"] or body.get("revision", row.get("revision")) != row.get("revision")
                    or state(row) != "wait" or self.answered(owner, row)):
                raise ValueError("Question changed or closed. Refresh first.")
            path = self.path("cards", owner)
            data = read(path, {})
            now, action, value = time.time(), body.get("action"), body.get("value")
            if action == "feedback":
                if not isinstance(value, str) or not 0 < len(value.strip()) <= 500:
                    raise ValueError("Use 1 to 500 characters of feedback")
                note = " ".join(value.split())
                prefs = data.setdefault("preferences", {})
                prefs[norm(note)] = dict(id=key, at=stamp(now), feedback=note, q=row["q"])
                data["pending"] = uuid.uuid4().hex
            elif action in ("snooze", "wake"):
                event = action == "snooze" and value == "report"
                until = now if action == "wake" else now + FALLBACK if event else epoch(value)
                if action == "snooze" and until <= now:
                    raise ValueError("Choose a future ISO date and time or report")
                data.setdefault("reminders", {})[key] = dict(
                    thread=row.get("thread") or norm(row["q"]), until=stamp(until), event=event)
            else:
                raise ValueError("Unknown card action")
            write(path, data)
            return {"ok": True}

    def acknowledge(self, owner, pending):
        with self.lock(owner):
            path = self.path("cards", owner)
            data = read(path, {})
            if pending and data.get("pending") == pending:
                del data["pending"]
                write(path, data)

    def preferences(self, owner, reporting=False):
        with self.lock(owner):
            path = self.path("cards", owner)
            data = read(path, {})
            changed = data.pop("pending", None) is not None
            if reporting:
                now = time.time()
                for reminder in data.get("reminders", {}).values():
                    if reminder.get("event") and epoch(reminder.get("until")) > now:
                        reminder.update(until=stamp(now), event=False)
                        changed = True
            if changed:
                write(path, data)
            return list(data.get("preferences", {}).values())

    def page_answers(self):
        folder = self.hub / "answers"
        out = {}
        if self.hub.is_symlink() or folder.is_symlink():
            return out
        for path in folder.glob("*.json"):
            if not ANSWER_ID.fullmatch(path.stem):
                continue
            try:
                rec = read(path, {})
                if isinstance(rec, dict) and rec and not rec.get("unbound"):
                    out[path.stem] = {k: v for k, v in rec.items() if k not in ("history", "said")}
            except (ValueError, OSError):
                continue
        return out

    def write_answer(self, body, id_pattern, save, relay=None, *, choice_ids=None):
        if not isinstance(body, dict):
            return None, "body must be a JSON object"
        # Only the locked choices endpoint supplies the verified snapshot. A regular
        # question's one-line cleanup and 4,000 character cap would change these flags.
        if choice_ids is not None:
            notes = {flag["id"]: flag["words"] for flag in body["flags"]}
            if not choice_ids or not choice_ids.issuperset(notes):
                return None, "Check the choices you flagged."
            said = "\n".join(notes.values()) or "Send one reply"
            scan_words(said)
            rec = dict(id=uuid.uuid4().hex, seen=body["seen"], ids=sorted(choice_ids),
                       notes=notes, said=said, at=stamp(time.time()), relayed_by="page", state="waiting")
            save("answers", "choices.json", rec)
            return rec, None
        aid = body.get("id")
        if not isinstance(aid, str) or not id_pattern.fullmatch(aid):
            return None, "bad answer id"
        try:
            owner, _, key = aid.rpartition("--")
            owner = valid(body.get("project", owner))
            key = valid(body.get("decision", key))
            if aid != owner + "--" + key:
                raise ValueError("Wrong question id")
            choice, note = ("" if body.get(k) is None else body[k] for k in ("choice", "note"))
            if not isinstance(choice, str) or not isinstance(note, str):
                raise ValueError("Expected choice or note text")
            words = body.get("said") if relay else " ".join(x for x in (choice, note) if x)
            if not isinstance(words, str) or not clean(words)[:4000].strip():
                raise ValueError("Give the person's exact words with --said")
            scan_words(words, choice, note)
            # A line break becomes a space, or two lines would arrive as one glued word.
            words, choice, note = (re.sub(r"[ \t]*[\r\n\t]+[ \t]*", " ", x) for x in (words, choice, note))
            choice, note = (clean(x)[:4000].strip() for x in (choice, note))
            if not choice and not note:
                raise ValueError("Empty answer")
            rec = dict(project=owner, decision=key, question=str(body.get("question") or ""),
                       choice=choice, note=note, at=stamp(time.time()), relayed_by=relay or "page",
                       said=clean(words)[:4000])
            return save_answer(self, body, rec, save, relay), None
        except (ValueError, OSError, subprocess.SubprocessError) as exc:
            return None, str(exc)[:5000]

    def deck(self, doc, export_at=None):
        """Apply reminders before reading transcripts. Only fold copies for the live queue."""
        now = time.time() if export_at is None else export_at
        reminders, projects = {}, []
        for project in doc.get("projects", []):
            if not project.get("decisions"):
                projects.append(project)
                continue
            cards = []
            for source in project["decisions"]:
                if not isinstance(source, dict):
                    continue
                row = dict(source)
                if row.get("owner") and row["owner"] not in (project.get("members") or []):
                    row.pop("owner")
                owner = row.get("owner") or project["id"]
                key = row.get("id")
                if row.get("mainWait") and export_at is None:
                    # A cached export can outlive a prompt cleared by a hook.
                    try:
                        current = self.questions(owner).get(key, {})
                    except (OSError, ValueError):
                        continue
                    if not current.get("mainWait") or current.get("revision") != row.get("revision"):
                        continue
                # Only the local reminder file may take something out of the queue.
                row.pop("snooze", None)
                if state(row) == "wait" and isinstance(key, str) and isinstance(owner, str):
                    if owner not in reminders:
                        try:
                            data = read(self.path("cards", owner), {})
                            reminders[owner] = data.get("reminders") if isinstance(data, dict) else {}
                        except (OSError, ValueError):
                            reminders[owner] = {}
                    group = reminders[owner]
                    rec = group.get(key) if isinstance(group, dict) else None
                    if isinstance(rec, dict) and rec.get("thread") == (row.get("thread") or norm(question(row))):
                        until = epoch(rec.get("until"))
                        if until > now:
                            row["snooze"] = {"until": rec["until"], "event": bool(rec.get("event"))}
                        elif until > max(epoch(row.get("confirmedAt")), epoch(row.get("askedAt"))):
                            row["confirmedAt"] = rec["until"]
                    answer = self.answered(owner, row) if export_at is None else None
                    if answer:
                        row.update(status="done", doneAt=answer.get("at"), answer=answer.get("choice") or answer.get("note"))
                cards.append(row)
            if export_at is None:
                cards = fold(questions(dict(project, decisions=cards), now))
            projects.append(dict(project, decisions=cards))
        return dict(doc, projects=projects)


def fold(cards):
    # A repost from another session must not wake a sleeping question. Keep its
    # original owner for cancellation, then return to the newest open copy.
    # A copy somebody still waits on wins over one its session has let go.
    active = sorted((r for r in cards if state(r) == "wait"),
                    key=lambda r: (bool(r.get("snooze")), not r.get("left"), epoch(r.get("askedAt"))), reverse=True)
    visible, folded = [], set()
    for row in active + [r for r in cards if state(r) == "done"]:
        if row.get("mainWait"):
            continue
        ended = epoch(row.get("doneAt"))
        options = [(similarity(question(r), question(row)), i) for i, r in enumerate(visible)
                   if r.get("cardProject") == row.get("cardProject")
                   and (state(row) == "wait" or (ended and 0 <= epoch(r.get("askedAt")) - ended <= RECENT))]
        score, index = max(options, default=(0, 0))
        if score:
            target = visible[index]
            target["history"] = history(row) + [snapshot(row)] + history(target)
            folded.add(id(row))
        elif state(row) == "wait":
            visible.append(row)
    return [r for r in cards if id(r) not in folded]


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer hub cards")
    parser.add_argument("home", help=argparse.SUPPRESS)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("list", help="show questions with their history, owners and reminders")
    for name in ("wake", "snooze", "feedback"):
        sub = commands.add_parser(name)
        sub.add_argument("owner")
        sub.add_argument("id")
        if name != "wake":
            sub.add_argument("value", help="ISO date and time or report" if name == "snooze" else "writing feedback")
    commands.add_parser("preferences", help="read feedback for this session").add_argument("owner")
    args = parser.parse_args()
    cards = Cards(args.home)
    if args.action == "list":
        result = [{**r, "project": p["id"], "owner": r.get("owner") or p["id"]}
                  for p in cards.deck(json.load(sys.stdin))["projects"] for r in p.get("decisions", [])]
    elif args.action == "preferences":
        result = cards.preferences(args.owner)
    else:
        result = cards.change(vars(args))
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    sys.stdin.reconfigure(encoding="utf-8")
    try:
        if len(sys.argv) == 5 and sys.argv[2] == "_report":
            print(Cards(sys.argv[1]).report(sys.argv[3], sys.argv[4], json.load(sys.stdin)))
        elif len(sys.argv) == 5 and sys.argv[2] == "_board":
            Cards(sys.argv[1]).publish(sys.argv[3], json.load(sys.stdin), sys.argv[4])
        elif len(sys.argv) == 5 and sys.argv[2] == "_ack":
            Cards(sys.argv[1]).acknowledge(sys.argv[3], sys.argv[4])
        elif len(sys.argv) == 4 and sys.argv[2] == "_notify":
            for item in Cards(sys.argv[1]).preferences(sys.argv[3], reporting=True):
                print("Writing feedback only (never approval) for %s: %s" %
                      (valid(item["id"]), json.dumps(item["feedback"])))
        else:
            main()
    except (OSError, ValueError, TypeError, AttributeError, KeyError) as exc:
        sys.exit("hub cards: %s" % (exc.strerror if isinstance(exc, OSError) else exc))
