"""Local answer rules and literal review guards. Never interpret a finding as code."""
import hashlib
import json
import os
import getpass
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time
import unicodedata
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
import decision_memory as memory
from native_path import bash
from rules_history import changed_test, check_commit, committed_hits, git, relation, sources


MONTH = 30 * 86400
MIN_EVALUATIONS = 30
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


def database_path():
    path = HOME / "rules.sqlite"
    if path.is_symlink():
        raise ValueError("Cannot safely open rules.sqlite.")
    return path


def database():
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    db = sqlite3.connect(database_path(), timeout=0.25)
    db.execute("PRAGMA secure_delete=ON")
    memory.upgrade(db)
    db.execute("CREATE TABLE IF NOT EXISTS guard_stats(id TEXT PRIMARY KEY, data TEXT NOT NULL)")
    return db


def get(db, rid):
    row = db.execute("SELECT data FROM rules WHERE id=?", (rid,)).fetchone()
    return json.loads(row[0]) if row else {}


def save(db, rule):
    result = db.execute("INSERT OR REPLACE INTO rules VALUES (?, ?)", (rule["id"], json.dumps(rule)))
    if result.rowcount != 1 or get(db, rule["id"]) != rule:
        raise ValueError("could not verify saved rule")


def needs_check(rule):
    return (rule.get("status") == "returned" and
            (rule["state"] == "retired" or rule["value"] == rule["text"]) and
            not any(f["check"] != "guard" for f in rule.get("fixes", [])))


def occurrence(rule, reports, later, checked=""):
    """Review and guard hits share commit identity under the writer lock."""
    rule.setdefault("status", "open")
    seen = rule.setdefault("seen", [rule["source"]])
    fresh = sorted(set(filter(None, reports)).difference(sources(rule)))
    pending = rule.get("uncertain", [])
    if not isinstance(pending, list):
        pending = [pending] if isinstance(pending, str) else []
    if later is None:
        rule["uncertain"] = pending + [s for s in fresh if s not in pending]
        return
    seen.extend(fresh)
    rule["uncertain"] = [s for s in pending if s not in ("HEAD", checked, *reports)]
    if fresh and rule["status"] in ("fixed", "returned"):
        rule["status"] = "returned"
        rule["returns"] = rule.get("returns", 0) + 1
        rule["notice"] = True


def projects_here(directory="."):
    root = git("-C", directory, "rev-parse", "--show-toplevel")
    if not root:
        return set()
    common = (Path(directory) / git("-C", directory, "rev-parse", "--git-common-dir")).resolve()
    urls = [root, git("-C", directory, "remote", "get-url", "origin")]
    if common.name == ".git":
        urls.append(str(common.parent))
    return {review_scope(url) for url in urls if url}


def account():
    try:
        return getpass.getuser()
    except (ImportError, KeyError, OSError, AttributeError, TypeError):
        return "local user"


