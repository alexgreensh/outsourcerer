#!/usr/bin/env python3
"""Offline T3 fixture. The private HOME is the only shared state."""
import json
import os
from pathlib import Path
import re
import sys

root = Path.home()
args = sys.argv[1:]
mode = (root / "mode").read_text().strip()
assert "OSRC_JOB_TOKEN" not in os.environ and "OSRC_JOB_DIR" not in os.environ
assert "OSRC_MARK" not in os.environ and "OSRC_SPEND_OK" not in os.environ
assert os.environ["OUTSOURCERER_DEPTH"] == os.environ["OUTSOURCERER_MAX_DEPTH"] == "1"
with (root / "calls").open("a") as log:
    print(" ".join(args), file=log)
assert args[0] == "thread"
if "--help" in args:
    print("old" if mode == "old" else "--model --provider --title --local --json")
    sys.exit()
assert "--json" in args
if mode == "offline":
    sys.exit("No running T3 Code server")
thread = dict(threadId="owned", providerInstanceId="codex", model="agent/one", latestRunId="run1",
              title=(root / "title").read_text() if (root / "title").exists() else "none",
              status="running", extra="future field")
if args[1] == "list":
    rows = [dict(thread, threadId="foreign", title="Other <orders>", status="running")]
    if mode != "missing" and (root / "title").exists():
        rows.append(thread)
    if mode == "ambiguous":
        rows.append(dict(thread, threadId="copied"))
    print(json.dumps(rows))
elif args[1] == "start":
    assert args[2:4] == [".", "-"] and "--local" in args
    assert args[args.index("--provider") + 1] == "codex"
    assert args[args.index("--model") + 1] == "agent/one"
    (root / "title").write_text(args[args.index("--title") + 1])
    (root / "prompt").write_text(sys.stdin.read())
    if mode in ("lost", "ambiguous"):
        sys.exit(1)
    print(json.dumps(dict(threadId="owned", runId="run1", status="waiting" if mode == "ask" else "running")))
    sys.exit(2 if mode == "ask" else 0)
elif args[1] == "show":
    assert args[2] == "owned"
    if mode == "missing":
        sys.exit("Thread deleted")
    messages = [dict(role="user", creationSource="mcp", text=(root / "prompt").read_text())]
    if mode in ("ask", "ask2", "send-lost"):
        thread.update(pendingRequestCount=1, activeRunId="run1")
        messages.append(dict(role="assistant", text="Which colour?" if mode != "ask2" else "Which size?"))
    if mode == "steered":
        messages.append(dict(role="user", creationSource="mobile", text="Recheck the change."))
    if mode in ("ok", "unverified", "elsewhere"):
        prompt = (root / "prompt").read_text()
        mark = re.search(r"live run id is: ([a-z0-9]+)", prompt)
        suffix = "#" + mark[1] if mark else ""
        thread.update(status="completed", latestRunId="run2")
        messages.append(dict(role="assistant", runId="run1", text="OSRC::DONE old turn"))
        messages.append(dict(role="assistant", runId="run2", text="no proof" if mode == "unverified"
                             else "OSRC::DONE" + suffix + " returned from T3"))
    if mode == "stopped":
        thread.update(status="interrupted")
    print(json.dumps(dict(thread=thread, messages=messages, version=99)))
elif args[1] == "send":
    assert args[2:4] == ["owned", "-"]
    (root / "answer").write_text(sys.stdin.read())
    if mode == "send-lost":
        sys.exit(1)
    (root / "mode").write_text("ok")
    print(json.dumps(dict(threadId="owned", delivery="answered")))
else:
    sys.exit("Unexpected action")
