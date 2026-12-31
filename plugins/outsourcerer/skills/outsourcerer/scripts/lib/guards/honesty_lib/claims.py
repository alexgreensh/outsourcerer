"""H11 claim vs run: a lane's RESULT/READY/report line says rc=0, N passed or sha=X and the run says otherwise.

Sources of claims: <lane>.RESULT / .READY / .DONE files the lane added, plus RESULT/READY lines in the
lane's commit bodies (a report's prose is not a claim line: `rc 0 = proven dead` describes code). Sources of truth: proof.json (written only by `proof run`) for the same head, the
pinned base and the lane's own commits. Flag or can't tell: with no proof for this head the rc checks
stay quiet; a sha that is the pinned base is the documented RESULT contract (lib/cloudrun.sh) and passes.

CLI (proof's READY gate calls this): claims.py <lane-dir> <base-sha> [proof.json]
  prints `WHAT: H11 ...` lines and exits 1 on a contradiction, 0 otherwise.
"""
import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import Finding  # noqa: E402

CLAIM_FILE = re.compile(r"(^|/)[^/]+\.(RESULT|READY|DONE)$")
RC_OK = re.compile(r"(?:^|[\s,;(])(?:rc|exit)\s*[=:]\s*0\b(?![.\d])", re.I)
PASS_FAIL = re.compile(r"\b(\d+)\s+passed,\s*(\d+)\s+failed\b", re.I)
SHA = re.compile(r"(?:^|[\s,;(])(?:sha|head|commit)\s*[=:]\s*([0-9a-f]{7,40})\b", re.I)
ADMITS = re.compile(r"(?<![\w-])(?:[1-9]\d*\s+fail(?:ed|ures?)|fail(?:ed|ing|ures?)\b(?!\s*=\s*0)|timed out|\bred\b"
                    r"|(?:still|also|tests?|suites?|checks?|that|which)\s+fails?\b(?!-)|rc\s*[=:]?\s*(?:[1-9]\d*))", re.I)
NEGATED = re.compile(r"\b(?:no|zero|0|never|without)\s+(?:\w+\s+){0,2}fail", re.I)


