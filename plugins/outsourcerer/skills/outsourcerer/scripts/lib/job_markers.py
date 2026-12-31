"""Read job markers from plain lines and assistant text in JSON event logs."""
import json
import re
import sys
from collections import deque
from pathlib import Path


def assistant_text(event):
    if not isinstance(event, dict) or event.get("role", "assistant") != "assistant":
        return
    kind = event.get("type")
    if kind in ("item.completed", "item.updated", "item.started"):
        yield from assistant_text(event.get("item"))
    elif kind == "content_block_delta":
        yield from assistant_text(event.get("delta"))
    elif kind == "result":
        yield event.get("result")
    elif kind in (None, "assistant", "message", "agent_message", "assistant_message",
                  "text", "text_delta", "output_text"):
        yield event.get("text")
        yield from assistant_text(event.get("message"))
        content = event.get("content")
        if isinstance(content, list):
            for block in content:
                yield from assistant_text(block)
        else:
            yield content


def lines(stream):
    for raw in stream:
        if b"OSRC::" not in raw:
            continue
        line = raw.decode("utf-8", "replace").strip()
        if line.startswith("{"):
            try:
                for text in assistant_text(json.loads(line)):
                    if isinstance(text, str):
                        for part in text.split("\n"):
                            yield part.strip()
            except (ValueError, RecursionError):
                continue
        else:
            yield line


def search(source, mark, names, keep, name_only):
    # Anything but a longer word or another signature may follow, as in "DONE#id: summary".
    end = r"(?![0-9A-Za-z_-])" if mark else r"(?![#A-Za-z_])"
    marker = re.compile(r"^(OSRC::(?:" + names + "))" + re.escape("#" + mark if mark else "") + end)
    found = deque(maxlen=keep)
    with source.open("rb") as stream:
        for line in lines(stream):
            match = marker.match(line)
            if match:
                found.append(match[1] if name_only else line)
    return found


def read(job, mode, source):
    try:
        mark = (job / "mark").read_text(encoding="utf-8").strip()
        if not re.fullmatch("[a-zA-Z0-9_-]+", mark):
            return
    except FileNotFoundError:
        mark = ""
    names = {"terminal": "DONE|BLOCKED|NEED_INPUT", "history": "PROGRESS|PLAN",
             "done": "DONE"}.get(mode, "PROGRESS|PLAN|DONE|BLOCKED|NEED_INPUT")
    keep = 5 if mode == "history" else 1
    found = search(source, mark, names, keep, mode == "name")
    if not found and mark and mode in ("terminal", "done"):
        # A finished delegate that forgot to sign still counts, as in _last_marker.
        found = search(source, "", names, keep, False)
    for line in found:
        print(line)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        read(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
    except (OSError, UnicodeError):
        pass
