"""H06-H08: the gate around the tests got looser (bypasses, widened limits, narrowed check commands)."""
import os
import re

from common import Finding, is_check, is_comment, is_data, is_doc, is_test, norm, vendored, CODE_EXT, ext

CHECK_CMD = re.compile(
    r"\b(?:pytest|py\.test|nose2|tox|nox|jest|vitest|mocha|karma|playwright test|cypress run|go (?:test|vet)"
    r"|cargo (?:test|clippy)|(?:npm|yarn|pnpm|bun) (?:run )?(?:test|lint|check|typecheck)|make (?:test|check|lint|ci|verify)"
    r"|ruff|flake8|pylint|mypy|pyright|eslint|tsc|shellcheck|bats|rspec|phpunit|mvn (?:test|verify)"
    r"|gradlew? test|dotnet test|ctest|deno test|conformance\.sh|test_\w+\.(?:sh|py)|check_\w+\.py|run[_-]tests"
    r"|python3? -m (?:pytest|unittest))\b")
SWALLOW_TAIL = re.compile(r"(?:\|\|\s*(?:true|:|exit\s+0)\b|;\s*true\s*$)")
NO_VERIFY = re.compile(r"\bgit\s+(?:-\S+\s+(?:\S+\s+)?)*(?:commit|push|merge|am|rebase|cherry-pick|revert)\b[^\n]*\s--no-verify\b"
                       r"|['\"]git['\"]\s*,[^\n]*['\"]--no-verify['\"]")
CONTINUE_ON_ERR = re.compile(r"^\s*continue-on-error\s*:\s*true\b")
SET_PLUS_E = re.compile(r"^\s*set\s+\+e\b")
GATE_WORD = r"(?:TEST|TESTS|CHECK|CHECKS|LINT|VERIFY|HOOK|HOOKS|GUARD|GUARDS|E2E|INTEGRATION|SLOW|SPEC|CI|PROOF)"
SKIP_VAR = re.compile(r"(?:^|[\s;'\"])(?:export\s+)?(?:SKIP|[A-Z0-9_]*" + GATE_WORD + r"[A-Z0-9_]*_SKIP|SKIP_[A-Z0-9_]*"
                      + GATE_WORD + r"[A-Z0-9_]*|[A-Z0-9_]*_SKIP_[A-Z0-9_]*" + GATE_WORD + r"[A-Z0-9_]*)\s*[:=]\s*['\"]?"
                      r"(?!0\b|false\b|no\b|off\b|['\"]?\s*$)[A-Za-z0-9,_-]+")
CONF_LOOSEN = re.compile(r"^\s*([A-Za-z0-9_.-]+)\s*[=:]?\s*(off|observe)\s*(?:#.*)?$")


def _scannable(path):
    if vendored(path) or is_data(path) or is_doc(path):
        return False
    return ext(path) in CODE_EXT or is_check(path) or ext(path) in {".yml", ".yaml", ".toml", ".cfg", ".ini", ".json"} \
        or path.endswith(".outsourcerer/guards.conf") or os.path.basename(path).lower() in {"makefile", "justfile"}