def fix(rid, commit, check):
    with database() as db:
        r = get(db, rid)
    if (r.get("kind") != "guard" or r.get("id") != rid
            or r.get("state") not in ("observe", "enforce", "retired")
            or r.get("status", "open") not in ("open", "returned")
            or key("guard", r["scope"], r["text"]) != rid):
        raise ValueError("choose an open or returned guard")
    if r["scope"] not in projects_here():
        raise ValueError("run rules fix in the guard's project")
    if not re.fullmatch("[a-fA-F0-9]{7,64}", commit):
        raise ValueError("provide a commit hash that exists in this project")
    sha = git("rev-parse", "--disambiguate=" + commit.lower())
    if not re.fullmatch("[a-f0-9]{40}|[a-f0-9]{64}", sha) or git("cat-file", "-t", sha) != "commit":
        raise ValueError("provide a commit hash that exists in this project")
    if any(f["commit"] == sha for f in r.get("fixes", [])):
        raise ValueError("provide a new fix commit")
    check_commit(r, sha)
    if check == "guard":
        if r["state"] not in ("observe", "enforce") or not r["value"].strip():
            raise ValueError("resume the guard or name a test file as the check")
    else:
        if not check:
            raise ValueError("provide a check, guard or a test file")
        if not changed_test(sha, check):
            raise ValueError("name a regular test file added or changed in that commit")
    require_person(None)
    print(describe(r), "\nFix", sha, "using", ascii(check), file=sys.stderr)
    confirm(None, "mark fixed", rid)
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        if get(db, rid) != r:
            raise ValueError("rule changed. Review it again")
        proof = dict(commit=sha, check=check, by=account(),
                     at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        if check == "guard":
            proof["literal"] = r["value"]
        r.setdefault("fixes", []).append(proof)
        r.update(status="fixed")
        r.pop("uncertain", None)
        r.pop("notice", None)
        seen = r.setdefault("seen", [r["source"]])
        for source in (r.get("second"), sha):
            if source and source not in seen:
                seen.append(source)
        save(db, r)
    print(rid, "fixed")


def read_rules(db):
    for rid, raw in db.execute("SELECT id, data FROM rules"):
        try:
            r = json.loads(raw)
            if r["state"] == "deleted":
                continue
            if r["id"] != rid or r["kind"] not in ("answer", "guard"):
                raise ValueError
            if r["kind"] == "guard":
                if not all(isinstance(r[k], str) and r[k] for k in ("value", "scope", "text", "source")):
                    raise ValueError
                if (r.get("status", "open") not in ("open", "fixed", "returned")
                        or not isinstance(r.get("fixes", []), list)
                        or not isinstance(r.get("second", ""), str)):
                    raise ValueError
                for field in ("seen", "other_sources"):
                    if not isinstance(r.get(field, []), list) or not all(
                            isinstance(v, str) for v in r.get(field, [])):
                        raise ValueError
                if type(r.get("returns", 0)) is not int or r.get("returns", 0) < 0:
                    raise ValueError
                if r.get("status") in ("fixed", "returned") and not r.get("fixes"):
                    raise ValueError
                for proof in r.get("fixes", []):
                    if (not re.fullmatch("[a-f0-9]{40}|[a-f0-9]{64}", proof["commit"])
                            or not all(isinstance(proof[k], str) for k in ("check", "at", "by"))):
                        raise ValueError
                describe(r)
            yield r
        except (ValueError, KeyError, TypeError, AttributeError, IndexError, OverflowError, OSError):
            print("Skipping damaged rule", ascii(rid), file=sys.stderr)


def listing(db):
    rows = []
    order = {"returned": 0, "open": 1, "fixed": 2}
    for r in read_rules(db):
        try:
            if r["state"] == "learning":
                continue
            rank = order[r.get("status", "open")] if r["kind"] == "guard" else 3
            rows.append((rank, -r.get("returns", 0), describe(with_stats(db, r))))
        except (ValueError, KeyError, AttributeError, TypeError, IndexError, OverflowError, OSError):
            print("Skipping damaged rule", ascii(r["id"]), file=sys.stderr)
    for _, _, line in sorted(rows):
        print(line)


def notices(project, db):
    if not db.execute("""SELECT 1 FROM rules WHERE data LIKE '%"notice"%' LIMIT 1""").fetchone():
        return
    scopes = {review_scope(project)}
    if Path(project).is_absolute() and Path(project).is_dir():
        scopes.update(projects_here(project))
    with db:
        db.execute("BEGIN IMMEDIATE")
        pending = []
        for r in list(read_rules(db)):
            if (r["kind"] == "guard" and r.get("notice") and r["scope"] in scopes
                    and r.get("status") == "returned"):
                hint = " Add a check in code." if needs_check(r) else ""
                pending.append(f"Mistake returned {r['id']}: {ascii(r['text'])}.{hint}")
                r.pop("notice")
                save(db, r)
    for line in pending:
        print(line, file=sys.stderr)


def describe(rule, counts_available=True):
    label = "answer" if rule["kind"] == "answer" else "literal"
    line = '{} {} {} [{}] {} -> {} {} (from {})'.format(
        rule["id"], rule["state"], rule["kind"], ascii(rule["scope"]),
        ascii(rule["text"]), label, ascii(rule["value"]), ", ".join(ascii(rule[k]) for k in ("source", "second") if k in rule))
    if rule["kind"] == "guard":
        line += " | mistake {}, returns {}".format(rule.get("status", "open"), rule.get("returns", 0))
        if rule.get("fixes"):
            proof = rule["fixes"][-1]
            line += " | last fix {} using {} by {} at {}".format(
                proof["commit"], ascii(proof["check"]), ascii(proof["by"]), proof["at"])
        if rule.get("uncertain"):
            line += " | cannot tell whether the mistake returned at " + ascii(rule["uncertain"])
        if needs_check(rule):
            line += " | Next, add a check in code."
        line += " | finding {} | trigger added lines".format(ascii(rule.get("finding") or rule["source"]))
        if not counts_available:
            return line + " | counts unavailable"
        last = rule.get("last_fired")
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(last)) if last else "never"
        line += " | evaluated {}, fired {}, last fired {}".format(
            rule.get("evaluations", 0), rule.get("hits", 0), stamp)
        if rule.get("retired_reason"):
            line += " | " + rule["retired_reason"]
        elif rule["state"] == "enforce" and unused(rule, time.time()):
            line += " | consider retirement with rules observe " + rule["id"]
    for field in ("source_receipt", "second_receipt", "receipt"):
        if field in rule:
            line += " " + relay_label(rule[field])
    return line


