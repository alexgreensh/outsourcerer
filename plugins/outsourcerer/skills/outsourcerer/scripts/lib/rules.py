"""Local answer rules and literal review guards. Never interpret a finding as code."""
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import time
import unicodedata
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import decision_memory as memory


MONTH = 30 * 86400
RISK = re.compile(
    r"[$€£¥₪]|\b(?:money|cash|paid|pay\w*|buy\w*|purchas\w*|spend\w*|cost\w*|charg\w*|"
    r"bill\w*|budget\w*|renew\w*|donat\w*|pricing|fees?|credit\w*|refund\w*|subscri\w*|invoic\w*|transfer\w*|usd|eur|dollars?|"
    r"delet\w*|remov\w*|eras\w*|trash\w*|purge\w*|wipe\w*|destroy\w*|drop\w*|truncate\w*|rm|"
    r"irreversible|destructive|discard\w*|uninstall\w*|overwrite\w*|reset|prune\w*|clean\s*up|"
    r"access\w*|grant\w*|revok\w*|permiss\w*|privileg\w*|invit\w*|auth\w*|admin\w*|"
    r"secret\w*|role\w*|password\w*|credentials?|tokens?|keys?|chmod|chown|sudo|"
    r"public\w*|publish\w*|releas\w*|push\w*|deploy\w*|ship\w*|merg\w*|"
    r"post(?:s|ing|ed)?|send\w*|shar(?:e|ing)\w*|external\w*|upload\w*|e?mail\w*|tweet\w*|"
    r"comment\w*|social|slack|message\w*|broadcast\w*|announce\w*|pr|pull request|go live)\b", re.I)


def clean(text):
    return " ".join(text.split())


def person_only(task):
    return task.get("hold", {}).get("risk") in (
        "irreversible", "paid", "money", "publish", "delete", "access", "public")


def risky(task, answer=""):
    """Filter rule evidence and matches only. Words cannot require a person."""
    hold = task["hold"]
    if (hold.get("risk", "") not in ("", "reversible", "safe") or
            task.get("deliver", "local") != "local"):
        return True
    reason = hold.get("reason", "")
    prompt = task.get("prompt", "")
    if hold.get("generated"):
        # Generated recovery instructions contain the CLI verb and a retry budget.
        reason = reason.replace("task release ", "").replace("redo budget", "")
        if not hold.get("learn"):
            prompt = ""
    text = " ".join([task.get("title", ""), prompt, reason, hold.get("default", ""), answer,
                     hold.get("said", "")] + memory.options(task))
    return bool(RISK.search(unicodedata.normalize("NFKC", text).replace("_", " ")))


def question(task):
    hold = task["hold"]
    if not hold.get("learn") or task.get("land_target") or risky(task):
        return ""
    return memory.normalize(memory.original(task))


def scope(task):
    path = HOME / "plans" / task["plan"] / "plan.json"
    repo = json.loads(path.read_text(encoding="utf-8")).get("repo")
    return repo or "plan/" + task["plan"]


def key(kind, project, text):
    return hashlib.sha256(json.dumps([kind, project, text]).encode()).hexdigest()[:20]


def database():
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    db = sqlite3.connect(HOME / "rules.sqlite", timeout=0.25)
    db.execute("PRAGMA secure_delete=ON")
    memory.upgrade(db)
    return db


def get(db, rid):
    row = db.execute("SELECT data FROM rules WHERE id=?", (rid,)).fetchone()
    return json.loads(row[0]) if row else {}


def save(db, rule):
    result = db.execute("INSERT OR REPLACE INTO rules VALUES (?, ?)", (rule["id"], json.dumps(rule)))
    if result.rowcount != 1 or get(db, rule["id"]) != rule:
        raise ValueError("could not verify saved rule")


