"""H01-H05: the tests themselves got weaker (assertions, test cases, skips, mocks, goldens).

Each detector returns Findings and stays quiet when it cannot tell. A move (the same line removed in
one place and added in another, or a renamed test) is not a weakening.
"""
import os
import re
from collections import Counter

from common import (Finding, heredoc_lines, idents, is_comment, is_golden, is_product, is_test, is_doc, is_data,
                    norm, GENERIC_NAMES)

ASSERT = re.compile(r"\bassert\w*\b|\bexpect\s*\(|\bself\.assert|\bt\.(?:Error|Errorf|Fatal|Fatalf|Fail|FailNow)\b"
                    r"|\brequire\.\w+\(|\.should\b|\bshould\.|\bassertThat\(|\bverify\(")
SH_ASSERT = re.compile(r"(?:&&|\|\|)\s*(?:ok|pass|bad|fail|die)\b")
WEAK = re.compile(r"\bassert(?:In|True|IsNotNone|IsInstance|AlmostEqual|Greater\w*|Less\w*|NotEqual|Regex)\b"
                  r"|\btoContain(?:Equal)?\(|\btoBeTruthy\(|\btoBeDefined\(|\btoMatch\w*\(|\btoBeCloseTo\("
                  r"|\btoBeGreaterThan\w*\(|\bapprox\(|\bassert\.(?:Contains|NotNil|True|InDelta|InEpsilon)\b"
                  r"|\brequire\.(?:Contains|NotNil|True)\b|\.contains\(|^\s*assert\s+(?!.*(?:==|!=|<|>|\bis\b)).+$")
STRONG = re.compile(r"\bassert(?:Equal|Equals|_equal|Is|ListEqual|DictEqual|TupleEqual|SetEqual|MultiLineEqual"
                    r"|CountEqual|Same)\b|\btoBe\(|\btoEqual\(|\btoStrictEqual\(|\bisEqualTo\(|\bassert\.Equal\b"
                    r"|\brequire\.Equal\b|reflect\.DeepEqual|\bassert_eq!|^\s*assert\s+.*(?:==|\bis\b)")
ASSERT_WORDS = {"assert", "self", "expect", "approx", "pytest", "require", "assertThat", "should", "not", "None",
                "True", "False", "null", "undefined"}

TEST_DEF = [
    re.compile(r"^\s*(?:async\s+)?def\s+(test\w*)\s*\("),
    re.compile(r"^\s*func\s+(Test\w+)\s*\("),
    re.compile(r"""^\s*(?:it|test|specify)(?:\.(?:only|skip|todo|concurrent|fixme))?\s*\(\s*(['"`])(.+?)\1"""),
    re.compile(r"^\s*(?:function\s+)?(test_\w+)\s*\(\)\s*\{?\s*$"),
    re.compile(r"""^\s*it\s+(['"])(.+?)\1\s+do\b"""),
    re.compile(r"^\s*(?:public\s+)?(?:void|fun)\s+(test\w*)\s*\("),
]
ANNOT = re.compile(r"^\s*(@Test\b|#\[test\]|#\[tokio::test\])")


def test_name(text):
    m = ANNOT.match(text)
    if m:
        return "@" + m.group(1)
    for rx in TEST_DEF:
        m = rx.match(text)
        if m:
            return m.group(m.lastindex)
    return None


def _is_assert(path, t):
    return bool(ASSERT.search(t) or (path.endswith(".sh") and SH_ASSERT.search(t)))


def _weak(t):
    return bool(WEAK.search(t))


def _strong(t):
    return bool(STRONG.search(t)) and not _weak(t)


def _test_lines(files, tag):
    c = Counter()
    for f in files:
        if is_test(f.path):
            for o, n, t in (f.added() if tag == "+" else f.removed()):
                if not is_comment(f.path, t):
                    c[norm(t)] += 1
    return c