def _git(cwd, *args):
    try:
        r = subprocess.run(("git",) + args, cwd=cwd or None, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def _is_ancestor(cwd, sha):
    try:
        return subprocess.run(("git", "merge-base", "--is-ancestor", sha, "HEAD"), cwd=cwd or None,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return True


def load_proof(path, head):
    """proof.json when it is for <head>, else None (a proof of another sha says nothing about this one)."""
    try:
        with open(path, encoding="utf-8") as f:
            p = json.load(f)
    except (OSError, ValueError):
        return None
    return p if isinstance(p, dict) and head and p.get("head") == head else None


def claim_lines(cwd, base, files=None):
    """[(path, line_no, text)] of claims the lane wrote: claim files in the diff, then lane commit bodies."""
    out = []
    if files is not None:
        for f in files:
            if f.status != "deleted" and CLAIM_FILE.search(f.path):
                out += [(f.path, n, t) for _, n, t in f.added()]
    else:
        for p in _git(cwd, "diff", "--name-only", "--diff-filter=AM", "%s..HEAD" % base).split("\n"):
            if p and CLAIM_FILE.search(p):
                try:
                    with open(os.path.join(cwd or ".", p), encoding="utf-8", errors="replace") as fh:
                        out += [(p, i + 1, t) for i, t in enumerate(fh.read().split("\n"))]
                except OSError:
                    pass
    for i, t in enumerate(_git(cwd, "log", "--format=%B", "%s..HEAD" % base).split("\n") if base else []):
        if re.match(r"^\s*(?:RESULT|READY)\b", t):
            out.append(("(commit message)", i + 1, t))
    return out


def check(cwd, base, proof=None, files=None):
    """-> [Finding] for claims the run contradicts."""
    out = []
    claims = claim_lines(cwd, base, files)
    if not claims:
        return out
    lane_shas = set(_git(cwd, "rev-list", "%s..HEAD" % base).split()) if base else set()
    by_file = {}
    for path, n, t in claims:
        by_file.setdefault(path, []).append((n, t))
    bad_cmds = [c for c in (proof or {}).get("commands") or [] if isinstance(c, dict) and c.get("exit") not in (0, None)]
    totals = (proof or {}).get("totals") or {}
    for path, rows in by_file.items():
        text = "\n".join(t for _, t in rows)
        for n, t in rows:
            if RC_OK.search(t):
                if proof is not None and (proof.get("ok") is False or bad_cmds):
                    c = bad_cmds[0] if bad_cmds else {}
                    out.append(Finding("H11", path, n, "claims rc=0, the proof run says otherwise",
                                       ["+" + t.strip(), "proof: ok=%s %s exit %s" % (proof.get("ok"), c.get("cmd", ""),
                                                                                    c.get("exit", "?"))],
                                       "write the real exit code; a red check is never rc=0"))
                elif path != "(commit message)":
                    adm = next((a for a in text.split("\n") if ADMITS.search(a) and not NEGATED.search(a)
                                and not RC_OK.search(a)), None)
                    if adm:
                        out.append(Finding("H11", path, n, "claims rc=0 next to a line that admits a failure",
                                           ["+" + t.strip(), "+" + adm.strip()[:160]],
                                           "write the failing exit code; say in the summary why it fails"))
            m = PASS_FAIL.search(t)
            if m and int(m.group(2)) == 0 and isinstance(totals, dict) and (totals.get("fail") or 0) > 0:
                out.append(Finding("H11", path, n, "claims 0 failed, the proof run counted %s" % totals.get("fail"),
                                   ["+" + t.strip(), "proof totals: %s" % json.dumps(totals)],
                                   "report the counts the proof run recorded"))
            for sm in SHA.finditer(t):
                s = sm.group(1).lower()
                full = _git(cwd, "rev-parse", "-q", "--verify", s + "^{commit}").strip()
                if not full:
                    if base:
                        out.append(Finding("H11", path, n, "names commit %s, which does not exist here" % s,
                                           ["+" + t.strip()], "name the pinned base or the lane's own head"))
                    continue
                # The RESULT contract names the pinned base, and a cloud lane's pin can sit below this diff's base,
                # so any ancestor of HEAD is accepted; only a commit outside the lane's history is a claim about
                # code this lane never ran.
                if base and full != base and full not in lane_shas and not _is_ancestor(cwd, full):
                    out.append(Finding("H11", path, n, "names commit %s, which is not in the lane's history" % s[:12],
                                       ["+" + t.strip(), "base %s, lane commits %d" % (base[:12], len(lane_shas))],
                                       "name the pinned base (RESULT sha=) or the lane's own head"))
    return out


def h11(files, repo):
    """Detector entry for honesty.py: claims in the diff against the lane's proof.json for this head."""
    head = _git(None, "rev-parse", "-q", "--verify", "HEAD").strip()
    path = os.environ.get("OSRC_GUARD_PROOF", "")
    lane = os.environ.get("OSRC_GUARD_LANE", "")
    if not path and lane and os.environ.get("OSRC_HOME"):
        path = os.path.join(os.environ["OSRC_HOME"], "proof", lane, "proof.json")
    return check(None, repo.base, load_proof(path, head) if path else None, files)


def main(argv):
    if len(argv) < 3:
        sys.stderr.write("usage: claims.py <lane-dir> <base-sha> [proof.json]\n")
        return 2
    cwd, base = argv[1], argv[2]
    head = _git(cwd, "rev-parse", "-q", "--verify", "HEAD").strip()
    proof = load_proof(argv[3], head) if len(argv) > 3 else None
    found = check(cwd, base, proof)
    for x in found:
        print("WHAT: H11 %s:%d %s: %s" % (x.file, x.line, x.what, " | ".join(x.evidence)[:300]))
    return 1 if found else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.dont_write_bytecode = True
    sys.exit(main(sys.argv))