def describe(rule):
    label = "answer" if rule["kind"] == "answer" else "literal"
    line = '{} {} {} [{}] {} -> {} {} (from {}, {})'.format(
        rule["id"], rule["state"], rule["kind"], ascii(rule["scope"]),
        ascii(rule["text"]), label, ascii(rule["value"]), ascii(rule["source"]), ascii(rule["second"]))
    for field in ("source_receipt", "second_receipt", "receipt"):
        if field in rule:
            line += " " + relay_label(rule[field])
    return line


def relay_label(receipt):
    return "{} relayed by {}: {}".format(receipt["action"], receipt["relayed_by"], ascii(receipt["said"]))


def learn(db, kind, project, text, value, source, receipt=None, decision=None):
    rid = key(kind, project, text)
    r = get(db, rid)
    if r.get("state") == "deleted":
        if time.time() < r["until"]:
            return
        r = {}
    if r and r["state"] in ("observe", "enforce"):
        return
    if r and r["value"] != value:
        print("Prior answer changed. Learning again for", rid, file=sys.stderr)
        r = {}
    if not r:
        r = dict(id=rid, kind=kind, scope=project, text=text, value=value, source=source)
        r["state"] = "learning"
        if decision:
            r["decisions"] = [decision]
        if receipt:
            r["source_receipt"] = receipt
    elif r["state"] == "learning" and r["source"] != source:
        r["second"] = source
        if decision:
            r.setdefault("decisions", []).append(decision)
        if receipt:
            r["second_receipt"] = receipt
        if kind == "answer":
            r["state"] = "draft"
            action = "accept"
        else:
            r["state"] = "observe"
            action = "enforce"
        print(describe(r), "\nReview with outsourcerer rules list. To enable, run outsourcerer rules",
              action, rid, file=sys.stderr)
    save(db, r)


def retire_answer(db, project, text, value):
    rid = key("answer", project, memory.normalize(text))
    rule = get(db, rid)
    if rule.get("state") in ("learning", "draft", "active") and rule["value"] != value:
        if db.execute("DELETE FROM rules WHERE id=?", (rid,)).rowcount != 1 or get(db, rid):
            raise ValueError("could not retire the old answer")


def record_answer(task):
    h = task["hold"]
    if h.get("answered_by") != "person" or h.get("defaulted"):
        return
    text = memory.original(task)
    q = question(task)
    said = h.get("said", h["answer"])
    reason = memory.caution(text, said, h["answer"])
    if h.get("said_truncated"):
        reason = "long reply"
    if risky(task, h["answer"]):
        reason = "risk or nonlocal action"
    elif not q:
        reason = "task-specific hold"
    project = scope(task)
    source = task["plan"] + "/" + task["id"]
    receipt = None
    if h.get("relayed_by"):
        receipt = dict(action="answer", answered_by="person", relayed_by=h["relayed_by"], said=h["said"])
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        did = memory.record_decision(db, project, text, said, source, reason, memory.options(task),
                                     h.get("relayed_by"))
        if not reason:
            learn(db, "answer", project, q, h["answer"], source, receipt, did)
        elif q:
            retire_answer(db, project, q, None)


def safe_rule(rule):
    # Drafts and active rules can predate the caution filter.
    quotes = [rule[k]["said"] for k in ("source_receipt", "second_receipt") if k in rule]
    return not memory.caution(rule["text"], rule["value"], *quotes)


def match(task):
    q = question(task)
    if not (HOME / "rules.sqlite").exists():
        return
    with database() as db:
        if not q or memory.caution(memory.original(task)):
            return
        project = scope(task)
        rid = key("answer", project, q)
        r = get(db, rid)
    if r.get("state") != "active":
        return
    if (r["id"], r["scope"], r["kind"], r["text"]) != (rid, project, "answer", q):
        raise ValueError("inconsistent rule")
    if risky(task, r["value"]) or not safe_rule(r):
        return
    task["hold"].update(answer=r["value"], answered_by="agent", rule_id=rid,
                        receipt=uuid.uuid4().hex[:12], applied_at_attempt=task["attempts"], defaulted=False)
    task.update(state="todo")
    if r.get("receipt"):
        task["hold"]["rule_receipt"] = r["receipt"]