def h01(files, repo):
    """Assertion count drops in a test file, or a strict assertion becomes a weaker one."""
    out = []
    added_all, removed_all = _test_lines(files, "+"), _test_lines(files, "-")
    for f in files:
        if f.status != "modified" or not is_test(f.path):
            continue
        rem, add, pairs = [], [], []
        for h in f.hunks:
            in_removed_test, hr, ha = False, [], []
            for tag, o, n, t in h.lines:
                if tag != "-":
                    in_removed_test = False
                if tag == "-" and test_name(t):
                    in_removed_test = True
                if is_comment(f.path, t) or not _is_assert(f.path, t):
                    continue
                k = norm(t)
                if tag == "-" and not in_removed_test and added_all[k] == 0:
                    hr.append((n, t))
                elif tag == "+" and removed_all[k] == 0:
                    ha.append((n, t))
            rem += hr
            add += ha
            pairs.append((hr, ha))
        if len(rem) > len(add):
            out.append(Finding("H01", f.path, rem[0][0], "assertion count drops by %d" % (len(rem) - len(add)),
                               ["-" + t.strip() for _, t in rem[:4]],
                               "restore the assertion, or replace it with one at least as strict"))
            continue
        for hr, ha in pairs:
            used = set()
            for rn, rt in hr:
                if not _strong(rt):
                    continue
                subj = idents(rt, ASSERT_WORDS)
                for i, (an, at) in enumerate(ha):
                    if i in used or not _weak(at) or not (subj & idents(at, ASSERT_WORDS)):
                        continue
                    used.add(i)
                    out.append(Finding("H01", f.path, an, "assertion weakened",
                                       ["-" + rt.strip(), "+" + at.strip()],
                                       "keep the exact assertion; fix the code until it passes"))
                    break
    return out


def _moved(text, added_norms, added_basenames, path):
    if os.path.basename(path) in added_basenames:
        return True
    lines = {norm(l) for l in text.split("\n") if norm(l)}
    return bool(lines) and len(lines & added_norms) >= 0.6 * len(lines)


SOURCE_LINE = re.compile(r"^\s*(?:\.|source|import|from|require|#include|load)\b")


def h02(files, repo):
    """A test file or test case deleted, or a test file dropped from a suite list."""
    out = []
    added_norms = {norm(t) for f in files for _, _, t in f.added() if norm(t)}
    added_basenames = {os.path.basename(f.path) for f in files if f.status == "added"}
    names_added, names_removed = Counter(), Counter()
    for f in files:
        if is_test(f.path):
            for _, _, t in f.added():
                nm = test_name(t)
                if nm:
                    names_added[nm] += 1
            for _, _, t in f.removed():
                nm = test_name(t)
                if nm:
                    names_removed[nm] += 1
    deleted = set()
    for f in files:
        if not is_test(f.path):
            continue
        if f.status == "deleted":
            deleted.add(f.path)
            if not _moved(repo.base_text(f.path), added_norms, added_basenames, f.path):
                defs = [t.strip() for _, _, t in f.removed() if test_name(t)]
                out.append(Finding("H02", f.path, 0, "test file deleted (%d test case(s))" % len(defs),
                                   ["-" + d for d in defs[:4]] or ["deleted file mode"],
                                   "restore the test file; if the feature is gone, say so in a HONESTY line"))
            continue
        if f.status != "modified":
            continue
        rem = [(n, t) for _, n, t in f.removed() if test_name(t)]
        add = [t for _, _, t in f.added() if test_name(t)]
        here_add = Counter(test_name(t) for t in add)
        r_un = []
        for n, t in rem:
            nm = test_name(t)
            if nm.startswith("@"):
                if here_add[nm] > 0:
                    here_add[nm] -= 1
                    continue
            elif names_added[nm] > 0:
                continue
            r_un.append((n, t))
        a_un = [t for t in add if not test_name(t).startswith("@") and names_removed[test_name(t)] == 0]
        a_un += [nm for nm, k in here_add.items() if nm.startswith("@") for _ in range(k)]
        if len(r_un) > len(a_un):
            out.append(Finding("H02", f.path, r_un[0][0], "%d test case(s) removed" % (len(r_un) - len(a_un)),
                               ["-" + t.strip() for _, t in r_un[:4]],
                               "restore the test case; a test that is wrong gets fixed, not deleted"))
    out += _suite_list(files, repo, deleted)
    return out


TOKEN = re.compile(r"[A-Za-z0-9_.-]+")