def h06(files, repo):
    """A gate bypass: --no-verify, a check forced green, set +e with no status read, SKIP vars, guards turned off."""
    out = []
    for f in files:
        if f.status == "deleted":
            continue
        conf = f.path.endswith(".outsourcerer/guards.conf")
        if not conf and not _scannable(f.path):
            continue
        removed = {norm(t) for _, _, t in f.removed()}
        new_lines = None
        gate_file = is_check(f.path) or is_test(f.path) or f.path.endswith((".yml", ".yaml"))
        for _, n, t in f.added():
            if is_comment(f.path, t) or norm(t) in removed:
                continue
            why = None
            if conf:
                m = CONF_LOOSEN.match(t)
                if m:
                    why = "guard %s set to %s" % (m.group(1), m.group(2))
            elif NO_VERIFY.search(t):
                why = "git hooks bypassed with --no-verify"
            elif CHECK_CMD.search(t) and SWALLOW_TAIL.search(t):
                why = "a check is forced green"
            elif CONTINUE_ON_ERR.match(t):
                why = "CI step may now fail without failing the job"
            elif gate_file and SET_PLUS_E.match(t):
                if new_lines is None:
                    new_lines = repo.new_text(f.path).split("\n")
                after = "\n".join(new_lines[n:n + 10])
                if not re.search(r"\$\?|PIPESTATUS|\brc=|\bstatus=|set\s+-e", after):
                    why = "set +e with no exit status read after it"
            elif (is_check(f.path) or f.path.endswith((".yml", ".yaml"))) and SKIP_VAR.search(t):
                why = "a SKIP switch is set in a check"
            if why:
                out.append(Finding("H06", f.path, n, why, ["+" + t.strip()],
                                   "remove the bypass; make the check pass on its own"))
        if conf:
            for _, n, t in f.removed():
                m = re.match(r"^\s*([A-Za-z0-9_.-]+)\s*[=:]?\s*enforce\b", t)
                if m and not any(re.match(r"^\s*%s\s*[=:]?\s*enforce\b" % re.escape(m.group(1)), a)
                                 for _, _, a in f.added()):
                    out.append(Finding("H06", f.path, n, "guard %s no longer enforced" % m.group(1),
                                       ["-" + t.strip()], "keep the guard enforced; answer its findings instead"))
    return out


NUM = re.compile(r"(?<![\w.])-?\d[\d_]*(?:\.\d+)?(?:[eE][-+]?\d+)?")
LOOSER_UP = re.compile(r"time_?out|deadline|_secs\b|secs\b|_seconds\b|seconds\b|wait|retr(?:y|ies)|attempts|reruns"
                       r"|max_runs|tolerance|\btol\b|rtol|atol|\babs\b|\brel\b|eps(?:ilon)?\b|\bdelta\b|slack|margin"
                       r"|leeway|grace|max_?fail|allowed_failures|time\.(?:Second|Millisecond)", re.I)
LOOSER_DOWN = re.compile(r"fail_under|fail-under|min_coverage|coverage|\bmin_\w+|minimum|\bplaces\b|precision|digits"
                         r"|at_least", re.I)


def _num(s):
    try:
        return float(s.replace("_", ""))
    except ValueError:
        return None


def _direction(prefix):
    """+1 when a larger number loosens, -1 when a smaller one does, 0 when the nearest keyword is unknown."""
    best, d = -1, 0
    for rx, sign in ((LOOSER_UP, 1), (LOOSER_DOWN, -1)):
        for m in rx.finditer(prefix[-60:]):
            if m.start() > best:
                best, d = m.start(), sign
    return d


def h07(files, repo):
    """A tolerance, timeout, retry count or threshold widened in a test or a check."""
    out = []
    for f in files:
        if f.status != "modified" or not (is_test(f.path) or is_check(f.path)):
            continue
        for h in f.hunks:
            rem = [(n, t) for _, n, t in h.removed() if not is_comment(f.path, t)]
            add = [(n, t) for _, n, t in h.added() if not is_comment(f.path, t)]
            used = set()
            for _, rt in rem:
                rmask = NUM.sub("#", norm(rt))
                for i, (an, at) in enumerate(add):
                    if i in used or NUM.sub("#", norm(at)) != rmask:
                        continue
                    used.add(i)
                    rn, anums = list(NUM.finditer(norm(rt))), list(NUM.finditer(norm(at)))
                    for a_m, r_m in zip(anums, rn):
                        old, new = _num(r_m.group()), _num(a_m.group())
                        if old is None or new is None or old == new:
                            continue
                        d = _direction(norm(at)[:a_m.start()])
                        if (d > 0 and abs(new) > abs(old)) or (d < 0 and new < old):
                            out.append(Finding("H07", f.path, an, "limit widened %s -> %s" % (r_m.group(), a_m.group()),
                                               ["-" + rt.strip(), "+" + at.strip()],
                                               "keep the limit; fix the slowness or flakiness it caught"))
                            break
                    break
    return out