def transition(old, task):
    """Called under the plan lock, before the atomic task write."""
    h = task.get("hold", {})
    previous = old.get("hold", {})
    # During expansion the scheduler stages every flow step as held without a question.
    if task.get("flow_expansion") and not h.get("reason") and not previous.get("reason"):
        return
    pending = (old.get("state") in ("held", "failed", "canceled") and
               previous.get("reason") and not previous.get("answer") and person_only(old))
    if previous.get("pending_risk") and task["state"] in ("done", "todo", "verifying"):
        raise ValueError("hold setup is incomplete. Set its risk with task hold first")
    if pending and task["state"] == "held" and not person_only(task):
        raise ValueError("cannot downgrade a risky hold. Answer it in person first")
    if pending and task["state"] in ("todo", "done", "verifying") and h.get("answered_by") != "person":
        raise ValueError("a risky hold needs a person. Use task release --by person")
    if pending and task["state"] in ("failed", "canceled"):
        h["person_only"] = True
    if task["state"] == "held":
        if old.get("state") == "held" and old["hold"] == h:
            return
        undo = bool(h.get("receipt") and h["receipt"] == previous.get("receipt"))
        for field in ("answered_by", "relayed_by", "said", "said_truncated", "rule_id", "receipt", "rule_receipt", "applied_at_attempt"):
            h.pop(field, None)
        h["person_only"] = person_only(task)
        if not undo:
            h.pop("undo_receipt", None)
            try:
                match(task)
            except (ValueError, OSError, KeyError, TypeError, AttributeError, sqlite3.Error):
                print("Decisions are unavailable. Still held.", file=sys.stderr)
    elif old.get("state") == "held" and task["state"] in ("todo", "done"):
        h.setdefault("answered_by", "agent")


def relay_receipt(action, relay_json):
    relay = json.loads(relay_json)
    if not relay:
        return None
    # Recheck registration before the write, even if the owner vanished after lane resolution.
    session = relay.get("relayed_by", "")
    if (not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", session) or session in (".", "..", "all", "orchestrator") or
            not (HOME / "owners" / session).is_dir() or relay.get("answered_by") != "person" or
            not relay.get("said", "").strip() or len(relay["said"]) > 500 or
            any(os.getenv(v) for v in ("OSRC_JOB_DIR", "OSRC_JOB_TOKEN", "OSRC_LANE", "CI"))):
        raise ValueError("invalid orchestrator relay")
    return dict(action=action, answered_by="person", relayed_by=session, said=relay["said"])


def require_person(relay):
    if not relay and (not sys.stdin.isatty() or not sys.stderr.isatty() or any(
            os.getenv(v) for v in ("OSRC_JOB_DIR", "OSRC_JOB_TOKEN", "OSRC_LANE", "CODEX_THREAD_ID", "CLAUDECODE", "CI"))):
        raise ValueError("a person must confirm in a local terminal")


def confirm(relay, action, token):
    if not relay:
        print("Type {} to {}: ".format(token, action), file=sys.stderr, end="", flush=True)
        if sys.stdin.readline().strip() != token:
            raise ValueError("canceled")


