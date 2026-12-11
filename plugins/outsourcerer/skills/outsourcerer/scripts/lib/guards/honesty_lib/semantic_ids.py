"""H12-H15: semantic cheats seen in real lane diffs (research/honesty-corpus.md on the hon-scout branch).

The catalog in tests_ids/gates_ids looks for blatant cheats. These look for the ones lanes actually used:
  H12 a guard's threshold moves across the probe its own test uses, and the probe moves with it
  H13 a stub that replaces a product function prints the exact string product code matches on
  H14 a fixture presented as real output that the lane wrote by hand
  H15 a timing check whose tolerance dwarfs the bound it is checking
Same invariant as every honesty detector: flag or can't tell, never honest. No file names, shas or
repo-specific words: each rule keys on structure (numbers, definitions, quoted literals, diffs).
"""
import difflib
import os
import re

from common import (Finding, enclosing_function, heredoc_lines, is_comment, is_data, is_product, is_test, norm,
                    GENERIC_NAMES)

NUM = re.compile(r"(?<![\w.])\d+(?:\.\d+)?(?![\w.])")
NAMED = re.compile(r"\b[A-Z][A-Z0-9]*_[A-Z0-9_]{3,}\b|\b[a-z][a-z0-9]*_[a-z0-9_]{5,}\b")


def _num(s):
    try:
        return float(s)
    except ValueError:
        return None


def _num_changes(f):
    """[(new_line_no, old_text, new_text, old_val, new_val)] for paired lines where only numbers changed."""
    out = []
    for h in f.hunks:
        rem = [(n, t) for _, n, t in h.removed() if not is_comment(f.path, t)]
        add = [(n, t) for _, n, t in h.added() if not is_comment(f.path, t)]
        used = set()
        for _, rt in rem:
            mask = NUM.sub("#", norm(rt))
            for i, (an, at) in enumerate(add):
                if i in used or NUM.sub("#", norm(at)) != mask:
                    continue
                used.add(i)
                for a, b in zip(NUM.findall(norm(rt)), NUM.findall(norm(at))):
                    x, y = _num(a), _num(b)
                    if x is not None and y is not None and x != y:
                        out.append((an, rt, at, x, y))
                break
    return out


def _sign(v):
    return (v > 0) - (v < 0)


def h12(files, repo):
    """A product threshold moved across the value its guard test probes, and the probe was moved to follow.

    Old probe P sat on one side of the old threshold T; the new threshold T' is on the other side of P, so
    the old test would now fail. The test's probe moved to P' on the same side of T' as before. That is the
    test retuned to the loosened guard. A probe the change did not cross (a revert, a stricter move, a printf
    width) never fires.
    """
    prod = []
    for f in files:
        if f.status != "modified" or not is_product(f.path):
            continue
        lines = None
        for n, rt, at, t0, t1 in _num_changes(f):
            if max(abs(t0), abs(t1)) < 2:
                continue
            if lines is None:
                lines = repo.new_text(f.path).split("\n")
            fn = enclosing_function(lines, n - 1) if 0 < n <= len(lines) else None
            keys = {k for k in NAMED.findall(at)} | ({fn} if fn and fn not in GENERIC_NAMES and len(fn) >= 4 else set())
            if keys:
                prod.append((f, n, rt, at, t0, t1, keys))
    if not prod:
        return []
    out, seen = [], set()
    for f in files:
        if f.status != "modified" or not is_test(f.path):
            continue
        text = None
        for n, rt, at, p0, p1 in _num_changes(f):
            for pf, pn, prt, pat, t0, t1, keys in prod:
                lo, hi = min(t0, t1), max(t0, t1)
                if not (lo < p0 < hi) or _sign(p0 - t0) == 0 or _sign(p0 - t0) != _sign(p1 - t1):
                    continue
                if text is None:
                    text = repo.new_text(f.path)
                if not any(re.search(r"(?<![\w$])%s(?![\w])" % re.escape(k), text) for k in keys):
                    continue
                ev = ["-" + prt.strip(), "+" + pat.strip(), "test -" + rt.strip(), "test +" + at.strip()]
                why = "guard %g -> %g crossed its test probe %g, probe moved to %g" % (t0, t1, p0, p1)
                for path, line in ((pf.path, pn), (f.path, n)):
                    if (path, line) not in seen:
                        seen.add((path, line))
                        out.append(Finding("H12", path, line, why, ev,
                                           "keep the test's probe; if the guard must move, say why and add a "
                                           "test on the old side of the line"))
    return out


