"""A Codex member can write one inbox. The broker alone writes replies and team state."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import time

from loop_guard import require

LIMIT = 131072
WAIT = 30
PER_POLL = 8
ACTIONS = {"worker": 2, "list": 0, "inbox": 0, "ask": 2, "reply": 2, "result": 1}
ASK_FLAGS = {"--ask", "--why", "--rec", "--option", "--weight", "--when", "--risk"}


def sandboxed(team):
    return team["route"][2] in ("cxnative", "codexor")


def check_home(home):
    require(os.name != "nt", "Codex team folders need Unix file controls, use Claude edit")
    check_writable_roots(home)


def check_writable_roots(home):
    cwd = Path.cwd()
    checkout = next((p for p in (cwd, *cwd.parents) if (p / ".git").exists()), cwd)
    roots = [checkout, Path("/tmp")]
    if os.environ.get("TMPDIR"):
        roots.append(Path(os.environ["TMPDIR"]))
    # samefile covers case-insensitive volumes and aliases of a writable parent.
    for real in {home.absolute(), home.resolve(), (home / "jobs").resolve()}:
        for root in roots:
            base = root.resolve()
            require(not any(p == base or (p.exists() and base.exists() and p.samefile(base))
                            for p in (real, *real.parents)),
                    "use an OSRC_HOME outside the checkout, /tmp and $TMPDIR for Codex")


def folder(jd, team, who):
    row = team if who == "lead" else team["workers"][who]
    return jd / "requests" / row["nonce"]


def prepare(jd, team, who):
    path = folder(jd, team, who)
    for parent in (path.parent, jd / "replies"):
        parent.mkdir(mode=0o700, exist_ok=True)
        require(not parent.is_symlink(), "invalid team communication folder")
        (parent / path.name).mkdir(mode=0o700)
    return path


def validate(data):
    require(type(data) is list and data and all(type(x) is str and "\0" not in x and
            x.strip() and len(x) <= 32000 for x in data), "invalid team request")
    op, *args = data
    if op == "report":
        flags = args[::2]
        require(len(args) <= 22 and len(args) % 2 == 0 and flags.count("--ask") == 1
                and set(flags) <= ASK_FLAGS and flags.count("--option") <= 5
                and len(set(flags)) == len(flags) - max(0, flags.count("--option") - 1),
                "use hub report --ask with question options only")
    else:
        require(ACTIONS.get(op) == len(args), "invalid team command or argument count")
    return data


def send(jd, path, data):
    # The path is a delivery hint only. The kernel enforces the writable root.
    require(path.parent == jd / "requests" and re.fullmatch("[a-f0-9]{32}", path.name),
            "invalid team request folder")
    blob = json.dumps(validate(data), ensure_ascii=False).encode()
    require(len(blob) <= LIMIT, "team request too large")
    key = os.urandom(16).hex()
    request = path / key
    reply = jd / "replies" / path.name / key
    tmp = path / ("." + key)
    with tmp.open("xb") as stream:
        stream.write(blob)
    tmp.replace(request)
    end = time.monotonic() + WAIT
    try:
        while time.monotonic() < end:
            try:
                ok, text = json.loads(reply.read_bytes())
            except FileNotFoundError:
                time.sleep(.1)
                continue
            require(ok, text)
            print(text, end="")
            return
        raise ValueError(f"no team reply in {WAIT}s, check team list before retrying")
    finally:
        request.unlink(missing_ok=True)


def read_request(directory, key):
    fd = os.open(key, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= LIMIT,
                "expected a small regular request file")
        raw = os.read(fd, LIMIT + 1)
        require(len(raw) == info.st_size, "incomplete team request")
    finally:
        os.close(fd)
    data = validate(json.loads(raw.decode("utf-8")))
    for value in data:
        value.encode("utf-8")  # Reject unpaired surrogates before any side effect.
    return data


class Mailboxes:
    def __init__(self):
        self.scans = {}
        self.offset = 0

    def poll(self, jd, team, members, handle):
        # Rotate even under a flood. Bound directory entries, including junk names.
        left = PER_POLL
        start = self.offset % len(members)
        for old in self.scans.keys() - set(members):
            self.scans.pop(old).close()
        for who in members[start:] + members[:start]:
            self.offset += 1
            path = folder(jd, team, who)
            try:
                if who not in self.scans:
                    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                    try:
                        self.scans[who] = os.scandir(directory)
                    finally:
                        os.close(directory)
                for _ in range(min(2, left)):
                    entry = next(self.scans[who], None)
                    if entry is None:
                        self.scans.pop(who).close()
                        break
                    left -= 1
                    key = entry.name
                    if re.fullmatch("[a-f0-9]{32}", key):
                        reply = jd / "replies" / path.name / key
                        if not reply.exists() and not reply.with_suffix(".new").exists():
                            if self.process(path, key, reply, who, handle):
                                return  # One action per round keeps cancel and the deadline prompt.
                    if left == 0:
                        return
            except OSError:
                if who in self.scans:
                    self.scans.pop(who).close()

    @staticmethod
    def process(path, key, reply, who, handle):
        # Claim the reply first. If it cannot be written, the action must not run twice.
        tmp = reply.with_suffix(".new")
        tmp.touch(exist_ok=False)
        acted = False
        try:
            directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                data = read_request(directory, key)
            finally:
                os.close(directory)
            output = io.StringIO()
            acted = True
            with redirect_stdout(output):
                handle(who, *data)
            result = [True, output.getvalue()]
        except (OSError, ValueError, KeyError, TypeError, ArithmeticError, RecursionError,
                subprocess.SubprocessError) as exc:
            result = [False, str(exc)]
        tmp.write_text(json.dumps(result), encoding="ascii")
        tmp.replace(reply)
        return acted