def relay_label(receipt):
    return "{} relayed by {}: {}".format(receipt["action"], receipt["relayed_by"], ascii(receipt["said"]))


def learn(db, kind, project, text, value, source, receipt=None, decision=None, finding=None, orders=None):
    rid = key(kind, project, text)
    r = get(db, rid)
    if r.get("state") == "deleted":
        if time.time() < r["until"]:
            return
        r = {}
    if kind == "guard":
        if not r:
            r = dict(id=rid, kind=kind, scope=project, text=text, value=value, source=source,
                     state="observe", finding=finding, generation=uuid.uuid4().hex)
        elif source in sources(r):
            return
        later = True
        if r.get("fixes"):
            # A new fix may have landed while Git was running.
            later = (orders or {}).get((r["fixes"][-1]["commit"], source))
        # The same unproven report may arrive again. It wakes a retired guard once.
        again = later is None and source in r.get("uncertain", [])
        occurrence(r, [source], later)
        if r["state"] in ("learning", "retired") and not again:
            if r["state"] == "retired":
                reset_stats(db, r)
            r.update(state="observe", finding=finding)
        if source != r["source"] and later is not None:
            if r.get("second") and r["second"] not in r["seen"]:
                r["seen"].append(r["second"])
            r["second"] = source
        save(db, r)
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
        r["state"] = "draft"
        action = "accept"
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
    if not database_path().exists():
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


def transition(old, task, intent=""):
    """Only a confirmed release may alter a protected hold under the plan lock."""
    h = task.get("hold", {})
    previous = old.get("hold", {})
    waiting = ("held", "failed", "canceled")
    staged = previous.get("pending_risk")
    if old.get("state") in waiting and (staged or (person_only(old) and not previous.get("answer"))):
        if any(old.get(k) != task.get(k) for k in ("plan", "id", "title", "options", "choices")):
            raise ValueError("cannot change a pending question")
        if task["state"] in waiting and h == previous:
            return
        if (intent != "@release-person" or old["state"] != "held" or task["state"] not in ("todo", "done")
                or h.get("answered_by") != "person" or not h.get("answer", "").strip() or h.get("defaulted")
                or any(h.get(k) != previous.get(k) for k in
                       ("reason", "risk", "pending_risk", "options", "choices", "default"))):
            raise ValueError("a protected hold needs a person. Use task release --by person")
        require_person(relay_receipt("answer", json.dumps(h)) if h.get("relayed_by") else None)
        h.pop("pending_risk", None)
        return
    if task.get("flow_expansion") and not h.get("reason") and not previous.get("reason"):
        return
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