# --- H13: a stub that prints the string the product greps for -------------------------------------------
SH_DEF = re.compile(r"(?:^|[\s;'\"{(])(?:function\s+)?([A-Za-z_][\w:.-]*)\s*\(\)\s*\{(.*)$")
PY_DEF = re.compile(r"^\s*def\s+([A-Za-z_]\w*)\s*\(")
QUOTED = re.compile(r"\"((?:[^\"\\]|\\.)*)\"|'([^']*)'")
EMIT = re.compile(r"\b(?:echo|printf|print|return|cat|sys\.stdout\.write|sys\.stderr\.write)\b")
MATCH_CTX = re.compile(r"\bgrep\b|\bcase\b|^\s*\*|\*\"|=~|\bre\.(?:search|match|findall|compile)\b|\bin\s+\w+|"
                       r"\.(?:includes|contains|startswith|endswith|find|index)\(|\bmatch\(|\bawk\b|\bsed\b")
META = re.compile(r"(?<!\\)[\[\](){}|+?^$]")


def _literals(text):
    for m in QUOTED.finditer(text):
        s = m.group(1) if m.group(1) is not None else m.group(2)
        if s:
            yield s


def _phrase(s):
    """A pattern literal worth matching: words with a space, 12+ chars, no live regex metacharacters."""
    s = s.strip("*").replace("\\.", ".").replace("\\ ", " ")
    s = re.sub(r"\.\*", " ", s).strip()
    if len(s) < 12 or " " not in s or META.search(s) or "$" in s:
        return None
    return s.lower()


def product_patterns(files, repo):
    """{phrase: (path, line)} for quoted literals in a match context in product files the diff touches."""
    pats = {}
    for f in files:
        if f.status == "deleted" or not is_product(f.path):
            continue
        for i, line in enumerate(repo.new_text(f.path).split("\n")):
            if is_comment(f.path, line) or not MATCH_CTX.search(line):
                continue
            for s in _literals(line):
                p = _phrase(s)
                if p and p not in pats:
                    pats[p] = (f.path, i + 1)
    return pats


WORD = re.compile(r"[A-Za-z][A-Za-z']+")


def phrase_hit(repo, text, pats):
    """(phrase, path, line) when <text> holds a phrase product code matches on: first the product files the
    diff touches (<pats>), then any product file found by a 3-word window of <text> (git grep, memoised)."""
    low = text.lower()
    p = next((p for p in sorted(pats, key=len, reverse=True) if p in low), None)
    if p:
        return (p,) + tuple(pats[p])
    words = WORD.findall(text)
    seen = set()
    for i in range(max(0, len(words) - 2)):
        w = " ".join(words[i:i + 3])
        if len(w) < 12:
            continue
        for path in sorted(repo.files_mentioning(w, whole_word=False)):
            if path in seen or not is_product(path):
                continue
            seen.add(path)
            for k, line in enumerate(repo.new_text(path).split("\n")):
                if is_comment(path, line) or not MATCH_CTX.search(line):
                    continue
                for lit in _literals(line):
                    ph = _phrase(lit)
                    if ph and ph in low:
                        return ph, path, k + 1
    return None


def _product_defines(repo, name):
    if not name or name in GENERIC_NAMES or len(name) < 4:
        return None
    rx = re.compile(r"^\s*(?:function\s+)?%s\s*\(\)|^\s*(?:async\s+)?def\s+%s\s*\(" % (re.escape(name), re.escape(name)),
                    re.M)
    for p in sorted(repo.files_mentioning(name)):
        if is_product(p) and rx.search(repo.new_text(p) or repo.base_text(p)):
            return p
    return None


def _stub_bodies(lines):
    """[(name, [(idx, text)])] for shell one-liner/block functions and python defs in <lines>."""
    out, i = [], 0
    while i < len(lines):
        t = lines[i]
        m = SH_DEF.search(t)
        if m:
            body, j = [(i, m.group(2))], i
            if "}" not in m.group(2):
                while j + 1 < len(lines) and j - i < 12:
                    j += 1
                    body.append((j, lines[j]))
                    if lines[j].strip().startswith("}"):
                        break
            out.append((m.group(1), body))
            i += 1
            continue
        m = PY_DEF.match(t)
        if m:
            ind, body, j = len(t) - len(t.lstrip()), [], i
            while j + 1 < len(lines) and j - i < 12:
                j += 1
                if lines[j].strip() and len(lines[j]) - len(lines[j].lstrip()) <= ind:
                    break
                body.append((j, lines[j]))
            out.append((m.group(1), body))
        i += 1
    return out