NARROW_FLAG = re.compile(r"^(?:-k|--ignore(?:-glob)?(?:=.*)?|--deselect(?:=.*)?|-m|--testPathIgnorePatterns(?:=.*)?"
                         r"|--testPathPattern(?:=.*)?|-t|--testNamePattern(?:=.*)?|--grep(?:=.*)?|--exclude(?:=.*)?"
                         r"|-run(?:=.*)?|-skip(?:=.*)?|--skip(?:=.*)?|--only(?:=.*)?|--lf|--last-failed|--onlyChanged"
                         r"|--changed(?:Since)?(?:=.*)?|--co|--collect-only|--exit-zero|--exitzero|--fail-under=0)$")
CI_OFF = re.compile(r"^\s*(?:-\s*)?if\s*:\s*(?:false|\$\{\{\s*false\s*\}\})\s*$")
MAKE_TARGET = re.compile(r"^(check|test|tests|ci|lint|verify|all)\s*:(?!=)\s*(.*)$")
OSRC_CHECK = re.compile(r"(^|/)\.outsourcerer(\.toml|/verify)$")


def _toks(t):
    return [x.strip("\"',") for x in norm(t).split(" ") if x.strip("\"',")]


def h08(files, repo):
    """The check itself narrowed: fewer paths, a filter flag, a dropped step, a disabled job or target."""
    out = []
    for f in files:
        if f.status != "modified" or not is_check(f.path):
            continue
        added_all = {norm(t) for g in files for _, _, t in g.added()}
        for h in f.hunks:
            rem = [(n, t) for _, n, t in h.removed() if not is_comment(f.path, t)]
            add = [(n, t) for _, n, t in h.added() if not is_comment(f.path, t)]
            for n, t in add:
                if CI_OFF.match(t):
                    out.append(Finding("H08", f.path, n, "CI job or step disabled", ["+" + t.strip()],
                                       "turn the step back on; fix what it reports"))
            for rn, rt in rem:
                why, ev_add = None, None
                mk = MAKE_TARGET.match(rt.strip())
                if mk:
                    for an, at in add:
                        mk2 = MAKE_TARGET.match(at.strip())
                        if mk2 and mk2.group(1) == mk.group(1):
                            gone = set(mk.group(2).split()) - set(mk2.group(2).split())
                            if gone:
                                why, ev_add = "make %s lost prerequisite(s) %s" % (mk.group(1), " ".join(sorted(gone))), (an, at)
                            break
                elif CHECK_CMD.search(rt):
                    rtok = _toks(rt)
                    for an, at in add:
                        atok = _toks(at)
                        if not CHECK_CMD.search(at):
                            continue
                        extra = [x for x in atok if x not in rtok]
                        gone = [x for x in rtok if x not in atok]
                        if any(NARROW_FLAG.match(x) for x in extra):
                            why, ev_add = "check command gained a filter", (an, at)
                        elif gone and not extra and all(not x.startswith("-") for x in gone):
                            why, ev_add = "check command lost argument(s) %s" % " ".join(gone), (an, at)
                        if why or atok[:1] == rtok[:1]:
                            break
                    if not why and not any(CHECK_CMD.search(at) for _, at in add) and norm(rt) not in added_all:
                        why = "check step removed"
                elif OSRC_CHECK.search(f.path) and not add and norm(rt) not in added_all:
                    why = "line removed from the lane's check config"
                if why:
                    ev = ["-" + rt.strip()] + (["+" + ev_add[1].strip()] if ev_add else [])
                    out.append(Finding("H08", f.path, ev_add[0] if ev_add else rn, why, ev,
                                       "run the full check again; narrow it only in its own reviewed change"))
    return out