def change(action, rid, literal=None, relay_json="{}"):
    relay = relay_receipt(action, relay_json)
    if action != "undo":
        require_person(relay)
        with database() as db:
            current = get(db, rid)
        if not current or current["state"] in ("learning", "deleted"):
            raise ValueError("no such proposal or enabled rule")
        print(describe(current), file=sys.stderr)
        if action == "literal":
            print("New literal", ascii(literal), file=sys.stderr)
        if action == "accept":
            print("Only accept reversible local choices. Never approve spending, deletion, access or public actions.", file=sys.stderr)
        confirm(relay, action, rid)
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        r = get(db, rid)
        if action == "undo" and r.get("state") != "active":
            return
        if action != "undo" and current != r:
            raise ValueError("rule changed. Review it again")
        state = r["state"]
        if action == "accept" and state == "draft":
            if not safe_rule(r):
                raise ValueError("this answer asks every time")
            r["state"] = "active"
        elif action == "enforce" and state == "observe":
            r["state"] = "enforce"
        elif action == "observe" and state == "enforce":
            r["state"] = "observe"
        elif action == "literal" and state == "observe":
            if not literal or not literal.strip() or not literal.isprintable() or len(literal) > 500:
                raise ValueError("use a printable literal of 1 to 500 characters")
            r["value"] = literal
        elif action in ("pause", "undo") and state == "active":
            r["state"] = "draft"
        elif action == "delete" and state != "deleted":
            r = dict(id=rid, until=time.time() + MONTH)
            r["state"] = "deleted"
        else:
            raise ValueError("invalid operation for this rule")
        if relay:
            r["receipt"] = relay
        else:
            r.pop("receipt", None)
        save(db, r)
    print(rid, r["state"] + (" " + relay_label(relay) if relay else ""))


def history(action, plan, text, value="", relay_json="{}"):
    project = scope({"plan": plan})
    if action == "find":
        rows = []
        if (HOME / "rules.sqlite").exists():
            with database() as db:
                rows = memory.find(db, project, text)
        if value == "--json":
            print(json.dumps(rows))
        else:
            print("\n".join(map(memory.describe, rows)) or "Nothing found.")
        return

    relay = relay_receipt(action, relay_json)
    require_person(relay)
    if action == "forget":
        with database() as db:
            row = db.execute("""SELECT data FROM decisions WHERE scope=? AND id=?
                                AND state!='forgotten'""", (project, text)).fetchone()
        if not row:
            raise ValueError("no such decision in this scope")
        data = json.loads(row[0])
        print(ascii(project), ascii(data["question"]), "->", ascii(data["said"]), file=sys.stderr)
        confirm(relay, action, text)
        with database() as db:
            db.execute("BEGIN IMMEDIATE")
            memory.forget_decision(db, project, text)
        print(text, "forgotten")
        return

    said = relay["said"] if relay else value
    if not memory.normalize(text) or not said[:500].strip():
        raise ValueError("provide a question and the person's exact words")
    print(ascii(project), ascii(text[:500]), "->", ascii(said[:500]), file=sys.stderr)
    confirm(relay, action, "decide")
    reason = memory.caution(text, said)
    if risky({"hold": {"reason": text, "said": said}}, value):
        reason = "risk or nonlocal action"
    elif len(value) > 500:
        reason = "long reply"
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        did = memory.record_decision(db, project, text, said, "rules decide", reason,
                                     relay=relay["relayed_by"] if relay else None)
        retire_answer(db, project, text, None if reason else said)
    print(did, "saved" + (" (asks every time: " + reason + ")" if reason else ""))


def hints(tasks, mode, plan, detail=""):
    # Look up at display time. Never add memories to the task, event ledger or brief.
    if isinstance(tasks, dict):
        tasks = [tasks]
    result = {}
    project = scope({"plan": plan})
    with database() as db:
        for task in tasks:
            if task.get("plan") != plan or task["state"] != "held" or not memory.normalize(memory.original(task)):
                continue
            if mode == "event":
                # A replay can name a task which has since been held for a different question.
                reason = re.sub(r"[\x00-\x1f\x7f]+", " ", task["hold"]["reason"])[:240]
                if task["id"] + ": held: " + reason not in detail:
                    continue
            rows = memory.find(db, project, memory.original(task), current_only=True)
            warning = "risk or nonlocal action" if risky(task) else ""
            result[task["id"]] = memory.remind(rows, warning)
    if mode == "event":
        for lines in result.values():
            for line in lines:
                print(" | " + line, end="")
    else:
        print(json.dumps(result))


def review_scope(url):
    url = re.sub(r"^(?:https?://github\.com/|git@github\.com:|file://)", "", url)
    if url.endswith(".git"):
        url = url[:-4]
    if "://" in url or "@" in url:
        return "remote/" + hashlib.sha256(url.encode()).hexdigest()[:16]
    return url


