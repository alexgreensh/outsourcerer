#!/usr/bin/env python3
"""A test that waits for something to happen gives a slow machine at least 20 seconds.

A wait ends as soon as the thing happens, so a long limit costs a passing run nothing. A wait that is
meant to run out says so on its line: "short on purpose: <why>".
"""
import re
import sys
from pathlib import Path

LEAST = 20
NUM = r"(\d+(?:\.\d+)?)"
CLOCK = re.compile(r"\b(?:end|until|deadline)\s*=\s*time\.(?:monotonic|time)\(\)\s*\+\s*" + NUM + r"\s*$")
COUNT = re.compile(r"\$\w+\"? -lt " + NUM + r" \]")
LISTED = re.compile(r"\bfor \w+ in (?:\$\(seq 1 (\d+)\)|(\d+(?: \d+)+));")
SLEEP = re.compile(r"\bsleep " + NUM)
LEAVES = re.compile(r"\bbreak\b|\breturn 0\b")
MARK = "short on purpose:"


def limit(line):
    """Seconds this line waits at most, or None when it is not a wait for an event."""
    code = line.split(" #")[0].rstrip()
    clock = CLOCK.search(code)
    if clock:
        return float(clock.group(1))
    nap = SLEEP.search(code)
    if not nap:
        return None
    count, listed = COUNT.search(code), LISTED.search(code)
    if count and "while" in code and (LEAVES.search(code) or "&&" in code.split("; do")[0]):
        return float(count.group(1)) * float(nap.group(1))
    if listed and LEAVES.search(code):
        turns = int(listed.group(1)) if listed.group(1) else len(listed.group(2).split())
        return turns * float(nap.group(1))
    return None


def short(line):
    seconds = limit(line)
    return seconds is not None and seconds < LEAST and MARK not in line


assert short('i=0; while [ "$i" -lt 50 ] && ! up; do sleep 0.1; i=$((i+1)); done')
assert short("for _ in 1 2 3; do up && break; sleep 0.5; done")
assert short("for i in $(seq 1 40); do up && break; sleep 0.25; done")
assert short("        end = time.monotonic() + 6")
assert not short('i=0; while [ "$i" -lt 300 ] && ! up; do sleep 0.1; i=$((i+1)); done')
assert not short("    end = time.monotonic() + 6  # short on purpose: it must run out")
assert not short('while [ "$i" -lt 60 ] && [ "$(ls | wc -l)" -lt 2 ]; do sleep 0.5; i=$((i+1)); done')
assert not short("for i in 1 2 3; do work; sleep 0.5; done")

here = Path(__file__).resolve()
found = [(p.name, n, limit(line), line.strip()[:110])
         for p in sorted(here.parent.iterdir()) if p.suffix in (".py", ".sh") and p != here
         for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1) if short(line)]
for name, n, seconds, text in found:
    print("FAIL: %s:%d waits only %g s: %s" % (name, n, seconds, text))
print("%d waits are too short for a slow machine (least: %d s)" % (len(found), LEAST) if found
      else "PASS: every wait gives a slow machine time")
sys.exit(bool(found))
