"""Record folder lifetimes. No writes to the folders being checked."""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import uuid
from contextlib import contextmanager

LIMIT = 4
HELP = "job:ID, session:ID, merged:BRANCH, tag:NAME, date:ISO or idle:DAYS"


def folder(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or os.path.ismount(path):
        raise ValueError("expected a directory, not a link or mount point")
    return [info.st_dev, info.st_ino]


def private(root):
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("linked state directory")
    return root


@contextmanager
def journal(home, path, create):
    # One append-only log per physical path. Keep a renewal and a release
    # serialized even if two clients opened the same file before either wrote.
    key = hashlib.sha256(os.fsencode(os.path.normcase(str(path)))).hexdigest()
    root = home / "disk-claims"
    if create:
        private(root)
    elif root.is_symlink():
        raise ValueError("linked state directory")
    file = root / (key + ".jsonl")
    flags = os.O_RDWR | os.O_APPEND | (os.O_CREAT if create else 0)
    if file.is_symlink():
        raise ValueError("linked claim file")
    fd = os.open(file, flags | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "a+b", buffering=0) as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("unsafe claim file")
        stream.seek(0)
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield stream


def append(stream, record):
    line = (json.dumps(record, sort_keys=True) + "\n").encode()
    # A fresh claim can recover a torn append without rewriting the old bytes.
    if stream.seek(0, os.SEEK_END):
        stream.seek(-1, os.SEEK_END)
        if stream.read(1) != b"\n":
            line = b"\n" + line
    if stream.write(line) != len(line):
        raise OSError("incomplete claim write")
    os.fsync(stream.fileno())


def timestamp(value):
    if re.fullmatch(r"\d{4}-\d\d-\d\d", value):
        return dt.datetime.fromisoformat(value).replace(tzinfo=dt.timezone.utc).timestamp()
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d(\.\d{1,6})?)?(Z|[+-]\d\d:\d\d)", value):
        raise ValueError("use YYYY-MM-DD or an ISO timestamp with a time zone")
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def git(repo, *args, missing=False):
    env = os.environ.copy()
    for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE"):
        env.pop(key, None)
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_TERMINAL_PROMPT="0",
               GIT_NO_REPLACE_OBJECTS="1")
    result = subprocess.run(["git", "-C", str(repo), *args], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=LIMIT, text=True)
    if missing and result.returncode == 1:
        return None
    if result.returncode:
        raise ValueError("git could not verify " + args[0])
    return result.stdout.rstrip("\n")


def condition(until):
    if not isinstance(until, str):
        raise ValueError("expected " + HELP)
    kind, _, value = until.partition(":")
    if not value or value.startswith("-"):
        raise ValueError("expected " + HELP)
    if kind in ("job", "session"):
        if value in (".", "..") or not re.fullmatch(r"[A-Za-z0-9_.-]+", value):
            raise ValueError("invalid owner id")
    elif kind == "idle":
        if not re.fullmatch(r"[1-9][0-9]*", value):
            raise ValueError("idle needs a positive whole number of days")
        int(value)
    elif kind == "date":
        timestamp(value)
    elif kind in ("merged", "tag"):
        git(".", "check-ref-format", ("refs/heads/" if kind == "merged" else "refs/tags/") + value)
    else:
        raise ValueError("expected " + HELP)
    return kind, value


def claim(home, path, why, until, auto=False):
    if not why.strip():
        raise ValueError("--for needs a reason")
    for protected in (Path.home().resolve(), home):
        if path == protected or path in protected.parents:
            raise ValueError("cannot claim home, state root or an ancestor")
    kind, _ = condition(until)
    record = dict(path=str(path), identity=folder(path), why=why, until=until,
                  automatic=auto, created=time.time(), claim_id=uuid.uuid4().hex)
    if kind in ("merged", "tag"):
        repo = git(".", "rev-parse", "--show-toplevel")
        if not os.path.isabs(repo):
            raise ValueError("claim from the repository that owns the ref")
        record.update(repo=repo, repo_identity=folder(Path(repo)))
    record["state"] = "claimed"
    record["reason"] = "registered"
    with journal(home, path, True) as stream:
        verify(record, path)
        append(stream, record)
    return record


