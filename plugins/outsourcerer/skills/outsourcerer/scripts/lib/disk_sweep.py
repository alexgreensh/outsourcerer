"""Record folder lifetimes. No writes to the folders being checked."""
import argparse
import datetime as dt
import errno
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from native_path import bash

LIMIT = 4
DEADLINE = None  # Optional outer budget for a batch of inventory checks.
HELP = "job:ID, session:ID, merged:BRANCH, tag:NAME, date:ISO or idle:DAYS"


def remaining():
    if DEADLINE is None:
        return LIMIT
    seconds = DEADLINE - time.monotonic()
    if seconds <= 0:
        raise TimeoutError("scan time limit reached")
    return min(seconds, LIMIT)


def folder(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or os.path.ismount(path):
        raise ValueError("expected a directory, not a link or mount point")
    return [info.st_dev, info.st_ino]


def private(root):
    try:
        root.mkdir(mode=0o700, parents=True)
    except FileExistsError:
        pass
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("linked state directory")
    return root


def journal_name(path):
    return hashlib.sha256(os.fsencode(os.path.normcase(str(path)))).hexdigest() + ".jsonl"


def journal(home, path, create):
    # One append-only log per physical path. Keep a renewal and a release
    # serialized even if two clients opened the same file before either wrote.
    root = home / "disk-claims"
    if create:
        private(root)
    elif root.is_symlink():
        raise ValueError("linked state directory")
    return locked(root / journal_name(path), create)


@contextmanager
def locked(file, create=True, *, wait=0.5):
    flags = os.O_RDWR | os.O_APPEND | (os.O_CREAT if create else 0) | getattr(os, "O_NONBLOCK", 0)
    if file.is_symlink():
        raise ValueError("linked claim file")
    fd = os.open(file, flags | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "a+b", buffering=0) as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("unsafe claim file")
        stream.seek(0)
        deadline = time.monotonic() + min(wait, remaining())
        while True:
            try:
                if os.name == "nt":
                    import msvcrt
                    msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError as exc:
                if exc.errno not in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                    raise
                if time.monotonic() >= deadline:
                    raise ValueError("another check is running, try again shortly") from None
                time.sleep(0.025)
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


def git(repo, *args, missing=False, strict=False, stdin_bytes=None):
    env = os.environ.copy()
    for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE"):
        env.pop(key, None)
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_TERMINAL_PROMPT="0",
               GIT_NO_REPLACE_OBJECTS="1")
    result = subprocess.run(["git", "-C", str(repo), *args], env=env, input=stdin_bytes,
                            stdin=subprocess.DEVNULL if stdin_bytes is None else None,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE if strict else subprocess.DEVNULL,
                            timeout=remaining(), encoding="utf-8" if stdin_bytes is None else None)
    if strict and result.stderr:
        raise ValueError("git reported a problem checking " + args[0])
    if missing and result.returncode == 1:
        return None
    if result.returncode:
        raise ValueError("git could not verify " + args[0])
    return result.stdout.rstrip("\n") if stdin_bytes is None else result.stdout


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


def claim(home, path, why, until, create=False, *, adopt_identity=None):
    # Announce a renewal before waiting for a checking sweeper's journal lock.
    # The sweeper never waits for this lock while it holds the journal.
    root = home / "disk-claims"
    if not create and (root / journal_name(path)).exists():
        with locked(private(root) / (journal_name(path) + ".renew")):
            return publish(home, path, why, until, create, adopt_identity)
    return publish(home, path, why, until, create, adopt_identity)


def publish(home, path, why, until, create, adopt_identity):
    if until.startswith(("job:", "session:")):
        # Publish the claim before a concurrent archive trim can miss its owner.
        with locked(private(home / "disk-claims") / "ends.lock"):
            return register(home, path, why, until, create, adopt_identity)
    return register(home, path, why, until, create, adopt_identity)


