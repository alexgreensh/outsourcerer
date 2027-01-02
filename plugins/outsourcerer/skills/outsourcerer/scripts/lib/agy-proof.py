"""Forward agy answers only. Its init identifies the CLI model, not backend billing."""
import json
import os
import re
import sys

sys.stdout.reconfigure(encoding="utf-8", newline="\n")
sys.stderr.reconfigure(encoding="utf-8")
models = []
results = 0
used = False
bad = False
failure = 0
diagnostics = os.fdopen(4, "a", encoding="utf-8")
last_step = None
pending = ""
for raw in sys.stdin.buffer:
    if not raw.strip():
        continue
    try:
        row = json.loads(raw.decode("utf-8"))
    except ValueError:
        bad = True
        print(raw.decode("utf-8", "replace"), file=sys.stderr, end="")
        continue
    if not isinstance(row, dict):
        bad = True
        continue
    init = row.get("init")
    if isinstance(init, dict) and not results:
        models.append(init.get("model"))
    step = row.get("step_update")
    if isinstance(step, dict) and step.get("step_index") != last_step:
        last_step = step.get("step_index")
        print(">>> [agy] step in progress", file=sys.stderr, flush=True)
        pending = ""
    if isinstance(step, dict) and isinstance(step.get("text_delta"), str):
        lines = (pending + step["text_delta"]).split("\n")
        pending = lines.pop()[:2048]
        for line in lines:
            if line.startswith("OSRC::PROGRESS"):
                print(line, file=sys.stderr, flush=True)
    result = row.get("result")
    if row.get("event") == "result" and isinstance(result, dict):
        results += 1
        error = result.get("error")
        if error or result.get("status") == "ERROR":
            message = str(error or "agy returned status ERROR")
            print(message, file=diagnostics, flush=True)
            failure = 124 if re.search("timeout waiting for response|print timeout after", message, re.I) else 1
        response = result.get("response")
        if isinstance(response, str) and response:
            print(response, flush=True)
        usage = result.get("usage")
        tokens = usage.get("output_tokens") if isinstance(usage, dict) else None
        used = type(tokens) is int and tokens > 0 and not error and result.get("status") != "ERROR"

with os.fdopen(3, "w", encoding="utf-8") as proof:
    if not bad and results == 1 and used and len(models) == 1:
        model = models[0]
        if isinstance(model, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/() +\-]{0,159}", model):
            proof.write(model)
sys.exit(failure)
