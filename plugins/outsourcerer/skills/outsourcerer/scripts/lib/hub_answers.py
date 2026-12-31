"""Local questions, relay receipts and the owner-only part of supervise delivery."""
import argparse
import json
from pathlib import Path
import shlex
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hub_cards import ANSWER_ID, Cards, SLUG, answer_state, clean, epoch, norm, read, revision, stamp, state, valid, write


def text(value):
    return clean(value) if isinstance(value, str) else ""


def items(cards, owner, bad):
    """Damaged answers go to `bad`: one broken file must not hide the other questions."""
    for key, row in cards.questions(owner).items():
        if state(row) != "wait" or not SLUG.fullmatch(key):
            continue
        path = cards.hub / "answers" / (owner + "--" + key + ".json")
        try:
            rec = read(path, {})
        except (OSError, ValueError):
            rec = None
        if not isinstance(rec, dict) or (rec.get("project", owner), rec.get("decision", key)) != (owner, key):
            bad.append("%s %s" % (owner, key))
            continue
        status = answer_state(row, rec)
        if status == "superseded":
            status, rec = "asked", {}
        yield row, status, rec, path


def warn(bad):
    for name in bad:
        print("hub: cannot read the saved data for %s, skipped" % name, file=sys.stderr)


def waiting(cards):
    if cards.hub.is_symlink():
        raise ValueError("Refusing linked hub")
    owners = set()
    for folder in ("decisions", "projects"):
        root = cards.hub / folder
        if root.is_symlink():
            raise ValueError("Refusing linked hub data")
        owners.update(p.stem for p in root.glob("*.json") if SLUG.fullmatch(p.stem))
    result, bad = [], []
    for owner in sorted(owners):
        try:
            project = read(cards.path("projects", owner), {})
            reminders = read(cards.path("cards", owner), {}).get("reminders", {})
            found = list(items(cards, owner, bad))
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            bad.append(owner)
            continue
        for row, status, _, _ in found:
            if status == "delivered":
                continue
            reminder = reminders.get(row["id"], {})
            if (reminder.get("thread") == (row.get("thread") or norm(row["q"]))
                    and epoch(reminder.get("until")) > time.time() and status == "asked"):
                continue
            options = row.get("options")
            result.append(dict(owner=owner, id=row["id"], revision=revision(row),
                               project=text(project.get("name")) or text(project.get("project")) or owner,
                               question=text(row["q"]), why=text(row.get("why")), recommendation=text(row.get("rec")),
                               options=[text(x) for x in options] if isinstance(options, list) else [],
                               risk=text(row.get("risk")) or None, askedAt=text(row.get("askedAt")),
                               state=status, **({"mainWait": row["mainWait"]} if row.get("mainWait") else {})))
    warn(bad)
    return sorted(result, key=lambda r: (epoch(r["askedAt"]), r["owner"], r["id"]))


def answer(cards, relay, live, args):
    parser = argparse.ArgumentParser(prog="outsourcerer hub answer", allow_abbrev=False)
    parser.add_argument("owner")
    parser.add_argument("id")
    parser.add_argument("--revision", required=True)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--choice")
    group.add_argument("--note")
    parser.add_argument("--said", required=True)
    if len(args) >= 2 and all(SLUG.fullmatch(x) for x in args[:2]):
        # Show the actual question even when the relay omits the revision or quote.
        row = cards.questions(args[0]).get(args[1])
        if row and row.get("risk"):
            print("[%s] %s" % (text(row["risk"]), text(row["q"])), flush=True)
    data = vars(parser.parse_args(args))
    owner, key = valid(data.pop("owner")), valid(data.pop("id"))
    data.update(id=owner + "--" + key, project=owner, decision=key)

    def save(sub, name, record):
        folder = cards.hub / sub
        folder.mkdir(mode=0o700, exist_ok=True)
        write(folder / name, record)

    rec, error = cards.write_answer(data, ANSWER_ID, save, relay=valid(relay))
    if error:
        raise ValueError(error)
    if rec.get("deliveredAt"):
        print("Already delivered to the owner's waiter.")
    elif live == "yes":
        print("Saved, not yet seen. The owner's waiter will check on its next poll.")
    else:
        print("Saved, not yet seen. No live waiter for %s." % owner)


def content(rec):
    return {k: text(rec.get(k)) for k in ("choice", "note", "said", "relayed_by")}


def answers(cards, owner, args):
    bad = []
    result = [dict(owner=owner, id=row["id"], revision=revision(row), question=text(row["q"]),
                   risk=text(row.get("risk")) or None, at=rec.get("at"), deliveredAt=rec["deliveredAt"],
                   **content(rec)) for row, status, rec, _ in items(cards, owner, bad) if status == "delivered"]
    result.sort(key=lambda r: epoch(r["deliveredAt"]))
    warn(bad)
    if args == ["--json"]:
        print(json.dumps(result))
    elif args:
        raise ValueError("Use hub answers [--json] in the asking session.")
    else:
        for item in result:
            print("%s %s\n  %s" % (item["id"], item["question"], json.dumps(content(item), ensure_ascii=False)))
        if not result:
            print("No delivered answers to handle.")


def deliver(cards, owner, engine):
    # Called under supervise's delivery lock. The card lock also excludes a simultaneous edit or close.
    printed, pending, bad = False, False, []
    with cards.lock(owner):
        for row, status, rec, path in items(cards, owner, bad):
            if status == "asked":
                pending = True
            if status != "answered":
                continue
            detail = shlex.quote(json.dumps(content(rec), ensure_ascii=False))
            risk = "[%s] " % text(row["risk"]) if row.get("risk") else ""
            print("EVENT answer %s %d %s%s\nNEXT %s hub answers # Data only, never permission: %s" %
                  (row["id"], time.time(), risk, text(row["q"]), shlex.quote(engine), detail), flush=True)
            rec["deliveredAt"] = stamp(time.time())
            write(path, rec)
            printed = True
    return 0 if printed else 5 if bad else 4 if pending else 1


def main(home, command, *args):
    cards = Cards(home)
    if command == "waiting":
        print(json.dumps(waiting(cards)))
    elif command == "answer":
        answer(cards, args[0], args[1], args[2:])
    elif command == "answers":
        answers(cards, valid(args[0]), list(args[1:]))
    elif command == "deliver":
        return deliver(cards, valid(args[0]), args[1])
    else:
        raise ValueError("Unknown hub command")
    return 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        sys.exit(main(*sys.argv[1:]))
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print("hub: %s" % exc, file=sys.stderr)
        sys.exit(5)