def register(home, path, why, until, create, adopt_identity=None, *, worktree=None):
    if not why.strip():
        raise ValueError("--for needs a reason")
    for protected in (Path.home().resolve(), home):
        if path == protected or path in protected.parents:
            raise ValueError("cannot claim home, state root or an ancestor")
    kind, value = condition(until)
    record = dict(path=str(path), why=why, until=until, automatic=False,
                  created=time.time(), claim_id=uuid.uuid4().hex)
    if create:
        record["build_dir"] = True
    if not create:
        record["identity"] = folder(path)
    if kind in ("merged", "tag"):
        repo = git(".", "rev-parse", "--show-toplevel")
        if not os.path.isabs(repo):
            raise ValueError("claim from the repository that owns the ref")
        record.update(repo=repo, repo_identity=folder(Path(repo)))
    if kind == "merged":
        base, tip, target = branch_tips(repo, value)
        record.update(base=base, tip=tip, base_tip=target, already_merged=ancestor(repo, tip, target))
        if not record["already_merged"]:
            record["ahead_tip"] = tip
    elif kind == "date" and timestamp(value) <= time.time():
        raise ValueError("choose a future date")
    elif kind == "tag" and git_end(record, kind, value)[0]:
        raise ValueError("tag already exists")
    elif kind == "idle" and not create and idle_end(path, value)[0]:
        raise ValueError("folder already idle for that long")
    elif worktree is not None:
        # Only the job-end worker passes a verified worktree. Require a
        # live terminal receipt, not an archived result for a reused ID.
        if (kind != "job" or adopt_identity is None or not (home / "jobs" / value).is_dir()
                or not job_end(home, value)[0]):
            raise ValueError("job has not ended")
        record.update(automatic=True, worktree=str(worktree), worktree_identity=folder(worktree))
    elif kind in ("job", "session"):
        try:
            ended, reason = evaluate(home, path, record)
        except FileNotFoundError:
            pass  # An explicit claim can precede the owner's first record.
        else:
            if ended:
                raise ValueError(until + " already ended (" + reason + ")")
        prior = read_ends(home / "disk-claims").get(until)
        if prior is not None:
            record["prior_end"] = prior
    record["state"] = "claimed"
    record["reason"] = "registered"
    with locked(private(home / "disk-claims") / journal_name(path), wait=LIMIT) as stream:
        if adopt_identity is not None:
            if stream.seek(0, os.SEEK_END):
                raise ValueError("already claimed, use disk claim to renew")
            if record["identity"] != adopt_identity:
                raise ValueError("folder identity changed during adoption")
        if create:
            path.mkdir(mode=0o700)
            record["identity"] = folder(path)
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


