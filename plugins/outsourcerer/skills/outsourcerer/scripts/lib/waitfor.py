"""One read-only sample per supervisor observation. Caller holds the target lock."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

CAP = 2048
MODES = ("exit_0", "exit_nonzero", "output_changed")
TARGET = re.compile(r"watch\.waitfor\.([A-Za-z0-9._-]{1,128})\.([A-Za-z0-9][A-Za-z0-9_-]{0,47})")


def command(args):
    """Compile only known read operations, including when loading saved state."""
    if not isinstance(args, list) or not args or not all(isinstance(a, str) for a in args):
        raise ValueError("expected a read-only command after --")
    name, rest = args[0], args[1:]
    if name in ("--github-check", "--github-pr") and len(rest) == 2:
        repo, number = rest
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+", repo) or (
            repo.split("/")[1] in (".", "..") or not re.fullmatch("[1-9][0-9]*", number)
        ):
            raise ValueError("expected OWNER/REPO and a positive number")
        if name == "--github-check":
            endpoint, fields = "check-runs", "[.status, .conclusion] | @json"
        else:
            endpoint, fields = "pulls", "[.state, .merged, .draft, .head.sha] | @json"
        return ["gh", "api", "--hostname", "github.com", "--method", "GET",
                f"repos/{repo}/{endpoint}/{number}", "--jq", fields]
    if name in ("true", "false") and not rest:
        return args
    if name == "test" and len(rest) == 2 and rest[0] in ("-e", "-f", "-d", "-s", "-r"):
        return args
    if name == "cat" and len(rest) == 1 and not rest[0].startswith("-"):
        return args
    if name == "wc" and len(rest) == 2 and rest[0] == "-c" and not rest[1].startswith("-"):
        return args
    if name == "grep" and len(rest) == 3 and rest[0] == "-Fq":
        return ["grep", "-Fq", "--", *rest[1:]]
    raise ValueError("unsupported read-only command (see waitfor --help)")


def validate(spec):
    if type(spec["timeout"]) is not int or not 1 <= spec["timeout"] <= 30:
        raise ValueError("timeout must be 1-30 seconds")
    if type(spec["maximum"]) is not int or not 1 <= spec["maximum"] <= 1000:
        raise ValueError("max-checks must be 1-1000")
    if spec["wake"] not in MODES or not os.path.isabs(spec["cwd"]):
        raise ValueError("invalid condition")
    argv = command(spec["args"])
    if argv[0] == "gh" and spec["wake"] != "output_changed":
        raise ValueError("GitHub waits require output_changed")
    return argv


def parse_spec(args):
    parser = argparse.ArgumentParser(prog="waitfor KEY", allow_abbrev=False, add_help=False)
    parser.add_argument("--wake-on", choices=MODES)
    parser.add_argument("--timeout", type=int, default=15)
    parser.add_argument("--max-checks", type=int, default=60)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--github-check", nargs=2)
    group.add_argument("--github-pr", nargs=2)
    split = args.index("--") if "--" in args else len(args)
    opts = parser.parse_args(args[:split])
    check = args[split + 1:]
    if opts.github_check or opts.github_pr:
        if split < len(args):
            parser.error("choose a GitHub preset or a local command")
        check = (["--github-check", *opts.github_check] if opts.github_check
                 else ["--github-pr", *opts.github_pr])
    wake = opts.wake_on or ("output_changed" if command(check)[0] == "gh" else "exit_0")
    spec = dict(args=check, timeout=opts.timeout, maximum=opts.max_checks,
                wake=wake, cwd=os.getcwd())
    validate(spec)
    return spec


def sample(argv, cwd, timeout):
    # Never look up local utilities in a watched worktree. GitHub has no user flags.
    github = argv[0] == "gh"
    path = os.get_exec_path() if github or os.name == "nt" else os.defpath.split(os.pathsep)
    exe = shutil.which(argv[0], path=os.pathsep.join(p for p in path if os.path.isabs(p)))
    if not exe:
        return "missing executable", None, None, b""
    env = dict(os.environ, GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1", GH_PAGER="cat")
    try:
        proc = subprocess.Popen([exe, *argv[1:]], cwd=cwd, env=env, start_new_session=os.name != "nt",
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return "cannot start check", None, None, b""

    # Drain past CAP to see suffix-only changes and avoid blocking the child.
    prefix, digest = bytearray(), hashlib.sha256()
    complete = threading.Event()

    def drain():
        with proc.stdout:
            for block in iter(lambda: proc.stdout.read(65536), b""):
                digest.update(block)
                prefix.extend(block[:CAP - len(prefix)])
        complete.set()

    reader = threading.Thread(target=drain, daemon=True)
    deadline = time.monotonic() + timeout
    reader.start()
    try:
        proc.wait(timeout=timeout)
        reader.join(max(0, deadline - time.monotonic()))
        if not complete.is_set():
            raise subprocess.TimeoutExpired(argv, timeout)
    except subprocess.TimeoutExpired:
        try:
            if os.name == "nt":
                proc.kill()
            else:
                os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):  # macOS uses EPERM for an exited group
            pass
        proc.wait()
        return "timeout", None, None, b""
    code = proc.returncode
    if code < 0 or (github and (code or not prefix.strip())):
        return "check failed", None, None, b""
    return f"exit {code}", code, digest.hexdigest(), bytes(prefix)


def save(path, record):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        json.dump(record, stream)
    os.replace(stream.name, path)


def observe(path, record):
    spec = record["spec"]
    argv = validate(spec)
    if record["checks"] < spec["maximum"]:
        # Charge before launch. A killed supervisor cannot reset the budget.
        record["checks"] += 1
        record["last"] = "interrupted"
        record["output"] = ""
        save(path, record)
        cwd = path.parent if argv[0] == "gh" else spec["cwd"]
        reason, code, digest, data = sample(argv, cwd, spec["timeout"])
        record["last"] = reason
        record["output"] = data.decode("utf-8", "replace").encode()[:CAP].decode("utf-8", "ignore")
        if code is not None:
            if spec["wake"] == "output_changed":
                matched = record.setdefault("baseline", digest) != digest
            else:
                matched = (code == 0) == (spec["wake"] == "exit_0")
            if matched:
                record["state"] = "fired"
    if record["state"] == "waiting" and record["checks"] >= spec["maximum"]:
        record["state"] = "gave-up"
    save(path, record)


def load(path, action):
    if not path.exists():
        return None
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
        if record["state"] not in ("waiting", "fired", "gave-up", "canceled"):
            raise ValueError("invalid state")
        if not re.fullmatch("[a-f0-9]{32}", record["event"]):
            raise ValueError("invalid event")
        if record["state"] == "canceled":
            return record
        if record["state"] == "gave-up" and "spec" not in record:
            return record
        validate(record["spec"])
        if type(record["checks"]) is not int or not 0 <= record["checks"] <= record["spec"]["maximum"]:
            raise ValueError("invalid count")
        return record
    except (ValueError, KeyError, TypeError):
        if action not in ("tick", "cancel"):
            raise ValueError("damaged wait state")
        # Never pass malformed arguments to a process, even after restart.
        record = dict(event=secrets.token_hex(16), last="saved check unavailable")
        record["state"] = "gave-up"
        save(path, record)
        return record


def main(home, action, target, *args):
    match = TARGET.fullmatch(target)
    if not match or match[1] in (".", ".."):
        raise ValueError("invalid target")
    sid, key = match.groups()
    marker = Path(home) / "owners" / sid / target
    if action in ("create", "cancel") and (
        os.environ.get("CLAUDE_CODE_SESSION_ID") != sid or not marker.parent.is_dir()
        or os.environ.get("OUTSOURCERER_DEPTH", "0") != "0"
        or os.environ.get("OSRC_LANE") or os.environ.get("OSRC_JOB_DIR")
    ):
        raise ValueError("registered orchestrator required")
    folder = Path(home).absolute() / "waitfor"
    folder.mkdir(mode=0o700, exist_ok=True)
    path = folder / (target + ".json")
    if path.is_symlink():
        raise ValueError("invalid state file")
    record = load(path, action)
    if action == "create":
        spec = parse_spec(list(args))
        if record is None or record["state"] == "canceled":
            record = dict(spec=spec, checks=0, event=secrets.token_hex(16))
            record["state"] = "waiting"
            save(path, record)
        elif record.get("spec") != spec:
            raise ValueError("key already in use, cancel it before changing the condition")
        if record["state"] == "waiting":
            marker.touch(exist_ok=True)
            if not record["checks"]:
                observe(path, record)
    elif record is None:
        raise ValueError("unknown wait")
    elif action == "cancel":
        record["state"] = "canceled"
        save(path, record)
        if marker.exists():
            marker.unlink()
    elif action == "tick":
        if record["state"] == "waiting":
            observe(path, record)
    elif action != "status":
        raise ValueError("invalid action")
    if action in ("status", "cancel"):
        print(json.dumps(dict(target=target, **record)))
        return
    if "spec" not in record or record["state"] == "canceled":
        print(record["state"], record["event"], key, "saved check unavailable")
        return
    spec = record["spec"]
    # No output text, arguments or arbitrary state strings enter EVENT or NEXT.
    reason = record.get("last", "interrupted")
    if not re.fullmatch(r"exit [0-9]+|timeout|check failed|missing executable|cannot start check|interrupted", reason):
        raise ValueError("invalid check result")
    print(record["state"], record["event"], key, spec["wake"],
          f'{int(record["checks"])}/{spec["maximum"]}', reason)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        main(*sys.argv[1:])
    except (ValueError, KeyError, TypeError, OSError) as err:
        print(f"waitfor: {err}", file=sys.stderr)
        sys.exit(2)