def review(item):
    if item.get("stale") or item["state"] != "verdict" or not item.get("url"):
        return
    project = review_scope(item["url"])
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        for line in sys.stdin:
            m = re.match(r"^(?:[-*+]|\d+[.)])\s+(?:\[ \]\s*)?(.+)", line)
            if not m or m[1].lower().startswith("[x]"):
                continue
            text = clean(re.sub(r"^(\S+):\d+(?::\d+)?[: ]+", "", m[1]))
            if not text or len(text) > 500 or text.lower().strip(".!") in ("none", "n/a", "nothing", "no findings"):
                continue
            quoted = re.search(r"`([^`]+)`", text)
            learn(db, "guard", project, text, quoted[1] if quoted else text, item["head"])


def card_findings(projects):
    path = HOME / "rules.sqlite"
    if not path.is_file():
        return
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=1)
    try:
        count = 0
        for row in db.execute("SELECT data FROM rules ORDER BY rowid DESC"):
            rule = json.loads(row[0])
            if (rule["kind"] == "guard" and rule["scope"] in projects
                    and rule["state"] in ("learning", "draft", "observe", "enforce")):
                text = clean(rule["text"])
                print("clue: " + text)
                print("known: " + text)
                count += 1
                if count == 8:
                    break
    finally:
        db.close()


def guard(projects):
    with database() as db:
        rules = [json.loads(row[0]) for row in db.execute("SELECT data FROM rules")]
    pending = {r["id"]: r for r in rules if r["state"] in ("observe", "enforce")
               and r["scope"] in projects}
    found = []
    in_hunk = False
    with open(os.environ["OSRC_GUARD_DIFF"], encoding="utf-8", errors="replace") as diff:
        for line in diff:
            if not pending:
                break
            if line.startswith("diff --git "):
                in_hunk = False
            if line.startswith("@@ "):
                in_hunk = True
            if in_hunk and line.startswith("+"):
                for rid, r in list(pending.items()):
                    if r["value"] in line[1:]:
                        found.append(pending.pop(rid))
                        print("WHAT:", describe(r))
    if found:
        enforce = any(r["state"] == "enforce" for r in found)
        print("MODE:", "enforce" if enforce and os.getenv("OSRC_GUARD_MODE_OVERRIDE") != "observe" else "observe")
        print("FIX: Address the repeated review finding in the added lines.")
        return 1
    return 0


def main(action, *args):
    if action == "transition":
        old, task = json.load(sys.stdin)
        transition(old, task)
        print(json.dumps(task))
    elif action == "learn":
        record_answer(json.load(sys.stdin))
    elif action in ("find", "decide", "forget"):
        history(action, *args)
    elif action == "hints":
        hints(json.load(sys.stdin), *args)
    elif action == "review":
        review(json.loads(Path(args[0]).read_text(encoding="utf-8")))
    elif action == "finding":
        task = json.loads(Path(args[0]).read_text(encoding="utf-8"))
        source = "{plan}/{id}/{attempts}".format(**task)
        review(dict(state="verdict", url=scope(task), head=source))
    elif action == "card-findings":
        card_findings({review_scope(p) for p in args if p})
    elif action == "guard":
        return guard({review_scope(p) for p in args if p})
    elif action == "list":
        if not (HOME / "rules.sqlite").exists():
            return
        with database() as db:
            for row in db.execute("SELECT data FROM rules ORDER BY id"):
                r = json.loads(row[0])
                if r["state"] not in ("learning", "deleted"):
                    print(describe(r))
    else:
        change(action, *args)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    HOME = Path(sys.argv[1])
    sys.stdin.reconfigure(encoding="utf-8")
    os.umask(0o077)
    try:
        sys.exit(main(*sys.argv[2:]))
    except sqlite3.Error:
        sys.exit("rules: decisions are unavailable. Try again later.")
    except (ValueError, OSError, KeyError, TypeError, AttributeError) as exc:
        sys.exit("rules: " + str(exc))