def read_ends(root):
    file = root / "ends.json"
    if root.is_symlink() or file.is_symlink():
        raise ValueError("linked end archive")
    try:
        if not stat.S_ISREG(file.lstat().st_mode):
            raise ValueError("unsafe end archive")
        data = json.loads(file.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    if not isinstance(data, dict):
        raise ValueError("invalid end archive")
    return data


def archived_end(home, record):
    end = read_ends(home / "disk-claims").get(record["until"])
    if end is None:
        raise FileNotFoundError("no end record for " + record["until"])
    if end == record.get("prior_end"):
        raise ValueError("archived end belongs to a previous run")
    if not isinstance(end, list) or len(end) != 2:
        raise ValueError("invalid end record")
    return end


def trim_ends(root, ends):
    # A check is reversible. Only release or renewal can unpin an owner,
    # even if the folder is currently missing.
    keep = set(list(ends)[-64:])
    file = root
    try:
        for file in root.iterdir():
            if file.suffix != ".jsonl":
                continue
            with locked(file, False) as stream:
                row = latest(stream)
            if row["state"] == "claimed" and isinstance(row.get("until"), str):
                keep.add(row["until"])
            elif row["state"] != "ended" or row.get("reason") != "released":
                raise ValueError("invalid claim")
    except (OSError, ValueError, KeyError, RecursionError):
        print(f"disk: cannot read {file}, keeping all archived ends", file=sys.stderr)
        return ends
    return {k: v for k, v in ends.items() if k in keep}


def preserve(home, updates, *, skip_trim=False):
    if not updates:
        return
    root = private(home / "disk-claims")
    with locked(root / "ends.lock"):
        ends = read_ends(root)
        for owner, end in updates.items():
            ends.pop(owner, None)
            ends[owner] = end
        if len(ends) > 128 and not skip_trim:
            ends = trim_ends(root, ends)
        write_ends(root / "ends.json", ends)


def write_ends(path, ends):
    tmp = path.with_name("ends-" + uuid.uuid4().hex + ".tmp")
    with tmp.open("x", encoding="utf-8") as stream:
        json.dump(ends, stream)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(tmp, path)
    if os.name != "nt":
        fd = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def retained_mains(rows):
    # Match fleet ls on reused names, even if a late reap or equal timestamps
    # put an older opening ahead of the one on screen.
    visible = {}
    for row in rows:
        main = row["main"]
        rank = (main.get("opened_at") or "", row["session_id"])
        visible[main["name"]] = max(visible.get(main["name"], rank), rank)
    keep = set()
    # Preserve append order for sessions ended in the same second.
    for row in reversed(sorted(rows, key=lambda r: r.get("ts") or "")):
        name = row["main"]["name"]
        for sid in (visible[name][1], row["session_id"]):
            keep.add(sid)
            if len(keep) == 50:
                return keep
    return keep


def compact_sessions(home):
    # The sender may still be writing its question. Save every generation's
    # ending before the registry is replaced, even if the name is live again.
    ends, mains, receipts = {}, [], {}
    for line in sys.stdin:
        current, row = json.loads(line)
        if (isinstance(row, dict) and row.get("event") == "end"
                and isinstance(row.get("session_id"), str) and row.get("harness_pid")):
            key = json.dumps([row["session_id"], str(row["harness_pid"]), row.get("pid_start") or ""])
            receipts[key] = {k: row.get(k) for k in (
                "session_id", "cc_session_id", "harness_pid", "pid_start", "event", "receipt")}
        if not current:
            continue
        if (isinstance(row, dict) and row.get("event") == "end" and row.get("state") == "ended"
                and isinstance(row.get("session_id"), str) and row["session_id"]):
            main = row.get("main")
            if main is None:
                ends["session:" + row["session_id"]] = ["ended", row.get("ts")]
                continue
            if (isinstance(main, dict) and main.get("state") in ("gone", "stopped", "failed")
                    and isinstance(main.get("name"), str) and main["name"]):
                mains.append(row)
                continue
        print(json.dumps(row, separators=(",", ":")))
    if receipts:
        path = private(home / "msgs") / "session-ends.json"
        if path.is_symlink():
            raise ValueError("linked session receipts")
        if path.exists():
            prior = json.loads(path.read_text(encoding="utf-8"))
            prior.update(receipts)
            receipts = prior
        write_ends(path, receipts)
    keep = retained_mains(mains)
    for row in mains:
        if row["session_id"] in keep:
            print(json.dumps(row, separators=(",", ":")))
        else:
            ends["session:" + row["session_id"]] = ["ended", row.get("ts")]
    preserve(home, ends)


def job_end(home, owner, record=None, *, archive=False, skip_trim=False):
    job = home / "jobs" / owner
    status = job / "status"
    if job.parent.is_symlink() or job.is_symlink():
        raise ValueError("untrusted job status")
    if not archive and not job.exists():
        word, _ = archived_end(home, record)
    else:
        info = status.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("untrusted job status")
        word = status.read_text(encoding="utf-8").rstrip("\n")
    if word in ("launching", "running", "stalled?", "exploring?", "no-progress-writes"):
        return False, "job " + word
    # Keep terminal words in job_state.sh, including done? and permission-blocked.
    script = Path(__file__).with_name("job_state.sh").as_posix()
    result = subprocess.run([bash(), "--noprofile", "--norc", "-c",
                             '. "$1" && _osrc_job_ended "$2"', "disk", script, word],
                            env={k: os.environ[k] for k in ("PATH", "SYSTEMROOT") if k in os.environ},
                            timeout=remaining())
    if result.returncode:
        raise ValueError("unrecognized job status")
    if archive:
        preserve(home, {"job:" + owner: [word, info.st_mtime]}, skip_trim=skip_trim)
    return True, "job " + word


def session_row(registry, owner):
    if registry.parent.is_symlink() or registry.is_symlink():
        raise ValueError("untrusted session registry")
    if not registry.exists():
        return None
    if not stat.S_ISREG(registry.lstat().st_mode):
        raise ValueError("untrusted session registry")
    last = None
    deadline = time.monotonic() + remaining()
    with registry.open(encoding="utf-8") as stream:
        for line in stream:
            if time.monotonic() > deadline:
                raise TimeoutError("session check timed out")
            row = json.loads(line)
            if not isinstance(row, dict) or row.get("session_id") != owner:
                continue
            if last is None or row.get("ts", "") >= last.get("ts", ""):
                last = row
    if time.monotonic() > deadline:
        raise TimeoutError("session check timed out")
    return last


def session_end(home, owner, record):
    last = session_row(home / "sessions" / "registry.jsonl", owner)
    if last is None:
        state, ts = archived_end(home, record)
        last = dict(event="end", state=state, ts=ts)
    if last["event"] in ("start", "effort"):
        return False, "session active"
    if last["event"] != "end" or last["state"] != "ended":
        raise ValueError("unrecognized session event")
    # Names can be reused. A prior incarnation's end cannot retire a new pane.
    if record["automatic"] and timestamp(last["ts"]) <= record["created"]:
        raise ValueError("no later session end")
    return True, "session ended"


def ancestor(repo, tip, target):
    return git(repo, "merge-base", "--is-ancestor", tip, target, missing=True) is not None


def branch_tips(repo, value):
    branch = "refs/heads/" + value
    if git(repo, "show-ref", "--verify", "--quiet", branch, missing=True) is None:
        raise ValueError("branch deleted or missing")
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
    return base, tip, target


def git_end(record, kind, value):
    repo = Path(record["repo"])
    if folder(repo) != record["repo_identity"] or Path(git(repo, "rev-parse", "--show-toplevel")) != repo:
        raise ValueError("repository changed")
    if kind == "tag":
        exists = git(repo, "show-ref", "--verify", "--quiet", "refs/tags/" + value, missing=True)
        return (False, "waiting for tag") if exists is None else (True, "tag exists")
    if "tip" not in record:
        raise ValueError("renew this claim to record the initial branch tip")
    base, tip, target = branch_tips(repo, value)
    if base != record["base"] or not ancestor(repo, record["base_tip"], target):
        raise ValueError("merge base changed or was rewritten")
    # Older claims already recorded whether the initial tip was outside the base.
    ahead = record.get("ahead_tip", None if record["already_merged"] else record["tip"])
    # Each observation must descend from the previous one. A reset to main
    # cannot turn discarded work into a merge, even if the new tip is in main.
    if not ancestor(repo, ahead or record["tip"], tip):
        raise ValueError("branch history was rewritten")
    if not ancestor(repo, tip, target):
        record["ahead_tip"] = tip
        return False, f"waiting for merge into {base} (if it was squash merged, release it by hand)"
    if not ahead and tip == record["tip"]:
        return False, "waiting for a new branch commit"
    if not ahead:
        # The initial tip is a strict ancestor, so excluding it cannot hide
        # the current tip. Shallow history can hide first parents.
        if (tip == target or git(repo, "rev-parse", "--is-shallow-repository") != "false"
                or tip in git(repo, "rev-list", "--first-parent", record["tip"] + ".." + target).splitlines()):
            raise ValueError("cannot distinguish a fast-forward merge from a base update, use disk release")
    return True, "merged into " + base


def idle_end(path, days):
    deadline = time.monotonic() + remaining()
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
                elif not (stat.S_ISREG(item.st_mode) or stat.S_ISLNK(item.st_mode)):
                    raise ValueError("cannot verify special file")
    if time.monotonic() > deadline:
        raise TimeoutError("idle check timed out")
    return True, "idle for at least " + days + " days"


def evaluate(home, path, record):
    kind, value = condition(record["until"])
    if kind == "job":
        return job_end(home, value, record)
    if kind == "session":
        return session_end(home, value, record)
    if kind in ("merged", "tag"):
        return git_end(record, kind, value)
    if kind == "date":
        return time.time() >= timestamp(value), "deadline " + value
    return idle_end(path, value)


def check(home, path, record, *, idle_age_s=None):
    try:
        verify(record, path)
        if record["state"] == "ended" and record["reason"] == "released":
            return record
        if record["state"] != "claimed":
            raise ValueError("unknown claim state")
        if idle_age_s is not None and record["until"].startswith("idle:"):
            # Reuse the sweep's full walk under the journal lock. A second
            # walk would block renewals and impose the standalone 4s cap.
            _, days = condition(record["until"])
            ended = idle_age_s >= int(days) * 86400
            reason = "idle for at least " + days + " days" if ended else "recent file or directory change"
        else:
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
        if DEADLINE is not None:
            remaining()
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
        if result["state"] == "claimed" and result.get("ahead_tip") != record.get("ahead_tip"):
            append(stream, result)
    return result


def build_dir(home, until):
    private(home / "disk-claims")
    root = private(home / "builds")
    path = root / uuid.uuid4().hex
    claim(home, path, "build output for " + until, until, create=True)
    return path


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer disk")
    parser.add_argument("home", type=Path)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("compact-sessions")
    archive = commands.add_parser("preserve-job")
    archive.add_argument("owner")
    archive.add_argument("--skip-trim", action="store_true")
    commands.add_parser("build-dir", allow_abbrev=False).add_argument("--until", required=True, help=HELP)
    for verb in ("claim", "release", "check"):
        cmd = commands.add_parser(verb, allow_abbrev=False)
        cmd.add_argument("target")
        if verb == "claim":
            cmd.add_argument("--for", dest="why", required=True)
            cmd.add_argument("--until", required=True, help=HELP)
    args = parser.parse_args()
    home = args.home.resolve()
    if args.action == "compact-sessions":
        compact_sessions(home)
        return
    if args.action == "preserve-job":
        condition("job:" + args.owner)
        if not job_end(home, args.owner, archive=True, skip_trim=args.skip_trim)[0]:
            raise ValueError("job is still running")
        return
    if args.action == "build-dir":
        try:
            print(build_dir(home, args.until))
        except OSError as exc:
            raise ValueError(f"{exc}. Use the checkout's own build folder.") from exc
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
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.stdin.reconfigure(encoding="utf-8")
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, OverflowError, RuntimeError,
            subprocess.TimeoutExpired) as error:
        print("disk:", error, file=sys.stderr)
        sys.exit(1)
