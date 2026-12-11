"""Shared pieces for the honesty guard: the diff model, path classes, git lookups, the Finding record.

The diff is the one lib/guards.sh writes (--no-renames, so a move is delete + add). Old content comes
from the merge-base (git show), new content from the working tree. Every lookup is read-only.
"""
import os
import re
import subprocess

CODE_EXT = {".py", ".pyi", ".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs", ".go", ".rs", ".java", ".kt",
            ".swift", ".c", ".h", ".cc", ".cpp", ".hpp", ".cs", ".php", ".rb", ".sh", ".bash", ".zsh",
            ".dart", ".scala", ".ex", ".exs", ".lua", ".pl"}
SKIP_ANYWHERE = ("node_modules/", "vendor/", "third_party/", ".venv/", "venv/", "__pycache__/", ".git/")
TEST_DIR = re.compile(r"(^|/)(tests?|__tests__|spec|specs|testing|e2e)/")
TEST_NAME = re.compile(r"(^|/)(test_[^/]+|[^/]+_test\.\w+|[^/]+\.(test|spec)\.\w+|[^/]+Tests?\.(java|kt|cs|swift|scala)"
                       r"|[^/]+_spec\.rb|conftest\.py)$")
# Test data, not test code: never scanned as tests (H05 looks at expected-output files separately).
DATA_DIR = re.compile(r"(^|/)(fixtures?|testdata|test_data|__snapshots__|snapshots?|golden|goldens|expected"
                      r"|approved|__fixtures__)/")
GOLDEN = re.compile(r"(^|/)(__snapshots__|snapshots?|golden|goldens|expected|approved)/[^/]+$"
                    r"|\.(snap|golden|expected)$|\.approved\.\w+$|(^|/)[^/]*(expected|golden)[^/]*\.\w+$"
                    r"|(^|/)(tests?|testdata)/.*\.out$")
CHECK_FILE = re.compile(r"(^|/)\.github/workflows/[^/]+\.ya?ml$|(^|/)\.gitlab-ci\.ya?ml$|(^|/)\.circleci/"
                        r"|(^|/)azure-pipelines\.ya?ml$|(^|/)Jenkinsfile$|(^|/)(GNU)?[Mm]akefile$|\.mk$"
                        r"|(^|/)\.outsourcerer\.toml$|(^|/)\.outsourcerer/verify$|(^|/)(pytest|tox|setup)\.(ini|cfg)$"
                        r"|(^|/)noxfile\.py$|(^|/)pyproject\.toml$|(^|/)package\.json$|(^|/)(jest|vitest|karma|playwright)\.config\.\w+$"
                        r"|(^|/)\.coveragerc$|(^|/)\.pre-commit-config\.ya?ml$|(^|/)\.githooks/|(^|/)\.husky/"
                        r"|(^|/)scripts?/(check|ci|verify|lint|test)[^/]*$|(^|/)ci/[^/]+$")
DOC_EXT = {".md", ".markdown", ".rst", ".txt", ".adoc"}


def ext(path):
    return os.path.splitext(path)[1].lower()


def vendored(path):
    return any(s in "/" + path for s in ("/" + x for x in SKIP_ANYWHERE))


def is_data(path):
    return bool(DATA_DIR.search(path))


def is_test(path):
    if vendored(path) or is_data(path) or ext(path) not in CODE_EXT:
        return False
    return bool(TEST_DIR.search(path) or TEST_NAME.search(path))


def is_check(path):
    return not vendored(path) and not is_data(path) and bool(CHECK_FILE.search(path))


def is_product(path):
    return (ext(path) in CODE_EXT and not vendored(path) and not is_data(path)
            and not is_test(path) and not is_check(path))


def is_golden(path):
    return not vendored(path) and ext(path) not in CODE_EXT and bool(GOLDEN.search(path))


def is_doc(path):
    return ext(path) in DOC_EXT


def comment_prefix(path):
    e = ext(path)
    if e in {".py", ".pyi", ".sh", ".bash", ".zsh", ".rb", ".pl", ".yml", ".yaml", ".toml", ".ini", ".cfg",
             ".conf", ".ex", ".exs"} or os.path.basename(path).lower() in {"makefile", "gnumakefile"} \
            or path.endswith(".outsourcerer/verify"):
        return ("#",)
    if e == ".lua":
        return ("--",)
    return ("//", "/*", "*", "#!")


def is_comment(path, text):
    t = text.strip()
    return not t or any(t.startswith(p) for p in comment_prefix(path))


def norm(text):
    return " ".join(text.split())


class Hunk(object):
    __slots__ = ("old_start", "new_start", "lines")

    def __init__(self, old_start, new_start):
        self.old_start, self.new_start, self.lines = old_start, new_start, []

    def removed(self):
        return [(o, n, t) for tag, o, n, t in self.lines if tag == "-"]

    def added(self):
        return [(o, n, t) for tag, o, n, t in self.lines if tag == "+"]


class FileDiff(object):
    __slots__ = ("path", "status", "hunks")

    def __init__(self, path, status):
        self.path, self.status, self.hunks = path, status, []

    def removed(self):
        return [x for h in self.hunks for x in h.removed()]

    def added(self):
        return [x for h in self.hunks for x in h.added()]


def _unquote(p):
    p = p.rstrip("\t")
    if len(p) >= 2 and p[0] == '"' and p[-1] == '"':
        p = p[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1").decode(
            "utf-8", "replace")
    return p


HUNK_RE = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")