def verify(record, path):
    if record["path"] != str(path) or record["identity"] != folder(path):
        raise ValueError("folder identity changed")


def release(stream, record, path):
    verify(record, path)
    if record["state"] != "ended":
        record["state"] = "ended"
        record["reason"] = "released"
        append(stream, record)
    return record


def job_end(home, owner):
    job = home / "jobs" / owner
    status = job / "status"
    if job.parent.is_symlink() or job.is_symlink() or not stat.S_ISREG(status.lstat().st_mode):
        raise ValueError("untrusted job status")
    word = status.read_text(encoding="utf-8").rstrip("\n")
    if word in ("launching", "running", "stalled?", "exploring?", "no-progress-writes"):
        return False, "job " + word
    # Keep terminal words in job_state.sh, including done? and permission-blocked.
    script = Path(__file__).with_name("job_state.sh").as_posix()
    result = subprocess.run(["bash", "--noprofile", "--norc", "-c",
                             '. "$1" && _osrc_job_ended "$2"', "disk", script, word],
                            env={k: os.environ[k] for k in ("PATH", "SYSTEMROOT") if k in os.environ},
                            timeout=LIMIT)
    if result.returncode:
        raise ValueError("unrecognized job status")
    return True, "job " + word


def session_end(home, owner, record):
    registry = home / "sessions" / "registry.jsonl"
    if registry.parent.is_symlink() or not stat.S_ISREG(registry.lstat().st_mode):
        raise ValueError("untrusted session registry")
    last = None
    deadline = time.monotonic() + LIMIT
    with registry.open(encoding="utf-8") as stream:
        for line in stream:
            if time.monotonic() > deadline:
                raise TimeoutError("session check timed out")
            row = json.loads(line)
            if row["session_id"] == owner:
                last = row
    if time.monotonic() > deadline:
        raise TimeoutError("session check timed out")
    if last is None:
        raise ValueError("no session record")
    if last["event"] in ("start", "effort"):
        return False, "session active"
    if last["event"] != "end" or last["state"] != "ended":
        raise ValueError("unrecognized session event")
    # Names can be reused. A prior incarnation's end cannot retire a new pane.
    if record["automatic"] and timestamp(last["ts"]) <= record["created"]:
        raise ValueError("no later session end")
    return True, "session ended"


def git_end(record, kind, value):
    repo = Path(record["repo"])
    if folder(repo) != record["repo_identity"] or Path(git(repo, "rev-parse", "--show-toplevel")) != repo:
        raise ValueError("repository changed")
    if kind == "tag":
        exists = git(repo, "show-ref", "--verify", "--quiet", "refs/tags/" + value, missing=True)
        return (False, "waiting for tag") if exists is None else (True, "tag exists")
    branch = "refs/heads/" + value
    base = git(repo, "symbolic-ref", "-q", "refs/remotes/origin/HEAD", missing=True)
    if base is not None and not base.startswith("refs/remotes/origin/"):
        raise ValueError("unexpected origin default branch")
    if base is None:
        base = "refs/heads/main"
        if git(repo, "show-ref", "--verify", "--quiet", base, missing=True) is None:
            base = "refs/heads/master"
    if base == branch or base == "refs/remotes/origin/" + value:
        raise ValueError("cannot merge a branch into itself")
    tip = git(repo, "rev-parse", "--verify", branch + "^{commit}")
    target = git(repo, "rev-parse", "--verify", base + "^{commit}")
    merged = git(repo, "merge-base", "--is-ancestor", tip, target, missing=True)
    return (False, "waiting for merge into " + base) if merged is None else (True, "merged into " + base)


