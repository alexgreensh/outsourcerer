"""The process chain behind a personal approval, including who is attached to tmux."""
import os
from pathlib import Path
import subprocess

from team import ancestors, boundary, process_table


def run(*args):
    try:
        return subprocess.run(args, env=dict(os.environ, LC_ALL="C"), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              encoding="utf-8", errors="replace", timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ValueError("cannot check who is at this terminal: %s failed" % args[0]) from exc


def multiplexer(chain):
    """A tmux or screen server detaches its windows from the process that opened them."""
    if not chain:
        return None
    found = None
    for line in run("ps", "-o", "pid=,comm=", "-p", ",".join(map(str, chain))).splitlines():
        pid, _, name = line.strip().partition(" ")
        name = name.strip().rsplit("/", 1)[-1].lower()
        if name.startswith("screen"):
            return "screen", int(pid)
        if name.startswith("tmux"):
            found = found or ("tmux", int(pid))
    return found


def socket_of(server):
    """The socket of this tmux server: the one in the environment, else tmux's default."""
    named = os.environ.get("TMUX", "").split(",")[0]
    folder = Path(os.environ.get("TMUX_TMPDIR") or "/tmp") / ("tmux-%d" % os.getuid())
    for socket in filter(None, [named, str(folder / "default")]):
        if run("tmux", "-S", socket, "list-sessions", "-F", "#{pid}").split("\n")[0] == str(server):
            return socket
    return None


def clients(server, chain):
    """Processes attached to the tmux session that holds this chain."""
    socket = socket_of(server)
    if not socket:
        return []
    panes = (line.split() for line in run(
        "tmux", "-S", socket, "list-panes", "-a", "-F", "#{pane_pid} #{session_id}").splitlines())
    held = {session for pid, session in panes if int(pid) in chain}
    attached = (line.split() for line in run(
        "tmux", "-S", socket, "list-clients", "-F", "#{client_pid} #{session_id}").splitlines())
    return [int(pid) for pid, session in attached if session in held]


def person_chain(home):
    """Every process the approval depends on. The caller refuses it if any belongs to a job."""
    boundary(home, "check")
    parents, _ = process_table()
    chain = ancestors(parents)[1:]
    if os.name == "nt":
        return chain
    seen, todo, known, attended, screen = set(), [chain], set(), False, False
    while todo:
        part = todo.pop()
        seen.update(part)
        found = multiplexer(part)
        if not found:
            attended = True
        elif found[0] == "screen":
            # screen says that someone is attached, never who. That may be a job.
            screen = True
        else:
            for pid in clients(found[1], part):
                if pid in parents and pid not in known:
                    known.add(pid)
                    seen.add(pid)
                    todo.append(ancestors(parents, pid)[1:])
    if not attended and screen:
        raise ValueError("screen cannot show who is attached. Use a plain terminal or tmux")
    if not attended:
        raise ValueError("a person must be attached to this terminal session")
    return chain + sorted(seen.difference(chain))
