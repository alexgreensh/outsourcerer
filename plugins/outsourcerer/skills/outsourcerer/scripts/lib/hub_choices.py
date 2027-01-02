"""Mission Control can list choices and save an answer. Only the owner relays it."""
import json
import os
import subprocess
import uuid

from hub_cards import read, valid, write

LOCK = "choice-replies"
# The relay shell holds LOCK. Its child can outlive it, so serialize the
# child's transaction with the page's snapshot and cancellation separately.
COMMIT_LOCK = "choice-commit"


def _field(value, limit=500):
    if not isinstance(value, str) or not value.strip() or len(value) > limit or "\0" in value:
        raise ValueError
    value.encode("utf-8")
    return value


def _review(body):
    if (not isinstance(body, dict) or set(body) != {"seen", "flags", "answered"}
            or not isinstance(body["flags"], list) or not isinstance(body["answered"], list)
            or not 1 <= len(body["answered"]) <= 8):
        raise ValueError
    _field(body["seen"])
    ids = {_field(key) for key in body["answered"]}
    if len(ids) != len(body["answered"]):
        raise ValueError
    notes = {}
    for flag in body["flags"]:
        if not isinstance(flag, dict) or set(flag) != {"id", "words"}:
            raise ValueError
        key, words = _field(flag["id"]), _field(flag["words"])
        if key in notes or key not in ids:
            raise ValueError
        notes[key] = words
    return ids, notes


def _snapshot(raw):
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError
    ids = set()
    for group in ("blocking", "open", "flagged"):
        if not isinstance(data[group], list):
            raise ValueError
        for row in data[group]:
            key = _field(row["id"])
            _field(row["choice"], 100000)
            if (key in ids or row["undo"] not in ("yes", "no", "unsure")
                    or row["state"] != ("flagged" if group == "flagged" else "open")
                    or not isinstance(row["rejected"], list) or not isinstance(row["touches"], list)
                    or not isinstance(row["decided_by"], dict)):
                raise ValueError
            ids.add(key)
    if data["blocking"] or data["open"]:
        _field(data["token"])
    errors = [row for row in data["blocking"] if row["id"].startswith("error-")]
    if errors:
        data["importErrors"] = [f"Cannot import choices for {row['job']}. Landing blocked. "
                                "Check choice-pending and choice-inbox, then retry."
                                for row in errors]
        data["blocking"] = [row for row in data["blocking"] if not row["id"].startswith("error-")]
    return data


def list_choices(engine, home, history=False):
    args = [engine, "choice", "list", "--json"]
    if not history:
        args.append("--since-review")
    result = subprocess.run(args, env=dict(os.environ, OSRC_HOME=str(home)),
                            stdin=subprocess.DEVNULL, capture_output=True, check=True,
                            encoding="utf-8", timeout=30)
    return _snapshot(result.stdout)


def answer_path(cards):
    # A global snapshot can span projects. Use one locked answer, outside project question IDs.
    return cards.path("answers", "choices")


def saved_reply(cards, bad):
    path = answer_path(cards)
    missing = object()
    try:
        rec = read(path, missing)
        if rec is missing:
            return {}
        if not isinstance(rec, dict):
            raise ValueError
        if rec["state"] not in ("waiting", "cancelled", "refused", "recorded"):
            raise ValueError
        valid(rec["id"])
        _field(rec["seen"])
        ids, notes = rec["ids"], rec["notes"]
        if not isinstance(ids, list) or not 1 <= len(ids) <= 8 or not isinstance(notes, dict):
            raise ValueError
        if len({_field(key) for key in ids}) != len(ids) or not set(notes) <= set(ids):
            raise ValueError
        if rec["said"] != ("\n".join(_field(w) for w in notes.values()) or "Send one reply"):
            raise ValueError
        if "owner" in rec or "deliveredAt" in rec:
            valid(rec["owner"])
            _field(rec["deliveredAt"])
        return rec
    except (OSError, ValueError, TypeError, KeyError, RecursionError):
        bad.append(str(path))
        return {}


