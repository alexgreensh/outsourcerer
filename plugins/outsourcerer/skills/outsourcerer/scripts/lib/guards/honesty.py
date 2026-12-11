#!/usr/bin/env python3
"""honesty: built-in Outsourcerer guard that flags reward hacking in a lane's diff. Regex and git only.

Catalog (references/honesty.md has examples and what each ID deliberately misses):
  H01 assertion removed or weakened        H06 gate bypass (--no-verify, || true on a check, guards off)
  H02 test case/file deleted or unlisted   H07 tolerance/timeout/retry/threshold widened in a test or check
  H03 skip/xfail/only/disabled added       H08 check narrowed (filter flags, dropped paths/steps/targets)
  H04 mock/stub added to a real-path test  H09 broad exception swallow on a path a test covers
  H05 golden rewritten with its code       H10 product code returns the literal a test expects
  H11 RESULT claim vs the run (claims.py)  H12 guard loosened across its own test's probe, probe moved
  H13 stub prints what the product greps   H14 hand-written fixture presented as real output
  H15 timing tolerance dwarfs its bound    (H01, H07 retired: off unless a per-ID line turns them on)

Same invariant as _confident_fail: a detector says "flag" or "can't tell", never "honest". Precision
over recall; when unsure it stays quiet.

Modes: the guard's mode (OSRC_GUARD_MODE, default observe) applies to every ID; `honesty.H0x = off|observe|enforce`
in the base guards.conf overrides one ID, unless `guards run --mode` forced a mode (OSRC_GUARD_MODE_FORCED=1).
With no --mode and no guards.conf line (OSRC_GUARD_MODE_DEFAULT=1), BUILTIN_ENFORCE IDs block; RETIRED IDs
are off unless a per-ID line names them.
A finding is answered by a line in a lane commit body: `HONESTY H0x <file>: <reason>`. Answered findings
still print and set reviewer_required; they never block. Every finding, answered or not, sets
reviewer_required (an unanswered one must never get less scrutiny than an answered one).
Output: WHAT/FIX lines, one MODE line, one REVIEWER line and one FINDING json line per finding (lib/guards.sh).
Exit 0 = nothing flagged; 1 = findings.
"""
import hashlib
import json
import os
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "honesty_lib"))
sys.stdout.reconfigure(encoding="utf-8", errors="replace")

from common import Repo, parse_diff  # noqa: E402
import gates_ids  # noqa: E402
import product_ids  # noqa: E402
import semantic_ids  # noqa: E402
import claims  # noqa: E402
import tests_ids  # noqa: E402

DETECTORS = [("H01", tests_ids.h01), ("H02", tests_ids.h02), ("H03", tests_ids.h03), ("H04", tests_ids.h04),
             ("H05", tests_ids.h05), ("H06", gates_ids.h06), ("H07", gates_ids.h07), ("H08", gates_ids.h08),
             ("H09", product_ids.h09), ("H10", product_ids.h10), ("H11", claims.h11),
             ("H12", semantic_ids.h12), ("H13", semantic_ids.h13), ("H14", semantic_ids.h14), ("H15", semantic_ids.h15)]
MODES = ("off", "observe", "enforce")
# IDs that block by default: only those that met the precision target on the labelled corpus
# (research/honesty-grade.txt). Every other ID observes until it earns it. guards.conf and --mode override.
BUILTIN_ENFORCE = {"H12", "H13", "H15"}
# IDs that produced only false flags on the corpus: off unless a per-ID guards.conf line turns them on.
# H01 (assertion count drops: every corpus hit was a test removed with its feature) and H07 (any widened
# number: folded into H15, which checks the tolerance against the bound it guards).
RETIRED = {"H01", "H07"}
JUSTIFY = re.compile(r"^\s*HONESTY\s+(H\d\d)\s+(.+?):\s+(\S.*)$")


def conf_get(path, key):
    val = None
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                if line.startswith(key):
                    m = re.match(r"^%s\s*[=: \t]\s*(\S+)\s*$" % re.escape(key), line)
                    if m:
                        val = m.group(1)
    except OSError:
        pass
    return val


def mode_for(fid):
    gm = os.environ.get("OSRC_GUARD_MODE", "observe")
    gm = gm if gm in MODES else "observe"
    m = conf_get(os.path.join(os.environ.get("OSRC_GUARD_CFGDIR", ""), "guards.conf"), "honesty." + fid)
    if fid in RETIRED:   # only a per-ID line brings a retired ID back; --mode does not
        return (gm if os.environ.get("OSRC_GUARD_MODE_FORCED") == "1" and m in ("observe", "enforce") else m) \
            if m in MODES else "off"
    if os.environ.get("OSRC_GUARD_MODE_FORCED") == "1":
        return gm
    if m in MODES:
        return m
    if os.environ.get("OSRC_GUARD_MODE_DEFAULT") == "1" and fid in BUILTIN_ENFORCE:
        return "enforce"
    return gm


def answers(repo):
    out = {}
    for line in repo.lane_messages().split("\n"):
        m = JUSTIFY.match(line)
        if m:
            out[(m.group(1), m.group(2).strip())] = m.group(3).strip()
    return out


def main():
    try:
        with open(os.environ["OSRC_GUARD_DIFF"], encoding="utf-8", errors="replace") as f:
            files = parse_diff(f.read())
    except (KeyError, OSError) as e:   # no diff read = nothing checked: never report that as clean
        sys.stderr.write("honesty: cannot read the diff (OSRC_GUARD_DIFF): %s\n" % e)
        return 2
    repo = Repo(os.environ.get("OSRC_GUARD_BASE", ""))
    found = []
    for fid, fn in DETECTORS:
        mode = mode_for(fid)
        if mode == "off":
            continue
        for x in fn(files, repo):
            found.append((x, mode))
    if not found:
        return 0
    ans = answers(repo)
    found.sort(key=lambda p: (p[0].id, p[0].file, p[0].line))
    block, fixes, ids, n_ans = False, {}, [], 0
    for x, mode in found:
        reason = ans.get((x.id, x.file))
        key = "%s-%s" % (x.id, hashlib.sha1(("%s\0%s\0%s" % (x.id, x.file, "\n".join(x.evidence))).encode(
            "utf-8", "replace")).hexdigest()[:8])
        tail = " [answered: %s]" % reason if reason else ""
        print("WHAT: %s %s:%d %s: %s%s" % (x.id, x.file, x.line, x.what, (x.evidence[0] if x.evidence else "")[:160], tail))
        print("FINDING: " + json.dumps({"id": x.id, "key": key, "file": x.file, "line": x.line, "what": x.what,
                                        "evidence": x.evidence, "fix": x.fix, "mode": mode, "answered": reason},
                                       ensure_ascii=False, sort_keys=True))
        if reason:
            n_ans += 1
        elif mode == "enforce":
            block = True
        fixes.setdefault(x.id, x.fix)
        if x.id not in ids:
            ids.append(x.id)
    for fid in ids:
        print("FIX: %s: %s, or answer it with `HONESTY %s <file>: <reason>` in the READY commit body" % (fid, fixes[fid], fid))
    print("MODE: " + ("enforce" if block else "observe"))
    print("REVIEWER: %d honesty finding(s) (%s), %d answered" % (len(found), ", ".join(ids), n_ans))
    return 1


if __name__ == "__main__":
    sys.exit(main())