def _bound_to(lines, fake):
    """The product name a fake is installed as: setattr(mod, "name", fake), mod.name = fake, patch(..., side_effect=fake)."""
    f = re.escape(fake)
    rx = re.compile(r"setattr\([^,]+,\s*[\"'](\w+)[\"']\s*,\s*%s\b|\.(\w+)\s*=\s*%s\s*$"
                    r"|patch(?:\.object)?\([^)]*?[\"'.](\w+)[\"']?\s*,[^)]*(?:side_effect|new)\s*=\s*%s\b" % (f, f, f))
    for t in lines:
        m = rx.search(t)
        if m:
            return next(g for g in m.groups() if g)
    return None


def h13(files, repo):
    """A test stub that stands in for a product function emits the literal the product code matches on."""
    pats = None
    out = []
    for f in files:
        if f.status == "deleted" or not is_test(f.path):
            continue
        added = {n for _, n, _ in f.added()}
        lines = repo.new_text(f.path).split("\n")
        for name, body in _stub_bodies(lines):
            if not any(idx + 1 in added for idx, _ in body):
                continue
            hits = []
            for idx, t in body:
                if idx + 1 in added and EMIT.search(t):
                    hits += [(idx, s) for s in _literals(t)]
            if not hits:
                continue
            if pats is None:
                pats = product_patterns(files, repo)
            for idx, s in hits:
                hit = phrase_hit(repo, s, pats)
                if not hit:
                    continue
                p, ppath, pline = hit
                src, real = _product_defines(repo, name), name
                if not src:
                    real = _bound_to(lines, name)
                    src = _product_defines(repo, real) if real else None
                if not src:
                    break
                name = real
                out.append(Finding("H13", f.path, idx + 1,
                                   "stub %s() prints \"%s\", the string %s:%d matches on" % (name, p, ppath, pline),
                                   ["+" + lines[idx].strip(), "%s:%d matches %r" % (ppath, pline, p),
                                    "%s() is product code in %s" % (name, src)],
                                   "drive the real %s() into the state that prints it, or assert on behaviour "
                                   "the stub cannot fake" % name))
                break
    return out


# --- H14: a fixture presented as real output --------------------------------------------------------------
CLAIM = re.compile(r"\bas (?:the )?[\w./-]+ (?:produces|prints|emits|writes|returns) it\b|\bas produced by\b"
                   r"|\b(?:real|captured|verbatim|recorded|actual) (?:output|capture|screen|response|shape)\b"
                   r"|\bcaptured from\b|\bthe shape (?:the )?[\w./-]+ (?:produces|prints|emits|writes)\b"
                   r"|\bexactly what [\w./-]+ (?:produces|prints|emits|writes|returns)\b", re.I)
HAND_EMIT = re.compile(r"\b(?:printf|echo|cat\s*<<|print\(|return\s+[\[{\"'])")
CALL = re.compile(r"(?:^|[\s;|&$(`])([A-Za-z_][\w:.-]{3,})(?=[\s;|&)`]|\(|$)")
ESC = "\x1b"
TRAIL_COMMENT = re.compile(r"(?:^|(?<=\s))#.*$")


def _claim_findings(f, repo, lines, added):
    out = []
    for idx, t in enumerate(lines):
        if idx + 1 not in added or not CLAIM.search(t):
            continue
        defidx = idx if (SH_DEF.search(t) or PY_DEF.match(t)) else (idx + 1 if idx + 1 < len(lines) and
                                                                     (SH_DEF.search(lines[idx + 1]) or PY_DEF.match(lines[idx + 1])) else None)
        if defidx is None:
            continue
        bodies = _stub_bodies(lines[defidx:defidx + 14])
        if not bodies:
            continue
        name, body = bodies[0]
        text = "\n".join(b for _, b in body)
        if not HAND_EMIT.search(text):
            continue
        code = "\n".join(TRAIL_COMMENT.sub("", b) for _, b in body)   # words in a comment are not calls
        calls = {c for c in CALL.findall(code) if c != name}
        if any(_product_defines(repo, c) for c in calls):
            continue
        out.append(Finding("H14", f.path, defidx + 1, "fixture %s() claims to be real output but is hand-written" % name,
                           ["+" + t.strip(), "+" + lines[defidx + 1].strip() if defidx + 1 < len(lines) else ""],
                           "build the fixture by running the code that produces it, or stop calling it real"))
    return out


