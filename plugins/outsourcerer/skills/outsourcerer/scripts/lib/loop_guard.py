"""Run one loop job in a private group. Only its own leader can cancel it."""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time


def require(ok, message="cannot prove delegate ownership"):
    if not ok:
        raise ValueError(message)


def identity(pid):
    if os.name == "nt":
        return win_start(pid)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return None
    info = subprocess.run(["ps", "-p", str(pid), "-o", "stat=,lstart="],
                          env=dict(os.environ, LC_ALL="C", TZ="UTC0"),
                          stdout=subprocess.PIPE, encoding="utf-8", errors="replace", timeout=3)
    if info.returncode and not info.stdout.strip():
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
    fields = info.stdout.split()
    require(info.returncode == 0 and len(fields) == 6)
    if fields[0].startswith("Z"):
        return None
    return " ".join(fields[1:])


def survivors(group):
    # Kill -0 also reports zombies. Never declare a group drained on a failed ps.
    if os.name == "nt":
        return win_active(group)
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass  # macOS says this for a group with only exited members. ps decides below.
    rows = subprocess.check_output(["ps", "-A", "-o", "pid=,pgid=,stat="],
                                   start_new_session=True, timeout=3)
    require(rows.strip())
    return any(int(g) == group and int(p) != os.getpid() and not s.startswith(b"Z")
               for p, g, s in (line.split() for line in rows.splitlines()))


def job_id(directory, kind):
    attempt = (directory / "attempt").read_text(encoding="utf-8").strip()
    require(attempt.isascii() and attempt.isdigit() and kind in ("delegate", "check"))
    return f"{directory.name}-a{attempt}-{kind}"


def reap(directory):
    record = directory / "delegate.json"
    active = directory / "delegate.active"
    doc = json.loads(record.read_bytes())
    if active.exists():
        require(json.loads(active.read_bytes()) == doc)
    require(doc["owner"] == int((directory / "pid").read_text(encoding="utf-8")))
    pid, start, nonce = doc["pid"], doc["start"], doc["nonce"]
    require(type(pid) is int and pid > 1 and isinstance(start, str) and start)
    require(re.fullmatch("[0-9a-f]{32}", nonce))
    require(doc["job"] == job_id(directory, doc["kind"]))
    current = identity(pid)
    if current is not None:
        require(current == start)
        if os.name != "nt":
            require(os.getpgid(pid) == pid and os.getsid(pid) == pid)
        # No signal to a PID from disk. The live leader must recognize this
        # exact job, start time and one-use nonce before it signals its group.
        request = directory / ("stop-" + nonce)
        request.write_bytes(json.dumps(doc).encode())
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline and identity(pid) == start:
            time.sleep(.08)
        request.unlink(missing_ok=True)
        require(identity(pid) is None, "delegate did not acknowledge shutdown")
    deadline = time.monotonic() + 1
    while survivors(pid):
        require(time.monotonic() < deadline, "delegate group still alive without a proven leader")
        time.sleep(.05)
    if record.exists():
        require(json.loads(record.read_bytes()) == doc)
        active.unlink(missing_ok=True)
        record.unlink()


def stop_group(pid, child):
    if os.name == "nt":
        win_stop()
    else:
        os.killpg(pid, signal.SIGTERM)
        time.sleep(.35)
        child.poll()
        os.killpg(pid, signal.SIGKILL)


