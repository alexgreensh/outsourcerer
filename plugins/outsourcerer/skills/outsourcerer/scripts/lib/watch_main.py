"""Claude hooks record the fact of a prompt. Only the existing watcher publishes it."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hub_cards import Cards, read, rows, scan_words, stamp, valid, write

LABELS = {"permission": "Permission needed", "question": "Question waiting",
          "idle": "Waiting at the input prompt"}
FINISH = {"UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "Stop", "SessionEnd"}


def sessions():
    folder = Path(os.environ.get("OSRC_CLAUDE_SESSIONS_DIR") or Path.home() / ".claude/sessions")
    result = {}
    for path in folder.glob("*.json"):
        try:
            row = read(path, {})
            sid = valid(row.get("sessionId"))
            pid = int(row["pid"])
            if 1 < pid <= 2147483647:
                result[sid] = dict(row, pid=pid)
        except (AttributeError, KeyError, OSError, TypeError, ValueError, OverflowError):
            continue
    return result


def delegated(home, sid):
    # A tmux lane may lack the job environment. The registry links it to its Claude id.
    registry = Path(home) / "sessions/registry.jsonl"
    if registry.is_symlink() or not registry.is_file():
        return False
    with registry.open(encoding="utf-8", errors="replace") as stream:
        for line in stream:
            if sid not in line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if (isinstance(row, dict) and not row.get("main") and row.get("event") == "start"
                    and row.get("cc_session_id") == sid):
                return True
    return False


def hook_parent():
    # A command hook can have an intermediate shell. Never read its command arguments.
    if os.name == "nt":
        return None
    pid = os.getppid()
    for _ in range(4):
        try:
            info = subprocess.run(["ps", "-p", str(pid), "-o", "ppid=", "-o", "comm="],
                                  capture_output=True, encoding="utf-8", errors="replace", timeout=1).stdout.split(None, 1)
            if len(info) != 2:
                break
            if Path(info[1].strip()).name.lower() in ("claude", "claude-code"):
                return pid
            pid = int(info[0])
            if pid <= 1:
                break
        except (OSError, ValueError, subprocess.TimeoutExpired):
            break
    return None


def gone(wait, row):
    pid = wait.get("pid")
    if row and (row.get("jobId") or row.get("kind", "interactive") != "interactive"):
        return True
    if wait.get("registered") and (not row or pid != row["pid"] or
                                   (wait.get("started") and wait["started"] != row.get("startedAt"))):
        return True
    # On Windows os.kill(pid, 0) can terminate a process. Use the session registry there.
    if isinstance(pid, int) and 1 < pid <= 2147483647 and os.name != "nt":
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            pass
    return False


def prompt_kind(event, row):
    name = event.get("hook_event_name")
    if name == "PreToolUse" and event.get("tool_name") == "AskUserQuestion":
        return "question"
    if name == "PermissionRequest":
        return "question" if event.get("tool_name") == "AskUserQuestion" else "permission"
    if name == "Notification":
        kind = event.get("notification_type")
        if kind == "permission_prompt":
            return "permission"
        if kind == "idle_prompt" and row and row.get("status") == "waiting":
            # Idle after a finished turn is normal, even if the last sentence ended in '?'.
            reason = str(row.get("waitingFor", "")).lower()
            if reason in ("permission", "approval"):
                return "permission"
            if reason in ("question", "askuserquestion"):
                return "question"
            if reason in ("input", "user_input", "user", "prompt"):
                return "idle"
    return None


def place(sid, row):
    name = row.get("name") if row else None
    if isinstance(name, str):
        name = " ".join("".join(c if c.isprintable() else " " for c in name).split())[:60]
        try:
            scan_words(name)
        except ValueError:
            name = ""
        if name:
            return 'Open Claude session "%s" (%s).' % (name, sid)
    return "Open Claude session " + sid + "."


def moved_on(wait, row):
    """Only a status that changed after the prompt appeared proves it was answered. Claude may keep
    saying "busy" while its prompt is open, so the word alone proves nothing. The 2 seconds cover a
    status written while the prompt was opening."""
    changed = row.get("statusUpdatedAt")
    return (row.get("status") in ("working", "running", "busy", "done", "ended", "idle")
            and isinstance(changed, (int, float)) and changed / 1000 > wait["since"] + 2)


def edit_question(cards, sid, wait, add, row=None):
    path = cards.path("decisions", sid)
    doc = read(path, [])
    if isinstance(doc, dict):
        doc.setdefault("decisions", [])
    items = rows(doc)
    key = "watch-main-" + wait["revision"]
    existing = [item for item in items if isinstance(item, dict) and item.get("id") == key
                and item.get("mainWait")]
    if add:
        if existing:  # A crash after saving the card but before recording delivery.
            return
        path.parent.mkdir(mode=0o700, exist_ok=True)
        q = LABELS[wait["kind"]] + ". " + place(sid, row)
        scan_words(q)
        items.append(dict(id=key, revision=wait["revision"], mainWait=wait["kind"],
                          q=q, status="wait", askedAt=stamp(wait["since"]), options=[],
                          why="Review and respond in that session. This notice cannot accept an answer."))
    elif existing:
        items[:] = [item for item in items if item not in existing]
        if doc == [] and wait.get("created"):
            path.unlink()
            return
    else:
        return
    write(path, doc)


def clear_wait(cards, path, wait, ended=False):
    if ended:
        wait["phase"] = "gone"
    else:
        wait["phase"] = "cleared"
    # Persist cancellation first. A failed card edit must retry removal, never publication.
    write(path, wait)
    edit_question(cards, path.stem, wait, False)
    if ended or not wait.get("tool"):
        path.unlink()
    else:
        wait["removed"] = True
        write(path, wait)


def tool_id(event):
    key = event.get("tool_use_id")
    return hashlib.sha256(key.encode()).hexdigest() if isinstance(key, str) and key else None


def signal_wait(cards, path, wait, event, row, now):
    name = event.get("hook_event_name")
    tool = tool_id(event)
    if name in FINISH:
        if wait and (wait["phase"] != "cleared" or name == "SessionEnd"):
            if name in ("PostToolUse", "PostToolUseFailure") and tool and wait.get("tool") not in (None, tool):
                return  # A parallel tool finished, not the one asking.
            clear_wait(cards, path, wait, name == "SessionEnd")
        return
    kind = prompt_kind(event, row)
    if not kind or gone({}, row):
        return
    if wait:
        if wait["phase"] in ("cleared", "gone") and not wait.get("removed"):
            clear_wait(cards, path, wait, wait["phase"] == "gone")
        if tool and tool == wait.get("tool"):
            return
        if wait["phase"] in ("waiting", "alerted"):
            if not tool or not wait.get("tool"):
                if tool:
                    wait["tool"] = tool
                    write(path, wait)
                return
            clear_wait(cards, path, wait)
    wait = dict(kind=kind, description=LABELS[kind], since=now, tool=tool, revision=uuid.uuid4().hex,
                pid=row["pid"] if row else hook_parent(), registered=bool(row), started=start_time(row))
    wait["phase"] = "waiting"
    write(path, wait)


def start_time(row):
    value = row.get("startedAt") if row else None
    return value if isinstance(value, int) else None


def publish(cards, path, wait, row, now, grace):
    if wait["phase"] in ("cleared", "gone"):
        if wait["phase"] == "gone" or gone(wait, row):
            clear_wait(cards, path, wait, True)
        elif not wait.get("removed"):
            clear_wait(cards, path, wait)
        return
    if gone(wait, row):
        clear_wait(cards, path, wait, True)
        return
    if row:
        if moved_on(wait, row):
            clear_wait(cards, path, wait)
            return
        if not wait.get("registered"):
            wait.update(registered=True, pid=row["pid"], started=start_time(row))
            write(path, wait)
    if wait["phase"] == "alerted":
        return
    if now < wait["since"]:  # Clock corrected backwards. Allow a fresh grace interval.
        wait["since"] = now
        write(path, wait)
    if now - wait["since"] >= grace:
        if "created" not in wait:
            wait["created"] = not cards.path("decisions", path.stem).exists()
            write(path, wait)
        edit_question(cards, path.stem, wait, True, row)
        wait["phase"] = "alerted"
        write(path, wait)


def main(action, home):
    cards = Cards(home)
    root = Path(home) / "watchsvc"
    folder = root / ".main"
    if root.is_symlink() or folder.is_symlink():
        return 1
    now = int(os.environ.get("OSRC_NOW") or time.time())
    if action == "hook":
        if (os.environ.get("OUTSOURCERER_DEPTH", "0") not in ("", "0") or
                any(os.environ.get(k) for k in ("OSRC_LANE", "OSRC_JOB_DIR", "OSRC_JOB_TOKEN"))):
            return 0
        if not ((root / "installed").is_file() or (root / "run.lock/pid").is_file()):
            return 0
        event = json.load(sys.stdin.buffer)
        if not isinstance(event, dict) or event.get("agent_id"):
            return 0
        sid = valid(event.get("session_id"))
        path = folder / (sid + ".json")
        finishing = event.get("hook_event_name") in FINISH
        if finishing:
            if not path.exists():
                return 0
        else:
            scan_words(sid)  # before even naming a lock file
            if delegated(home, sid):
                return 0
        with cards.lock(sid):
            if (root / "stopping").exists() or not root.is_dir():
                return 0
            folder.mkdir(mode=0o700, exist_ok=True)
            row = None if finishing else sessions().get(sid)
            signal_wait(cards, path, read(path, None), event, row, now)
        return 0

    paths = list(folder.glob("*.json"))
    if not paths:
        return 0
    registry = sessions() if action == "tick" else {}
    seconds = os.environ.get("OSRC_WATCH_GRACE", "")
    grace = int(seconds) if re.fullmatch("[0-9]{1,9}", seconds) else 300
    rc = 0
    for path in paths:
        try:
            with cards.lock(path.stem):
                wait = read(path, None)
                if not wait:
                    continue
                if action == "uninstall":
                    clear_wait(cards, path, wait, True)
                elif not (root / "stopping").exists():
                    publish(cards, path, wait, registry.get(path.stem), now, grace)
        except (AttributeError, KeyError, TypeError, ValueError, OSError, OverflowError, subprocess.SubprocessError):
            rc = 1  # Retry independently. Never log hook data or a damaged record.
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main(*sys.argv[1:]))
    except (ValueError, OSError, TypeError, subprocess.SubprocessError):
        sys.exit(0 if sys.argv[1] == "hook" else 1)