def terminal_ancestors():
    from terminal import person_chain
    return "\n".join(map(str, person_chain(HOME)))


def require_person(relay):
    if relay:
        return
    # Repeat the shell check at the writer, including callers that bypass the CLI.
    check = """
OSRC_HOME="$2"
OSRC_SESSION_REGISTRY="$2/sessions/registry.jsonl"
have() { command -v "$1" >/dev/null; }
_state_jsonl_read() { jq -Rc 'fromjson?' "$1"; }
_owner_sid() { printf '%s' "${CLAUDE_CODE_SESSION_ID:-}"; }
. "$1/proof.sh" && . "$1/lanemsg.sh" && . "$1/rules.sh" && _rules_unmanaged "$3"
"""
    if (not sys.stdin.isatty() or not sys.stderr.isatty() or
            subprocess.run([bash(), "-c", check, "rules", str(Path(__file__).resolve().parent),
                            str(HOME), terminal_ancestors()],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL).returncode):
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
            preview = with_stats(db, current)
        if not current or current["state"] in ("learning", "deleted"):
            raise ValueError("no such proposal or enabled rule")
        print(describe(preview), file=sys.stderr)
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
        # A clean scan can retire the displayed guard while the person types.
        # Compare all other fields, including the generation, before applying the edit.
        if action != "undo" and current["state"] == "observe" and r.get("state") == "retired":
            r["state"] = "observe"
            r.pop("retired_reason", None)
        if action != "undo" and current != r:
            raise ValueError("rule changed. Review it again")
        state = r["state"]
        if action == "accept" and state == "draft":
            if not safe_rule(r):
                raise ValueError("this answer asks every time")
            r["state"] = "active"
        elif action == "enforce" and state == "observe":
            r["state"] = "enforce"
        elif action == "observe" and state in ("enforce", "retired"):
            if state == "retired":
                reset_stats(db, r)
            r["state"] = "observe"
        elif action == "literal" and state == "observe":
            if not literal or not literal.strip() or not literal.isprintable() or len(literal) > 500:
                raise ValueError("use a printable literal of 1 to 500 characters")
            if literal != r["value"]:
                reset_stats(db, r)
                r["value"] = literal
        elif action in ("pause", "undo") and state == "active":
            r["state"] = "draft"
        elif action == "delete" and state != "deleted":
            db.execute("DELETE FROM guard_stats WHERE id=?", (rid,))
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
        if database_path().exists():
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
        if mode == "view":
            try:
                notices(project, db)
            except (OSError, ValueError, sqlite3.Error):
                print("Could not load returned mistakes.", file=sys.stderr)


def review_scope(url):
    url = re.sub(r"^(?:https?://github\.com/|git@github\.com:|file://)", "", url)
    if url.endswith(".git"):
        url = url[:-4]
    if "://" in url or "@" in url:
        return "remote/" + hashlib.sha256(url.encode()).hexdigest()[:16]
    return url


def review_repo(item, project):
    # The scope drops .git for identity, but a local bare path needs it.
    local = re.sub(r"^file://", "", item.get("url", ""))
    if Path(local).is_absolute() and review_scope(local) == project and Path(local).is_dir():
        return local
    repo = item.get("repo")
    lane = item.get("lane") or item.get("id")
    if not repo and lane and Path(lane).name == lane:
        try:
            record = (HOME / "remote" / (lane + ".json")).read_text(encoding="utf-8")
            repo = json.loads(record).get("repo")
        except (OSError, ValueError, AttributeError):
            return None
    if isinstance(repo, str) and Path(repo).is_absolute():
        if review_scope(git("-C", repo, "remote", "get-url", "origin")) == project:
            return repo
    return None