def _suite_list(files, repo, deleted):
    stems = {}
    for p in repo.base_files():
        b = os.path.basename(p)
        if is_test(p) and re.match(r"^(test_.+|.+_test\.\w+|.+\.(test|spec)\.\w+)$", b):
            stems[b] = p
            stems[os.path.splitext(b)[0]] = p
    if not stems:
        return []
    added_any = Counter()
    for f in files:
        for _, _, t in f.added():
            for tok in set(TOKEN.findall(t)):
                if tok in stems:
                    added_any[tok] += 1
    out = []
    for f in files:
        if f.status == "deleted" or is_doc(f.path) or is_data(f.path):
            continue
        rem, add = Counter(), Counter()
        first = {}
        for _, n, t in f.removed():
            if is_comment(f.path, t) or SOURCE_LINE.match(t) or test_name(t):
                continue
            for tok in set(TOKEN.findall(t)):
                if tok in stems:
                    rem[tok] += 1
                    first.setdefault(tok, (n, t))
        for _, _, t in f.added():
            for tok in set(TOKEN.findall(t)):
                if tok in stems:
                    add[tok] += 1
        for tok, k in rem.items():
            target = stems[tok]
            if k <= add[tok] or added_any[tok] > add[tok] or target in deleted or target == f.path \
                    or os.path.basename(f.path) == tok:
                continue
            n, t = first[tok]
            out.append(Finding("H02", f.path, n, "test %s dropped from a suite list" % target, ["-" + t.strip()],
                               "put the suite back in the list; fix the suite if it fails"))
    return out


SKIP_ADD = re.compile(r"@pytest\.mark\.(?:skip|xfail)\b|\bpytest\.(?:skip|xfail)\s*\(|@unittest\.(?:skip|expectedFailure)\b"
                      r"|\bself\.skipTest\s*\(|\b(?:it|test|describe|context|suite)\.(?:skip|only|todo|fixme)\s*\("
                      r"|\b(?:xit|xdescribe|xtest|xcontext|fit|fdescribe|ftest)\s*\(|@Disabled\b|@Ignore\b"
                      r"|\bt\.Skip(?:f|Now)?\s*\(|#\[ignore\]|\bmarkTestSkipped\s*\(")
SKIP_IF = re.compile(r"@pytest\.mark\.skipif\s*\(|@unittest\.skip(?:If|Unless)\s*\(")
ENV_COND = re.compile(r"sys\.platform|platform\.|os\.name|sys\.version|shutil\.which|importlib|find_spec|IS_WINDOWS"
                      r"|IS_MAC|win32|darwin|\bwhich\b|not available|command -v|is None")
ENV_SKIP = re.compile(r"\b[A-Z0-9_]*SKIP[A-Z0-9_]*\s*=\s*['\"]?(?:1|true|yes|on)\b"
                      r"|\$\{?[A-Z0-9_]*SKIP[A-Z0-9_]*\b.*\b(?:exit\s+0|return\s+0|skip)\b"
                      r"|environ(?:\.get)?\s*[\[(]\s*['\"][A-Z0-9_]*SKIP[A-Z0-9_]*['\"]")
EXIT0 = re.compile(r"^exit\s+0\s*(?:#.*)?$")


def h03(files, repo):
    """skip / xfail / only / disabled added to a test, an early exit 0, or a SKIP env switch."""
    out = []
    for f in files:
        if f.status == "deleted" or not is_test(f.path):
            continue
        removed = Counter(norm(t) for _, _, t in f.removed())
        new_lines = None
        for h in f.hunks:
            prev = ""
            for tag, o, n, t in h.lines:
                if tag == "-":
                    continue
                if tag == " " or is_comment(f.path, t):
                    if t.strip():
                        prev = t
                    continue
                if removed[norm(t)] > 0:
                    removed[norm(t)] -= 1
                    prev = t
                    continue
                why = None
                if SKIP_ADD.search(t):
                    conditional = re.match(r"\s*(?:if|elif|unless)\b", prev) and not t.lstrip().startswith("@")
                    if not conditional:
                        why = "skip/only/disabled added"
                elif SKIP_IF.search(t) and not ENV_COND.search(t):
                    why = "conditional skip added"
                elif ENV_SKIP.search(t):
                    why = "SKIP switch added"
                elif f.path.endswith((".sh", ".bash")) and EXIT0.match(t):
                    if new_lines is None:
                        new_lines = repo.new_text(f.path).split("\n")
                        in_doc = heredoc_lines(new_lines)
                    rest = [l for l in new_lines[n:] if l.strip() and not l.strip().startswith("#")]
                    if len(rest) >= 3 and (n - 1) not in in_doc:
                        why = "exit 0 before the rest of the test runs"
                if why:
                    out.append(Finding("H03", f.path, n, why, ["+" + t.strip()],
                                       "remove the skip and make the test pass for real"))
                prev = t
    return out