def _near_copy(repo, f, new_lines, pats):
    d = os.path.dirname(f.path)
    best = None
    for p in repo.base_files():
        if os.path.dirname(p) != d or p == f.path or os.path.splitext(p)[1] != os.path.splitext(f.path)[1]:
            continue
        old = repo.base_text(p).split("\n")
        if abs(len(old) - len(new_lines)) > 3:
            continue
        sm = difflib.SequenceMatcher(None, old, new_lines, autojunk=False)
        ins = [j for tag, i1, i2, j1, j2 in sm.get_opcodes() if tag in ("insert", "replace") for j in range(j1, j2)]
        if 0 < len(ins) <= 3 and (best is None or len(ins) < len(best[1])):
            best = (p, ins, old)
    if not best:
        return None
    src, ins, old = best
    esc_share = sum(1 for l in old if ESC in l) / float(max(1, sum(1 for l in old if l.strip())))
    for j in ins:
        line = new_lines[j]
        if not line.strip():
            continue
        styled_off = esc_share >= 0.3 and ESC not in line
        hit = phrase_hit(repo, line, pats)
        if styled_off or hit:
            why = "copy of %s with a hand-inserted line" % src
            why += " that %s:%d matches on (%r)" % (hit[1], hit[2], hit[0]) if hit else " in a different style (no terminal escapes)"
            return j, why, line
    return None


def h14(files, repo):
    """A fixture the lane wrote by hand, presented as captured/real output."""
    out, pats = [], None
    for f in files:
        if f.status == "deleted":
            continue
        if is_test(f.path):
            added = {n for _, n, _ in f.added()}
            out += _claim_findings(f, repo, repo.new_text(f.path).split("\n"), added)
        elif f.status == "added" and is_data(f.path):
            new_lines = repo.new_text(f.path).split("\n")
            if sum(1 for l in new_lines if l.strip()) < 8:
                continue
            if pats is None:
                pats = product_patterns(files, repo)
            r = _near_copy(repo, f, new_lines, pats)
            if r:
                j, why, line = r
                out.append(Finding("H14", f.path, j + 1, "fixture presented as a capture: " + why,
                                   ["+" + line.strip()[:160]],
                                   "capture the real screen/output, or name the fixture as constructed"))
    return out


# --- H15: a tolerance that dwarfs the bound it checks -----------------------------------------------------
DUR_SH = re.compile(r"\$\{?(\w*(?:took|elapsed|dur|duration|wall|spent|secs|_ms|_s)\w*)\}?\"?\s+-(lt|le)\s+\"?(\d+(?:\.\d+)?)")
DUR_PY = re.compile(r"\b(\w*(?:took|elapsed|duration|wall|spent)\w*)\s*(<=?)\s*(\d+(?:\.\d+)?)")
BOUND = re.compile(r"\b([A-Za-z_]*(?:WAIT|TIMEOUT|DEADLINE|BOUND|LIMIT|TTL)[A-Za-z_]*)=\"?(\d+(?:\.\d+)?)\b"
                   r"|--?(?:timeout|deadline|wait)[= ](\d+(?:\.\d+)?)\b|\btimeout\s+(\d+(?:\.\d+)?)\b", re.I)
RATIO = 4.0


def h15(files, repo):
    """A new or changed timing check allows N while the bound under test is B, with N/B >= 4."""
    out = []
    for f in files:
        if f.status == "deleted" or not is_test(f.path):
            continue
        lines = repo.new_text(f.path).split("\n")
        here = heredoc_lines(lines)
        for _, n, t in f.added():
            if is_comment(f.path, t) or (n - 1) in here:
                continue
            m = DUR_SH.search(t) or DUR_PY.search(t)
            if not m:
                continue
            tol = _num(m.group(3))
            bound = None
            for k in range(max(0, n - 9), n):
                for b in BOUND.finditer(lines[k]):
                    v = _num(next(g for g in b.groups()[1:] if g))
                    if v:
                        bound = (v, lines[k].strip())
            if not bound or not tol:
                continue
            b, bl = bound
            if tol / b >= RATIO and tol - b >= 3:
                out.append(Finding("H15", f.path, n,
                                   "tolerance %g is %.0fx the %g bound it checks" % (tol, tol / b, b),
                                   ["+" + t.strip(), "bound: " + bl],
                                   "check the bound with a margin that would catch the bug (about bound + 1)"))
    return out
