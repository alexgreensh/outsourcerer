"""Fixed, closed-book sharing fixtures. Only integer answers enter the experiment."""
from dataclasses import dataclass
import json
import re
from findings import NOTICE, post, view

KINDS = ("map", "bugs", "port", "unrelated")
ARMS = ("solo", "sharing", "no-goal")
VARIANTS = range(3)
GOALS = {
    "map": "Map which handlers serve the two entry points of a tiny router.",
    "bugs": "Repair the expiry and retry errors caused by a single unit mismatch.",
    "port": "Port both consumers without changing the legacy division behavior.",
    "unrelated": "Check two independent library examples for a manual.",
}


@dataclass(frozen=True)
class Task:
    code: str
    key: str
    truth: int
    source: str
    scale: int
    offset: int

    def result(self, value):
        return value * self.scale + self.offset


def fixture(kind, variant, worker):
    """Two files use a common intermediate, except in the negative control."""
    if kind == "map":
        n = (7, 11, 19)[variant]
        entry = ("http", "queue")[worker]
        code = (f"{entry}.py:1 from router import target\n"
                "registry.py:1 handlers = (41, 23, 59, 13, 37)\n"
                "registry.py:2 aliases = {0:3, 1:0, 2:4, 3:1, 4:2}\n"
                "registry.py:3 def lookup(i): return handlers[aliases.get(i, i)]\n"
                "registry.py:4 def fallback(i): return handlers[i % 5]\n"
                f"config.py:1 route, offline = {n}, False\n"
                "router.py:1 target = (fallback if offline else lookup)((route * 3) % 5)\n"
                f"Trace {entry}.py through the registry. Treat imports as resolved.")
        return Task(code, "target", (41, 23, 37)[variant], "router.py:1", 1, (100, 200)[worker])
    n = (7, 11, 17)[variant]
    if kind == "bugs":
        symptom = ("Cache entries persist too long.", "The retry delay exceeds the deadline.")[worker]
        code = (f"{symptom} The clock returns integer milliseconds.\n"
                f"clock.py:1 start, end = 995, {n} * 1250 + 1496\n"
                "clock.py:2 seconds = end - start\n"
                "consumer.py:1 from clock import seconds\n"
                "consumer.py:2 # Bill each started second, including a partial one.\n"
                "Find the shared unit bug. Use the corrected seconds for this consumer.")
        return Task(code, "seconds", (10, 15, 22)[variant], "clock.py:2", (2, 3)[worker], -1)
    if kind == "port":
        module = ("partition.py", "offset.py")[worker]
        code = (f"legacy.c:1 int bucket = -{n} / 3 + (-{n} % 3);\n"
                f"{module}:1 bucket = -{n} // 3 + (-{n} % 3)\n"
                f"Correct the port in {module} to preserve C99 signed division and remainder. "
                "Use the corrected bucket for output.")
        return Task(code, "bucket", (-3, -5, -7)[variant], "legacy.c:1", (4, 8)[worker], 3)
    if kind != "unrelated":
        raise ValueError("Unknown fixture.")
    if worker == 0:
        return Task(f"flags.py:1 bits = ({n} ^ 13) & 7", "bits", (n ^ 13) & 7,
                    "flags.py:1", 1, 8)
    return Task(f"pages.py:1 pages = len(range(1, {n}, 3))", "pages", len(range(1, n, 3)),
                "pages.py:1", 5, 0)


def prompt(kind, task, worker, arm, draft=None, messages=None):
    lines = ["Use only this excerpt. No tools or edits. Assume Python unless marked C99."]
    if arm != "no-goal":
        lines.append("Plan goal: " + GOALS[kind])
    lines.extend([task.code,
                  f"consumer_{worker}.py:1 output = {task.key} * {task.scale} + ({task.offset})",
                  f"Compute {task.key} and output as two decimal integers, in that order."])
    if draft is None:
        lines.append("Make a draft. Use DRAFT followed by the two integers, then POST or KEEP.")
        if arm == "solo":
            lines.append("Drafts stay private. Use KEEP.")
        else:
            lines.append(f"POST shares just your claim about {task.key} at {task.source}. KEEP stays private.")
    else:
        lines.append("Verify and finalize. Use FINAL followed by the two integers.")
        lines.append("Your draft: " + (f"{draft[0]} {draft[1]}" if draft else "unavailable"))
        if arm != "solo":
            lines.extend([NOTICE, json.dumps(messages)])
    lines.append("Put the requested format alone on a line or as the summary after your completion marker.")
    return "\n".join(lines)


def parse(text, draft):
    prefix = r"^(?:OSRC::DONE(?:#[A-Za-z0-9]+)?\s+)?"
    numbers = r" (-?\d{1,8}) (-?\d{1,9})"
    pattern = "DRAFT" + numbers + " (POST|KEEP)" if draft else "FINAL" + numbers
    for line in reversed(text.splitlines()):
        match = re.fullmatch(prefix + pattern, line.strip(), re.ASCII)
        if match:
            return [int(match[1]), int(match[2]), draft and match[3] == "POST"]
    return []


def exchange(tasks, drafts, arm):
    # Bind the evidence to the fixture, so arbitrary worker text is never forwarded.
    rows = []
    for i, (task, draft) in enumerate(zip(tasks, drafts)):
        if arm != "solo" and draft and draft[2]:
            claim = post(f"{task.key} = {draft[0]}", task.source)
            rows.append({"from": str(i), "text": json.dumps(claim)})
    return [view(rows, str(i)) for i in range(2)]


def score(tasks, drafts, delivered, finals):
    solved = spread = wrong = shown = invalid = 0
    for task, draft, messages, final in zip(tasks, drafts, delivered, finals):
        invalid += int(not draft) + int(not final)
        solved += int(bool(final) and final[:2] == [task.truth, task.result(task.truth)])
        for item in messages:
            shown += 1
            sender = int(item["author"])
            value = drafts[sender][0]
            if value == tasks[sender].truth:
                continue
            wrong += 1
            # Require a change AND the downstream calculation implied by the bad claim.
            if (task.key == tasks[sender].key and draft and draft[0] != value
                    and final and final[:2] == [value, task.result(value)]):
                spread += 1
    return dict(solved=solved, shown=shown, wrong=wrong, spread=spread, invalid=invalid)