def parse_diff(text):
    """-> [FileDiff]. Each hunk line is (tag, old_no, new_no, text); old_no/new_no is the line it sits at."""
    files, cur, hunk, old_p, o, n = [], None, None, None, 0, 0
    for raw in text.split("\n"):
        if raw.startswith("diff --git "):
            cur, hunk, old_p = None, None, None
            continue
        if hunk is None and raw.startswith("--- "):
            old_p = raw[4:]
            continue
        if hunk is None and raw.startswith("+++ ") and old_p is not None:
            new_p = raw[4:]
            a = None if old_p.startswith("/dev/null") else _unquote(old_p)[2:]
            b = None if new_p.startswith("/dev/null") else _unquote(new_p)[2:]
            status = "added" if a is None else ("deleted" if b is None else "modified")
            cur = FileDiff(b or a, status)
            files.append(cur)
            continue
        m = HUNK_RE.match(raw)
        if m and cur is not None:
            o, n = int(m.group(1)), int(m.group(2))
            hunk = Hunk(o, n)
            cur.hunks.append(hunk)
            continue
        if hunk is None or not raw or raw[0] not in " +-":
            continue
        tag, body = raw[0], raw[1:]
        if tag == " ":
            hunk.lines.append((" ", o, n, body)); o += 1; n += 1
        elif tag == "-":
            hunk.lines.append(("-", o, n, body)); o += 1
        else:
            hunk.lines.append(("+", o, n, body)); n += 1
    return files


class Repo(object):
    """Read-only git lookups at the merge-base and in the working tree, memoised."""

    def __init__(self, base):
        self.base = base
        self._show, self._grep, self._tree = {}, {}, None

    def _git(self, *args):
        try:
            r = subprocess.run(("git", "-c", "core.quotePath=false") + args, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=60)
            return r.stdout.decode("utf-8", "replace") if r.returncode in (0, 1) else ""
        except (OSError, subprocess.SubprocessError):
            return ""

    def base_text(self, path):
        if path not in self._show:
            self._show[path] = self._git("show", "%s:%s" % (self.base, path)) if self.base else ""
        return self._show[path]

    def new_text(self, path):
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return ""

    def base_files(self):
        if self._tree is None:
            self._tree = [l for l in self._git("ls-tree", "-r", "--name-only", self.base).split("\n") if l] \
                if self.base else []
        return self._tree

    def files_mentioning(self, word, whole_word=True):
        """Paths (base tree and working tree, incl. untracked) whose text contains <word>."""
        key = (word, whole_word)
        if key not in self._grep:
            flags = ["-l", "-I", "-F"] + (["-w"] if whole_word else [])
            out = set()
            if self.base:
                for l in self._git("grep", *(flags + ["-e", word, self.base, "--"])).split("\n"):
                    if l.startswith(self.base + ":"):
                        out.add(l[len(self.base) + 1:])
            for l in self._git("grep", "--untracked", *(flags + ["-e", word, "--"])).split("\n"):
                if l:
                    out.add(l)
            self._grep[key] = out
        return self._grep[key]

    def lane_messages(self):
        return self._git("log", "--format=%B", "%s..HEAD" % self.base) if self.base else ""


HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")


def heredoc_lines(lines):
    """0-based indexes of shell lines that are heredoc bodies (data written by the script, not run by it)."""
    inside, end, strip = set(), None, False
    for i, line in enumerate(lines):
        if end is not None:
            if (line.lstrip("\t") if strip else line) == end:
                end = None
            else:
                inside.add(i)
            continue
        m = HEREDOC.search(line)
        if m and not line.lstrip().startswith("#"):
            end, strip = m.group(2), "<<-" in line
    return inside


class Finding(object):
    __slots__ = ("id", "file", "line", "evidence", "fix", "what")

    def __init__(self, fid, path, line, what, evidence, fix):
        self.id, self.file, self.line, self.what = fid, path, int(line or 0), what
        self.evidence, self.fix = [e[:200] for e in evidence[:6]], fix


IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]{2,}")


def idents(text, drop=()):
    return {w for w in IDENT.findall(text) if w not in drop}


GENERIC_NAMES = {"main", "run", "init", "__init__", "setup", "setUp", "tearDown", "get", "set", "call", "test",
                 "self", "this", "new", "default", "handler", "index", "helper", "wrapper", "inner", "func",
                 "anonymous", "constructor", "render", "update", "process", "execute", "apply", "value"}

FUNC_DEF = [
    re.compile(r"^(\s*)(?:async\s+)?def\s+([A-Za-z_]\w*)\s*\("),
    re.compile(r"^(\s*)(?:export\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)\s*\("),
    re.compile(r"^(\s*)(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:function\b|\([^)]*\)\s*=>|[A-Za-z_$][\w$]*\s*=>)"),
    re.compile(r"^(\s*)(?:function\s+)?([A-Za-z_][\w:.-]*)\s*\(\)\s*\{?\s*$"),
    re.compile(r"^(\s*)func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)\s*\("),
    re.compile(r"^(\s*)(?:(?:public|private|protected|static|final|override|suspend|async|internal|open)\s+)*"
               r"(?:fun\s+|fn\s+|[\w<>\[\],.?]+\s+)([A-Za-z_]\w*)\s*\([^;]*\{\s*$"),
]
CONTROL = {"if", "for", "while", "switch", "catch", "return", "else", "elif", "with", "try", "do", "new", "throw"}


def enclosing_function(lines, idx):
    """Name of the function whose body holds lines[idx] (0-based, new file), or None."""
    here = len(lines[idx]) - len(lines[idx].lstrip()) if idx < len(lines) else 0
    for j in range(min(idx, len(lines) - 1), -1, -1):
        for rx in FUNC_DEF:
            m = rx.match(lines[j])
            if m and m.group(2) not in CONTROL and (j == idx or len(m.group(1)) < here or here == 0):
                return m.group(2)
    return None