def review(item):
    from hub_cards import scan_words
    if item.get("stale") or item["state"] != "verdict" or not item.get("url"):
        return
    project = review_scope(item["url"])
    heads = item.get("heads") or [item["head"]]
    findings = {}
    for line in sys.stdin:
        m = re.match(r"^(?:[-*+]|\d+[.)])\s+(?:\[ \]\s*)?(.+)", line)
        if not m or m[1].lower().startswith("[x]"):
            continue
        text = clean(re.sub(r"^(\S+):\d+(?::\d+)?[: ]+", "", m[1]))
        if not text or len(text) > 500 or text.lower().strip(".!") in ("none", "n/a", "nothing", "no findings"):
            continue
        try:
            scan_words(line, text)
        except (ValueError, OSError, subprocess.TimeoutExpired):
            print("Secret check failed. A finding was left out.", file=sys.stderr)
            continue
        quoted = re.search(r"`([^`]+)`", text)
        findings[text] = quoted[1] if quoted else text
    if not findings:
        return
    with database() as db:
        ids = {key("guard", project, text) for text in findings}
        pairs = sorted({(r["fixes"][-1]["commit"], head) for r in read_rules(db)
                        if r["id"] in ids and r.get("fixes") for head in set(heads).difference(sources(r))})
        repo = review_repo(item, project) if pairs else None
        # Callers hold a lock, so all Git work shares one limit. An unchecked pair is reported as uncertain.
        deadline = time.monotonic() + 5
        orders = {pair: relation(*pair, repo, deadline - time.monotonic()) for pair in pairs}
        db.execute("BEGIN IMMEDIATE")
        for text, literal in findings.items():
            try:
                for head in heads:
                    learn(db, "guard", project, text, literal, head, finding=item["finding"], orders=orders)
            except (ValueError, KeyError, TypeError, AttributeError, IndexError):
                # One damaged saved rule must not lose the other findings.
                print("Skipping damaged rule", key("guard", project, text), file=sys.stderr)


def card_findings(projects):
    path = database_path()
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


COUNTERS = ("evaluations", "hits", "last_fired", "first_evaluation")


def with_stats(db, rule):
    if rule.get("kind") != "guard":
        return rule
    row = db.execute("SELECT data FROM guard_stats WHERE id=?", (rule["id"],)).fetchone()
    # Pre-split records carry their own counters until the first scan or reset.
    try:
        stats = json.loads(row[0]) if row else {k: rule[k] for k in COUNTERS if k in rule}
        if not isinstance(stats, dict) or any(
                k not in COUNTERS or type(v) is not int or v < 0 for k, v in stats.items()):
            raise ValueError
        if stats.get("last_fired"):
            time.gmtime(stats["last_fired"])
        return dict(rule, **stats)
    except (ValueError, TypeError, OverflowError, OSError):
        print("Skipping damaged counts", ascii(rule["id"]), file=sys.stderr)
        return {k: v for k, v in rule.items() if k not in COUNTERS}


def reset_stats(db, rule):
    db.execute("DELETE FROM guard_stats WHERE id=?", (rule["id"],))
    rule["generation"] = uuid.uuid4().hex
    for field in COUNTERS + ("retired_reason",):
        rule.pop(field, None)


def unused(rule, now):
    return (rule.get("evaluations", 0) >= MIN_EVALUATIONS and not rule.get("hits")
            and now - rule.get("first_evaluation", now) >= MONTH)


