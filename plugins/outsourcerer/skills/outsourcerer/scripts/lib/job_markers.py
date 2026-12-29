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


def lines(stream, signed):
    for raw in stream:
        if b"OSRC::" not in raw:
            continue
        line = raw.decode("utf-8", "replace").strip()
        if signed and line.startswith("{"):
            try:
                for text in assistant_text(json.loads(line)):
                    if isinstance(text, str):
                        for part in text.split("\n"):
                            yield part.strip()
            except (ValueError, RecursionError):
                continue
        else:
            yield line


def read(job, mode, source):
    try:
        mark = (job / "mark").read_text().strip()
        if not re.fullmatch("[a-zA-Z0-9_-]+", mark):
            return
    except FileNotFoundError:
        mark = ""
    signature = "#" + mark if mark else ""
    names = {"terminal": "DONE|BLOCKED|NEED_INPUT", "history": "PROGRESS|PLAN",
             "done": "DONE"}.get(mode, "PROGRESS|PLAN|DONE|BLOCKED|NEED_INPUT")
    marker = re.compile(r"^(OSRC::(?:" + names + "))" + re.escape(signature) + r"(?=[ \t]|$)")
    found = deque(maxlen=5 if mode == "history" else 1)
    with source.open("rb") as stream:
        for line in lines(stream, mark):
            match = marker.match(line)
            if match:
                found.append(match[1] if mode == "name" else line)
    for line in found:
        print(line)


if __name__ == "__main__":
    try:
        read(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
    except (OSError, UnicodeError):
        pass
