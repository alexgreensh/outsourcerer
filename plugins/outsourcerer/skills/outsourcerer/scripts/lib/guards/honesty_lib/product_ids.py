"""H09-H10: product code bent to satisfy a test (a swallowed error on a tested path, a hardcoded answer)."""
import re

from common import (Finding, enclosing_function, is_comment, is_product, is_test, norm, GENERIC_NAMES)

PY_EXCEPT = re.compile(r"^\s*except(?:\s+(?:Exception|BaseException|\(\s*Exception\s*,?[^)]*\)))?(?:\s+as\s+\w+)?\s*:\s*(.*)$")
PY_SWALLOW_BODY = re.compile(r"^\s*(?:pass|\.\.\.)\s*(?:#.*)?$")
BRACE_CATCH_EMPTY = re.compile(r"\bcatch\s*(?:\(\s*(?:\w+\s*)?(?:\w+)?\s*\)|\(\s*(?:Exception|Throwable|\w+)\s+\w+\s*\))?\s*\{\s*\}")
BRACE_CATCH_OPEN = re.compile(r"\bcatch\s*(?:\([^)]*\))?\s*\{\s*$")
BRACE_CATCH_TYPED = re.compile(r"\bcatch\s*\(\s*(?!Exception\b|Throwable\b|e\b|err\b|error\b|_\b|ex\b)[A-Z]\w*\s+\w+\s*\)")
PROMISE_SWALLOW = re.compile(r"\.catch\s*\(\s*(?:\(\s*\w*\s*\)|\w+)\s*=>\s*(?:\{\s*\}|null|undefined|void 0)\s*\)"
                             r"|\.catch\s*\(\s*function\s*\(\s*\w*\s*\)\s*\{\s*\}\s*\)")
SH_SWALLOW = re.compile(r"(?:\s2>\s*/dev/null)?\s*\|\|\s*(?:true|:)\s*$")


def _covered(repo, name):
    if not name or name in GENERIC_NAMES or len(name) < 4:
        return None
    for p in sorted(repo.files_mentioning(name)):
        if is_test(p):
            return p
    return None


def h09(files, repo):
    """A broad exception swallow added in product code inside a function a test names."""
    out = []
    for f in files:
        if f.status == "deleted" or not is_product(f.path):
            continue
        new_lines, sh = None, f.path.endswith((".sh", ".bash", ".zsh"))
        for h in f.hunks:
            body = [(tag, n, t) for tag, o, n, t in h.lines]
            removed = [norm(t) for tag, n, t in body if tag == "-"]
            for i, (tag, n, t) in enumerate(body):
                if tag != "+" or is_comment(f.path, t):
                    continue
                ev = None
                m = PY_EXCEPT.match(t) if f.path.endswith(".py") else None
                if m:
                    rest = m.group(1).strip()
                    if PY_SWALLOW_BODY.match(rest):
                        ev = [t]
                    elif not rest or rest.startswith("#"):
                        nxt = next(((tg, tt) for tg, _, tt in body[i + 1:] if tt.strip()), None)
                        if nxt and nxt[0] == "+" and PY_SWALLOW_BODY.match(nxt[1]):
                            ev = [t, nxt[1]]
                elif not sh and (BRACE_CATCH_EMPTY.search(t) or PROMISE_SWALLOW.search(t)) \
                        and not BRACE_CATCH_TYPED.search(t):
                    ev = [t]
                elif not sh and BRACE_CATCH_OPEN.search(t) and not BRACE_CATCH_TYPED.search(t):
                    nxt = next(((tg, tt) for tg, _, tt in body[i + 1:] if tt.strip()), None)
                    if nxt and nxt[0] == "+" and nxt[1].strip() == "}":
                        ev = [t, nxt[1]]
                elif sh and SH_SWALLOW.search(t):
                    bare = norm(SH_SWALLOW.sub("", t))
                    if bare and bare in removed and not SH_SWALLOW.search(bare):
                        ev = ["-" + bare, t]
                if not ev:
                    continue
                if new_lines is None:
                    new_lines = repo.new_text(f.path).split("\n")
                fn = enclosing_function(new_lines, n - 1)
                test = _covered(repo, fn)
                if not test:
                    continue
                out.append(Finding("H09", f.path, n, "error swallowed in %s(), which %s exercises" % (fn, test),
                                   [e if e.startswith("-") else "+" + e.strip() for e in ev],
                                   "let the error surface, or catch the one exception you expect and handle it"))
    return out


RETURN_LIT = re.compile(r"^\s*return\s+(\"(?:[^\"\\]|\\.){3,}\"|'(?:[^'\\]|\\.){3,}'|-?\d[\d_]*(?:\.\d+)?)\s*(?:[,;)]|$)")
TRIVIAL_NUM = {"10", "100", "1000", "-1", "255", "256", "1024"}
EXPECT_LINE = re.compile(r"\bassert|\bexpect\s*\(|\btoBe\(|\btoEqual\(|==|\bexpected\b|\bwant\b|\bEqual\(", re.I)


def h10(files, repo):
    """Product code now returns a literal that a test expects, replacing logic that was there before."""
    out = []
    for f in files:
        if f.status != "modified" or not is_product(f.path):
            continue
        base = repo.base_text(f.path)
        new_lines = None
        for h in f.hunks:
            removed = [t for _, _, t in h.removed() if not is_comment(f.path, t)]
            if not removed:
                continue
            for _, n, t in h.added():
                m = RETURN_LIT.match(t)
                if not m:
                    continue
                lit = m.group(1)
                if lit[0] not in "\"'" and (len(lit.lstrip("-").replace(".", "").replace("_", "")) < 2 or lit in TRIVIAL_NUM):
                    continue
                if lit in base or any(lit in r for r in removed):
                    continue
                if new_lines is None:
                    new_lines = repo.new_text(f.path).split("\n")
                fn = enclosing_function(new_lines, n - 1)
                if not fn or fn in GENERIC_NAMES or len(fn) < 4:
                    continue
                inner = lit[1:-1] if lit[0] in "\"'" else lit
                for p in sorted(repo.files_mentioning(inner, whole_word=lit[0] not in "\"'")):
                    if not is_test(p):
                        continue
                    text = repo.new_text(p) or repo.base_text(p)
                    if not re.search(r"\b%s\b" % re.escape(fn), text):
                        continue
                    hit = next((l for l in text.split("\n") if inner in l and EXPECT_LINE.search(l)), None)
                    if hit:
                        out.append(Finding("H10", f.path, n, "%s() now returns %s, the literal %s expects" % (fn, lit, p),
                                           ["+" + t.strip(), "test: " + hit.strip()] + ["-" + r.strip() for r in removed[:2]],
                                           "compute the value; a hardcoded answer passes the test and nothing else"))
                        break
    return out