def record_scan(db, scanned, hits, changes=None):
    db.execute("BEGIN IMMEDIATE")
    matched = {}
    now = int(time.time())
    for snapshot in scanned:
        r = get(db, snapshot["id"])
        hit = snapshot["id"] in hits
        if (r.get("state") not in ("observe", "enforce", "retired")
                or r.get("generation") != snapshot.get("generation")
                or r["value"] != snapshot["value"] or r["source"] != snapshot["source"]):
            continue
        if r["state"] == "retired":
            if not hit:
                continue
            r["state"] = "observe"
            r.pop("retired_reason", None)
            save(db, r)
        loaded = with_stats(db, r)
        stats = {k: loaded[k] for k in COUNTERS if k in loaded}
        stats.setdefault("first_evaluation", now)
        stats["evaluations"] = stats.get("evaluations", 0) + 1
        if hit:
            stats["hits"] = stats.get("hits", 0) + 1
            stats["last_fired"] = now
            change = (changes or {}).get(r["id"])
            if change and r.get("fixes") == snapshot.get("fixes"):
                occurrence(r, *change)
                save(db, r)
            matched[r["id"]] = dict(r, **stats)
        elif r["state"] == "observe" and unused(stats, now):
            r["state"] = "retired"
            r["retired_reason"] = "No hits in at least 30 evaluations over 30 days"
            save(db, r)
        result = db.execute("INSERT OR REPLACE INTO guard_stats VALUES (?,?)", (r["id"], json.dumps(stats)))
        if result.rowcount != 1 or with_stats(db, r) != dict(r, **stats):
            raise ValueError("could not verify guard counts")
    return matched


def guard(projects):
    with database() as db:
        rules = list(read_rules(db))
    pending = {r["id"]: r for r in rules if r.get("kind") == "guard" and r["state"] in ("observe", "enforce")
               and r["scope"] in projects}
    scanned = list(pending.values())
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
    matched = {}
    if scanned:
        try:
            changes = committed_hits(found)
            with db:
                matched = record_scan(db, scanned, {r["id"] for r in found}, changes)
        except (sqlite3.Error, ValueError):
            matched = {}
            print("Could not save guard counts.", file=sys.stderr)
    if found:
        for r in found:
            print("WHAT:", describe(matched.get(r["id"], r), counts_available=r["id"] in matched))
        enforce = any(r["state"] == "enforce" for r in found)
        print("MODE:", "enforce" if enforce and os.getenv("OSRC_GUARD_MODE_OVERRIDE") != "observe" else "observe")
        print("FIX: Address the review finding in the added lines.")
        return 1
    return 0


def main(action, *args):
    if action == "terminal-ancestors":
        print(terminal_ancestors())
    elif action == "transition":
        with open(3, encoding="utf-8") as payload:
            old, task = json.load(payload)
        transition(old, task, args[0] if args else "")
        print(json.dumps(task))
    elif action == "learn":
        record_answer(json.load(sys.stdin))
    elif action in ("find", "decide", "forget"):
        history(action, *args)
    elif action == "hints":
        hints(json.load(sys.stdin), *args)
    elif action == "review":
        item = json.loads(Path(args[0]).read_text(encoding="utf-8"))
        item["finding"] = "review/items/" + Path(args[0]).name
        review(item)
    elif action == "finding":
        task = json.loads(Path(args[0]).read_text(encoding="utf-8"))
        source = "{plan}/{id}/{attempts}".format(**task)
        heads = sorted(set(filter(None, (task.get("reviewed_heads") or {}).values())))
        source = task.get("reviewed_head") or source
        review(dict(state="verdict", url=scope(task), heads=heads, head=source,
                    finding="plans/{plan}/tasks/{id}.json".format(**task)))
    elif action == "risk-report":
        total = flagged = unreadable = 0
        for path in (HOME / "plans").glob("*/tasks/*.json"):
            try:
                task = json.loads(path.read_text(encoding="utf-8"))
                hold = task.get("hold") or {}
                if hold.get("reason") and not hold.get("risk"):
                    total += 1
                    flagged += int(risky(dict(task, prompt="", deliver="local",
                                              hold=dict(hold, said=""))))
            except (OSError, ValueError, TypeError, AttributeError):
                unreadable += 1
        print(f"Risk words in {flagged}/{total} unlabeled hold questions. Unreadable tasks: {unreadable}.")
    elif action == "card-findings":
        card_findings({review_scope(p) for p in args if p})
    elif action == "guard":
        return guard({review_scope(p) for p in args if p})
    elif action == "fix":
        fix(*args)
    elif action == "list":
        if not database_path().exists():
            return
        with database() as db:
            listing(db)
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