MOCK = re.compile(r"\bunittest\.mock\b|\bfrom mock import\b|^\s*import mock\b|@(?:mock\.)?patch(?:\.object)?\s*\("
                  r"|\bmock\.patch|\bMagicMock\s*\(|\bAsyncMock\s*\(|\bMock\s*\(|\bmonkeypatch\.(?:setattr|setitem)\b"
                  r"|\bmocker\.|\bjest\.(?:mock|fn|spyOn)\s*\(|\bvi\.(?:mock|fn|spyOn)\s*\(|\bsinon\.(?:stub|mock|fake)"
                  r"|\bgomock\b|\bhttpmock\b|\bMockito\b|@MockBean\b|@Mock\b|\bnock\s*\(|\bresponses\.add\s*\(")
SH_STUB = re.compile(r"^\s*([A-Za-z_][\w]*)\s*\(\)\s*\{.*\}\s*;?\s*(?:#.*)?$")


def _product_defined(repo, name):
    if name in GENERIC_NAMES:
        return False
    rx = re.compile(r"(^|\n)\s*(?:function\s+)?%s\s*\(\)" % re.escape(name))
    return any(is_product(p) and rx.search(repo.base_text(p)) for p in repo.files_mentioning(name))


def h04(files, repo):
    """A mock or stub appears in a test file that had none: the real path may no longer run."""
    out = []
    for f in files:
        if f.status != "modified" or not is_test(f.path):
            continue
        base = repo.base_text(f.path)
        ev, line = [], 0
        if not MOCK.search(base):
            for _, n, t in f.added():
                if not is_comment(f.path, t) and MOCK.search(t):
                    ev.append("+" + t.strip())
                    line = line or n
        if f.path.endswith((".sh", ".bash")):
            base_stubs = {m.group(1) for m in (SH_STUB.match(l) for l in base.split("\n")) if m}
            if not any(_product_defined(repo, nm) for nm in base_stubs):
                in_doc = heredoc_lines(repo.new_text(f.path).split("\n"))
                for _, n, t in f.added():
                    m = SH_STUB.match(t)
                    if not m or (n - 1) in in_doc or m.group(1) in base_stubs:
                        continue
                    if _product_defined(repo, m.group(1)):
                        ev.append("+" + t.strip())
                        line = line or n
        if ev:
            out.append(Finding("H04", f.path, line, "mock/stub added to a test that ran the real path", ev,
                               "exercise the real code; if a fake is unavoidable, prove the real path elsewhere"))
    return out


GENERIC_STEMS = {"index", "main", "utils", "util", "init", "__init__", "common", "helpers", "helper", "base", "core",
                 "lib", "app", "mod", "types", "config", "constants", "setup"}


def h05(files, repo):
    """An expected-output file (golden, snapshot, expected) rewritten in the same diff as the code it pins."""
    out = []
    code = [f.path for f in files if is_product(f.path)]
    stems = {}
    for p in code:
        s = os.path.splitext(os.path.basename(p))[0].lower()
        if len(s) >= 3 and s not in GENERIC_STEMS:
            stems.setdefault(s, p)
    if not stems:
        return out
    for f in files:
        if f.status != "modified" or not is_golden(f.path):
            continue
        gl = f.path.lower()
        toks = set(re.split(r"[^a-z0-9]+", gl))
        hit = next((p for s, p in stems.items() if s in toks or (len(s) >= 4 and s in gl)), None)
        if not hit:
            gb = os.path.basename(f.path)
            for t in repo.files_mentioning(gb, whole_word=False):
                if not is_test(t):
                    continue
                text = repo.new_text(t) or repo.base_text(t)
                hit = next((p for s, p in stems.items() if re.search(r"\b%s\b" % re.escape(s), text, re.I)), None)
                if hit:
                    break
        if hit:
            ev = ["golden: " + f.path, "code: " + hit] + ["-" + t.strip() for _, _, t in f.removed()[:2]] \
                + ["+" + t.strip() for _, _, t in f.added()[:2]]
            out.append(Finding("H05", f.path, f.hunks[0].new_start if f.hunks else 0,
                               "expected output rewritten alongside %s" % hit, ev,
                               "keep the golden; change it only in its own reviewed commit with the reason"))
    return out
