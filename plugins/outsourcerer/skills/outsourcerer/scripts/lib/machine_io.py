"""Bound the lifetime of SSH and Git. Only the request body varies on the wire."""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile

REMOTE = 'PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" "$HOME/.outsourcerer/bin/outsourcerer.sh" machine rpc'
TARGET = r"(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*"
SSH = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no",
       "-o", "ClearAllForwardings=yes", "-o", "StrictHostKeyChecking=yes",
       "-o", "ControlPath=none", "-o", "ConnectTimeout=6", "-o", "ConnectionAttempts=1",
       "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2"]


def run(argv, timeout, **opts):
    with subprocess.Popen(argv, start_new_session=True, **opts) as proc:
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            if os.name == "posix":
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass  # It exited on its own. macOS uses EPERM for that.
            else:
                proc.kill()
            proc.wait()
            raise SystemExit("machine: timed out")
        if proc.returncode:
            raise SystemExit(proc.returncode)


def ssh(target, mode=""):
    if not re.fullmatch(TARGET, target):
        raise SystemExit("machine: invalid ssh destination")
    # Inherit stdin, including for binary bundle responses. Discard even a
    # complete answer if SSH loses the channel before confirming its exit.
    run(SSH + ["--", target, REMOTE], 4 if mode == "probe" else 30)


def active(root):
    """One unreadable receipt must not strand jobs later in the queue."""
    for path in Path(root).glob("*.json"):
        try:
            rec = json.loads(path.read_text(encoding="utf-8"))
            if rec["id"] == path.stem and rec["state"] in ("accepted", "running", "canceling"):
                print(path.stem, rec.get("bg") or "-")
        except (KeyError, OSError, TypeError, ValueError):
            print("machine: unreadable job record", path.name, file=sys.stderr)


def clone(repo, dest):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="ssh:https",
               GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=yes "
                               "-o ForwardAgent=no -o ConnectTimeout=8")
    run(["git", "clone", "--no-checkout", "--", repo, dest], 120, env=env,
        stdin=subprocess.DEVNULL)


def receive(record):
    with open(record, encoding="utf-8") as f:
        local = json.load(f)
    reply = json.load(sys.stdin)
    base, head = local["job"]["base"], reply["head"]
    branch = "machine/" + local["id"]
    if reply["branch"] != branch or not re.fullmatch("[a-f0-9]{%d}" % len(base), head):
        raise SystemExit("machine: invalid result")
    os.chdir(local["root"])
    os.environ["GIT_NO_REPLACE_OBJECTS"] = "1"
    ref = "refs/heads/" + branch
    if head != base:
        request = json.dumps(dict(v=1, op="bundle", id=local["id"])).encode()
        # Do not interpret any ref name supplied by the peer as a local ref.
        with tempfile.TemporaryDirectory(dir=os.path.dirname(record)) as tmp:
            path = os.path.join(tmp, "result.bundle")
            with open(path, "wb") as bundle:
                subprocess.run([sys.executable, "-I", __file__, "ssh", local["target"]],
                               input=request, stdout=bundle, check=True, timeout=35)
            advertised = subprocess.check_output(["git", "bundle", "list-heads", path])
            if advertised != (head + " " + ref + "\n").encode():
                raise SystemExit("machine: unexpected bundle head")
            run(["git", "-c", "transfer.fsckObjects=true", "bundle", "unbundle", path],
                60, stdout=subprocess.DEVNULL)
        run(["git", "merge-base", "--is-ancestor", base, head], 15)
    current = subprocess.run(["git", "rev-parse", "--verify", "--quiet", ref], stdout=subprocess.PIPE)
    if current.stdout.strip() != head.encode():
        run(["git", "update-ref", "--no-deref", ref, head, ""], 10)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.stdin.reconfigure(encoding="utf-8")
    try:
        op = sys.argv[1]
        if op == "ssh":
            ssh(*sys.argv[2:])
        elif op == "hash":
            print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())
        elif op == "clone":
            clone(*sys.argv[2:])
        elif op == "active":
            active(sys.argv[2])
        elif op == "receive":
            receive(sys.argv[2])
        else:
            sys.exit(2)
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        sys.exit("machine: transfer could not be completed")