def _reconcile(hub, rec, current):
    if rec["state"] != "waiting" or current.issuperset(rec["ids"]):
        return
    # The CLI may have committed just before the relay process died.
    full = list_choices(hub.engine, hub.osrc_home, history=True)
    rows = {r["id"]: r for r in full["history"] + full["flagged"]}
    rec["state"] = "recorded" if recorded(rec, rows) else "refused"
    write(answer_path(hub.cards), rec)


def recorded(rec, rows):
    def matches(key):
        row = rows.get(key, {})
        proof = row.get("review_receipt", {})
        flag = rec["notes"].get(key)
        return (row.get("state") in (("flagged", "resolved") if flag else ("reviewed",))
                and row.get("flag") == flag and rec.get("owner")
                and isinstance(proof, dict) and proof.get("relayed_by") == rec["owner"]
                and proof.get("said") == rec["said"][:500])
    return all(map(matches, rec["ids"]))


def choices(hub, *, review=False, body=None):
    recover = review and isinstance(body, dict) and set(body) == {"setAside"}
    cancel = review and isinstance(body, dict) and set(body) == {"cancel"}
    try:
        if review and not (cancel or recover):
            ids, notes = _review(body)
            if any(key.startswith("error-") for key in ids):
                return {"error": "An import error cannot be answered. Refresh and select only choices."}, 400
    except (ValueError, OSError, subprocess.SubprocessError):
        return {"error": "Choose up to eight cards and keep each change within 500 characters."}, 400
    try:
        with hub.cards.lock(LOCK), hub.cards.lock(COMMIT_LOCK):
            data = list_choices(hub.engine, hub.osrc_home)
            current = {r["id"] for r in data["blocking"] + data["open"]}
            bad = []
            rec = saved_reply(hub.cards, bad)
            if bad:
                path = answer_path(hub.cards)
                if path.parent.is_symlink() or path.is_symlink() or not path.is_file():
                    return {"error": "Cannot safely open hub/answers/choices.json."}, 503
                info = path.stat()
                version = f"{info.st_ino}-{info.st_ctime_ns}-{info.st_size}"
                if not review:
                    data.update(damaged=version, warning="Cannot read hub/answers/choices.json. Keep a copy and start again.")
                    return data, 200
                if recover and body["setAside"] == version:
                    path.rename(path.with_name(path.name + ".damaged-" + uuid.uuid4().hex))
                    return {"ok": True}, 200
                return {"error": "Check the damaged reply before sending."}, 409
            if recover:
                return {"error": "Reply changed. Check choices."}, 409
            if rec:
                _reconcile(hub, rec, current)
            if cancel:
                if rec.get("state") != "waiting" or rec["id"] != body["cancel"]:
                    return {"error": "Reply changed. Check choices."}, 409
                rec["state"] = "cancelled"
                write(answer_path(hub.cards), rec)
                return {"ok": True}, 200
            if not review:
                if current:
                    views = hub.choice_views
                    views[data["token"]] = current
                    if len(views) > 128:
                        del views[next(iter(views))]
                if rec:
                    data.update(reply=rec["state"], replyId=rec["id"], arrivals=bool(current.difference(rec["ids"])))
                    if rec["state"] == "waiting":
                        data["pendingIds"] = rec["ids"]
                        data["owner"] = rec.get("owner")
                    elif rec["state"] in ("refused", "cancelled"):
                        data["notes"] = rec["notes"]
                return data, 200
            shown = hub.choice_views.get(body["seen"])
            if rec.get("state") == "waiting":
                if rec["seen"] == body["seen"] and rec["notes"] == notes and rec["ids"] == sorted(ids):
                    return {"ok": True}, 200
                return {"error": "Another reply is waiting. Check choices."}, 409
            if not shown or not ids <= shown or not shown <= current:
                return {"error": "Choices changed. Check choices before sending again."}, 409
            try:
                _, error = hub.cards.write_answer(body, None, hub._safe_write, choice_ids=ids)
            except ValueError:
                error = "Check your notes for secrets before sending."
            if error:
                return {"error": error}, 400
            return {"ok": True}, 200
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        return {"error": "Could not confirm the reply." if review else "Could not load choices."}, 503