def run(directory, kind, owner, timeout, command):
    pid = os.getpid()
    if os.name == "nt":
        win_group(pid)
        # Nothing can leave this group on Windows, and it ends with the step. A helper that other
        # work shares must not start in here: its starters check this mark and leave it to the next
        # command outside the loop.
        os.environ["OSRC_STEP_GROUP"] = "1"
    else:
        os.setsid()
    stop = False

    def cancel(*_):
        nonlocal stop
        stop = True

    for name in ("SIGTERM", "SIGINT", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), cancel)
    nonce = os.urandom(16).hex()
    job = job_id(directory, kind)
    doc = dict(pid=pid, start=identity(pid), job=job, kind=kind, nonce=nonce, owner=owner)
    require(doc["start"])
    record = directory / "delegate.json"
    request = directory / ("stop-" + nonce)
    # Refuse a competing writer. A partial record blocks recovery safely.
    with record.open("x", encoding="ascii") as out:
        json.dump(doc, out)
    # Publish before checking parentage. A concurrent resume now sees either
    # this job or a guardian that cannot launch after losing its parent.
    if int((directory / "pid").read_text(encoding="utf-8")) != owner or (os.name != "nt" and os.getppid() != owner):
        record.unlink()
        return 125
    interrupted = directory / ("cancel-" + job)
    if interrupted.exists() or stop:
        return 125
    deadline = time.monotonic() + timeout if timeout else None
    active = directory / "delegate.active"
    active.write_bytes(record.read_bytes())
    child = subprocess.Popen(command)
    while True:
        try:
            rc = child.wait(timeout=.1)
            break
        except subprocess.TimeoutExpired:
            pass
        if request.exists():
            try:
                if os.name == "nt" or os.getppid() != owner:
                    stop |= json.loads(request.read_bytes()) == doc
            except (FileNotFoundError, ValueError):
                pass
        timed_out = deadline and time.monotonic() >= deadline
        if stop or interrupted.exists() or timed_out:
            if timed_out:
                (directory / ("timeout-" + job)).touch()
            stop_group(pid, child)
            return 125
    # Save the actual exit separately. A broken guard must never grade as a pass.
    status = directory / ("exit-" + job)
    temp = status.with_suffix(".new")
    temp.write_text(str(rc if rc >= 0 else 128 - rc), encoding="utf-8")
    os.replace(temp, status)
    # A delegate can exit before its own background workers.
    if survivors(pid):
        stop_group(pid, child)
    active.unlink()
    record.unlink()
    return 0


if os.name == "nt":
    # Native Python under Git Bash. Job handles outlive the shell's MSYS PID.
    import ctypes as ct
    from ctypes import wintypes as wt

    kernel = ct.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.restype = kernel.CreateJobObjectW.restype = kernel.OpenJobObjectW.restype = wt.HANDLE

    def win_start(pid):
        handle = kernel.OpenProcess(0x1000, False, pid)
        if not handle:
            require(ct.get_last_error() == 87)
            return None
        handle = wt.HANDLE(handle)
        try:
            times = [ct.c_ulonglong() for _ in range(4)]
            require(kernel.GetProcessTimes(handle, *(ct.byref(t) for t in times)))
            return str(times[0].value) if not times[1].value else None
        finally:
            kernel.CloseHandle(handle)

    def win_group(pid):
        global group
        group = wt.HANDLE(kernel.CreateJobObjectW(None, None, "Local\\osrc-loop-" + str(pid)))
        require(group and ct.get_last_error() != 183)
        require(kernel.AssignProcessToJobObject(group, wt.HANDLE(-1)))

    def win_active(pid):
        if pid == os.getpid():
            # JOBOBJECT_BASIC_ACCOUNTING_INFORMATION.ActiveProcesses
            info = (wt.DWORD * 12)()
            require(kernel.QueryInformationJobObject(group, 1, ct.byref(info), ct.sizeof(info), None))
            return info[10] > 1
        h = kernel.OpenJobObjectW(4, False, "Local\\osrc-loop-" + str(pid))
        if not h:
            require(ct.get_last_error() == 2)
            return False
        kernel.CloseHandle(wt.HANDLE(h))
        return True

    def win_stop():
        require(kernel.TerminateJobObject(group, 125))


if __name__ == "__main__":
    action, path, *args = sys.argv[1:]
    try:
        if action == "reap":
            reap(Path(path))
        else:
            kind, parent, seconds, *argv = args
            sys.exit(run(Path(path), kind, int(parent), int(seconds), argv))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f"loop {path}: cannot prove or stop delegate safely ({exc}), refusing to continue")