def idle_end(path, days):
    deadline = time.monotonic() + LIMIT
    cutoff = time.time() - int(days) * 86400
    device = path.lstat().st_dev
    pending = [path]
    while pending:
        if time.monotonic() > deadline:
            raise TimeoutError("idle check timed out")
        current = pending.pop()
        info = current.lstat()
        if info.st_dev != device or not stat.S_ISDIR(info.st_mode) or os.path.ismount(current):
            raise ValueError("cannot verify nested directory")
        if info.st_mtime > cutoff:
            return False, "recent directory change"
        with os.scandir(current) as entries:
            for entry in entries:
                if time.monotonic() > deadline:
                    raise TimeoutError("idle check timed out")
                item = entry.stat(follow_symlinks=False)
                if item.st_mtime > cutoff:
                    return False, "recent file change"
                if stat.S_ISDIR(item.st_mode):
                    pending.append(Path(entry.path))
                elif not stat.S_ISREG(item.st_mode):
                    raise ValueError("cannot verify link or special file")
    if time.monotonic() > deadline:
        raise TimeoutError("idle check timed out")
    return True, "idle for at least " + days + " days"


def evaluate(home, path, record):
    kind, value = condition(record["until"])
    if kind == "job":
        return job_end(home, value)
    if kind == "session":
        return session_end(home, value, record)
    if kind in ("merged", "tag"):
        return git_end(record, kind, value)
    if kind == "date":
        return time.time() >= timestamp(value), "deadline " + value
    return idle_end(path, value)


def check(home, path, record):
    try:
        verify(record, path)
        if record["state"] == "ended" and record["reason"] == "released":
            return record
        if record["state"] != "claimed":
            raise ValueError("unknown claim state")
        ended, reason = evaluate(home, path, record)
        verify(record, path)
        record["reason"] = reason
        if ended:
            record["state"] = "ended"
        else:
            record["state"] = "claimed"
    except (OSError, ValueError, KeyError, TypeError, OverflowError,
            subprocess.TimeoutExpired) as exc:
        record["state"] = "kept"
        record["reason"] = str(exc)
    return record


def latest(stream):
    last = None
    for line in stream:
        last = line
    if not last or not last.endswith(b"\n"):
        raise ValueError("incomplete claim")
    record = json.loads(last)
    if not isinstance(record, dict):
        raise ValueError("invalid claim")
    return record


def current(home, path, action):
    with journal(home, path, False) as stream:
        record = latest(stream)
        if action == "release":
            return release(stream, record, path)
    # Do not block renewal behind Git or a large tree. Discard stale results.
    result = check(home, path, record.copy())
    with journal(home, path, False) as stream:
        newer = latest(stream)
        if record != newer:
            newer["state"] = "kept"
            newer["reason"] = "claim changed during check, retry"
            return newer
    return result


def allocate(home, owner):
    condition(owner)
    private(home / "disk-claims")
    root = private(home / "builds")
    path = root / uuid.uuid4().hex
    path.mkdir(mode=0o700)
    claim(home, path, "build output for " + owner, owner, auto=True)
    return path


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer disk")
    parser.add_argument("home", type=Path)
    commands = parser.add_subparsers(dest="action", required=True)
    for verb in ("claim", "release", "check", "allocate"):
        cmd = commands.add_parser(verb, allow_abbrev=False)
        cmd.add_argument("target")
        if verb == "claim":
            cmd.add_argument("--for", dest="why", required=True)
            cmd.add_argument("--until", required=True, help=HELP)
    args = parser.parse_args()
    home = args.home.resolve()
    if args.action == "allocate":
        print(allocate(home, args.target))
        return
    raw = Path(args.target)
    if not args.target or raw.name == "..":
        raise ValueError("expected a folder path")
    path = raw.parent.resolve() / raw.name
    if args.action == "claim":
        result = claim(home, path, args.why, args.until)
    else:
        result = current(home, path, args.action)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, OverflowError, RuntimeError,
            subprocess.TimeoutExpired) as error:
        print("disk:", error, file=sys.stderr)
        sys.exit(1)
