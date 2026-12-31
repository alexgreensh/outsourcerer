"""Local heavy jobs. Bash owns the admission mutex, live tickets and quiet window."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter
from dataclasses import dataclass

DEFAULTS = {"other": (2, 2), "build": (6, 6), "test": (4, 4),
            "benchmark": (4, 4), "install": (2, 4), "gate": (4, 8)}
LABEL = re.compile(r"[A-Za-z0-9._:@+-]{1,160}")
LIMIT = 2000
FRESH = 5


def setting(name, default):
    value = os.getenv("OSRC_HEAVY_" + name, "")
    return int(value) if re.fullmatch(r"[0-9]{1,8}", value) else default


def budget(cpu, mb):
    return (cpu - min(cpu // 4, setting("RESERVE_CORES", 2)),
            mb - min(mb // 4, setting("RESERVE_GB", 8) * 1024))


def classify(argv):
    cmd, args = os.path.basename(argv[0]), list(argv[1:])
    if cmd in ("bash", "sh") and args and not args[0].startswith("-"):
        cmd, args = os.path.basename(args[0]), args[1:]
    if re.fullmatch(r"python[0-9.]*", cmd) and args[:2] == ["-m", "pytest"]:
        cmd, args = "pytest", args[2:]
    if cmd in ("npx", "bunx") and args[:1] == ["vitest"]:
        cmd, args = "vitest", args[1:]
    words = set(args)
    flags = " ".join(args)
    if cmd == "conformance.sh":
        return "gate", ("OSRC_CONFORMANCE_JOBS",)
    if cmd == "cargo":
        kind = "test" if "test" in words else "benchmark" if "bench" in words else "build"
        if re.search(r"(^| )(-[a-zA-Z]*j|--jobs|--test-threads|--config)", flags):
            return kind, ()
        if kind == "test":
            return kind, ("CARGO_BUILD_JOBS", "RUST_TEST_THREADS")
        return kind, ("CARGO_BUILD_JOBS",) if words & {"build", "check", "clippy"} else ()
    if cmd in ("pytest", "py.test"):
        # xdist consults this setting only for automatic worker selection.
        modes = re.findall(r"(?:^| )(?:-n|--numprocesses)[= ]?([^ ]+)", flags)
        if modes == ["auto"] and not os.getenv("PYTEST_ADDOPTS") and "--maxprocesses" not in flags:
            return "test", ("PYTEST_XDIST_AUTO_NUM_WORKERS",)
        return "test", ()
    if cmd == "vitest":
        if re.search(r"(?i)workers|parallelism|threads|forks|pool|--config|concurrency|(^| )-w", flags):
            return "test", ()
        return "test", ("VITEST_MAX_WORKERS",)
    if cmd in ("hyperfine", "bench") or "bench" in words:
        return "benchmark", ()
    if cmd in ("pip", "pip3", "npm", "pnpm", "yarn", "bun") and words & {"install", "ci", "add"}:
        return "install", ()
    if cmd in ("jest", "ctest", "go", "make", "npm", "pnpm", "yarn", "bun"):
        if cmd in ("jest", "ctest") or words & {"test", "check"}:
            return "test", ()
    if cmd in ("make", "cmake", "xcodebuild", "gradle", "ninja") or "build" in words:
        return "build", ()
    return "other", ()


def usable(kind, code):
    return code == 0 or (kind in ("test", "gate") and 0 < code < 126)


def history(path):
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > LIMIT * 512:
            return []
        lines = path.read_bytes().splitlines()
    except OSError:
        return []
    result, counts = [], Counter()
    for line in reversed(lines[-LIMIT:]):
        try:
            row = json.loads(line)
            if set(row) != {"hash", "kind", "cores", "mb", "seconds", "exit"}:
                continue
            key = row["hash"]
            if not re.fullmatch("[a-f0-9]{64}", key) or row["kind"] not in DEFAULTS:
                continue
            if not all(type(row[k]) is int and 0 <= row[k] < 10**9
                       for k in ("cores", "mb", "seconds", "exit")):
                continue
            if not row["cores"] or not row["mb"] or counts[key] >= 50:
                continue
            if row["exit"] != 137 and not usable(row["kind"], row["exit"]):
                continue
        except (ValueError, TypeError, KeyError, RecursionError, UnicodeError):
            continue
        counts[key] += 1
        result.append(row)
    return result[::-1]


def size(directory, cpu, mb, cores, gb, argv):
    kind, knobs = classify(argv)
    key = hashlib.sha256(b"\0".join(map(os.fsencode, argv))).hexdigest()
    rows = [r for r in history(directory / "history.jsonl") if r["hash"] == key]
    learned = [r for r in rows if r["exit"] != 137]
    capacity, memory = budget(cpu, mb)
    c, g = DEFAULTS[kind]
    scalable = bool(knobs) and not cores and not any(k in os.environ for k in knobs)
    cs = gs = "default"
    if len(learned) >= 5:
        index = math.ceil(len(learned) * .9) - 1
        c = sorted(r["cores"] for r in learned)[index]
        g = math.ceil(sorted(r["mb"] for r in learned)[index] / 1024)
        cs = gs = "learned"
    # A single memory kill must count even before the fifth usable measurement.
    for row in reversed(rows):
        if row["exit"] == 137:
            g, gs = max(g, math.ceil(row["mb"] / 1024)), "memory-kill"
            break
    # History can come from a larger machine or include a peak above reserve.
    c = min(c, capacity)
    if mb:
        g = min(g, max(1, memory // 1024))
    if cores:
        c, cs = int(cores), "explicit"
    if gb:
        g, gs = int(gb), "explicit"
    return c, g, kind, key, int(scalable), cs, gs


def ticks():
    if sys.platform == "darwin":
        import ctypes as ct
        lib = ct.CDLL(None)
        counts = (ct.c_uint * 4)()
        length = ct.c_uint(4)
        host = lib.mach_host_self()
        if lib.host_statistics(host, 3, counts, ct.byref(length)) or length.value != 4:
            raise ValueError
        return sum(counts), counts[2]
    with open("/proc/stat", encoding="ascii") as f:
        fields = list(map(int, f.readline().split()[1:9]))
    return sum(fields), fields[3]


def idle(cpu):
    try:
        total, free = ticks()
        time.sleep(.2)
        end, remaining = ticks()
        if end > total and 0 <= remaining - free <= end - total:
            return round(cpu * (remaining - free) / (end - total))
    except (OSError, IndexError, AttributeError, ValueError):
        pass
    return "?"


def number(sample, name):
    match = re.search(r"(?:^| )" + name + r"=([0-9]{1,10}(?:\.[0-9]+)?)(?: |$)", sample)
    return float(match[1]) if match else None


@dataclass
class Ticket:
    pid: int
    cores: int
    gb: int
    owner: str
    project: str
    stamp: int
    scalable: int
    seq: int
    cpu_source: str = "explicit"
    mem_source: str = "explicit"
    alone: bool = False

    def summary(self):
        return (f"{self.owner} pid={self.pid} cores={self.cores or 'all'} "
                f"mem={self.gb}GB project={self.project}")

    def light(self, cap, memory):
        # The admission shell suffixes each owner with the command class.
        # Defaults and old tickets without a class cannot establish a small peak.
        known = ("explicit", "learned")
        return (self.owner.endswith(":other") and self.cpu_source in known and
                self.mem_source in known and self.cores == 1 and cap > 1 and
                0 < self.gb <= 2 and self.gb < memory // 1024)

    def elapsed(self, now):
        return f"{max(0, now - self.stamp)}s"


def read_ticket(path):
    lines = path.read_text(encoding="ascii").splitlines()
    cores, gb, owner = lines[2].split()
    if len(lines) > 3:
        project, stamp, scalable = lines[3].split()
    else:
        project, stamp, scalable = "unknown", str(int(path.stat().st_mtime)), "0"
    if not LABEL.fullmatch(owner) or not LABEL.fullmatch(project):
        raise ValueError
    # Older tickets have no size sources. Keep their reservations strict.
    cs, gs, mode = lines[4].split() if len(lines) > 4 else ("explicit", "explicit", "full")
    return Ticket(int(lines[0]), int(cores), int(gb), owner, project,
                  int(stamp), int(scalable), int(path.suffix[1:]), cs, gs, mode == "alone")


def resources(running, cpu, mb, sample, sampled):
    cap, memory = budget(cpu, mb)
    available = number(sample, "available_mb")
    free = number(sample, "idle_cores")
    fresh = [r for r in running if r.stamp >= sampled - FRESH]
    promised = sum(r.cores for r in fresh)
    room = cap if free is None else min(cpu, free) - (cpu - cap)
    ram = None if available is None else min(mb or available, available) - (mb - memory) - sum(r.gb for r in fresh) * 1024
    return available, free, promised, max(0, math.floor(room) - promised), ram


def decide(job, running, cpu, mb, sample, sampled, pressure):
    cap, memory = budget(cpu, mb)
    available, free, promised, room, ram = resources(running, cpu, mb, sample, sampled)
    state = "waiting"
    if any(not r.cores for r in running) or (not job.cores and running):
        return state, 0, "exclusive loop check"
    if pressure:
        return state, 0, pressure
    if not job.cores:
        return "full", 0, ""
    auto_cpu = job.cpu_source != "explicit"
    auto_mem = job.mem_source != "explicit"
    fills = (auto_cpu and job.cores >= cap) or (auto_mem and mb and job.gb >= memory // 1024)
    solo = next((r for r in running if r.alone), None)
    if solo:
        if solo.stamp >= sampled - FRESH:
            return state, 0, "solo startup"
        if not job.light(cap, memory):
            return state, 0, "solo holder only admits light work"
        if len(running) != 1:
            return state, 0, "light slot occupied"
    if running and fills:
        return state, 0, "needs to run alone"
    if (not mb or available is None or free is None) and running:
        return state, 0, "unknown readings, running one at a time"
    short_mem = False
    if available is not None:
        short_mem = ram < job.gb * 1024
        if short_mem and (running or not auto_mem):
            if available < job.gb * 1024:
                return state, 0, f"memory {available:g} MB available, need {job.gb * 1024} MB"
            return state, 0, f"memory {max(0, ram):g} MB after reserve, need {job.gb * 1024} MB"
    short_cpu = room < job.cores
    if short_cpu and not (job.scalable and room >= 2) and (running or not auto_cpu):
        return state, 0, f"cores {promised}/{cpu} reserved, {room} usable, need {job.cores}"
    # A new solo claim still needs an empty machine.
    if fills or short_mem or (short_cpu and not running):
        workers = 0
        if job.scalable:
            workers = 1 if short_mem else max(1, min(room, job.cores))
        return "alone", workers, ""
    if short_cpu:
        return "reduced", room, ""
    return "full", 0, ""


def snapshot(running, waiting, cpu, mb, sample, sampled, pressure, quiet):
    """Only counters cross the wire. Unknown is -1, never a guessed capacity."""
    available, free, promised, room, ram = resources(running, cpu, mb, sample, sampled)
    def reading(key):
        value = number(sample, key)
        return int(value) if value is not None else -1
    level = reading("memory_pressure")
    if level == -1:
        level = int(memory_pressure(unknown=-1))
    return dict(idle_cores=reading("idle_cores"), available_mb=reading("available_mb"),
                memory_pressure=level, disk_kb=reading("disk_kb"), floor_kb=reading("floor_kb"),
                promised_cores=promised, queue=len(waiting), quiet_s=int(quiet or 0),
                busy=int(bool(pressure)), exclusive=int(any(r.alone or not r.cores for r in running)),
                usable_cores=room if free is not None else -1,
                usable_mb=max(0, int(ram)) if mb and available is not None else -1)


def fit(reply, cores, need):
    """Compare only validated numbers. Never quote a peer's reason in a suggestion."""
    if not isinstance(reply, dict):
        return "no answer", ()
    slots = reply.get("room")
    if type(slots) is not int or not 0 <= slots <= 100000:
        return "unknown job slots", ()
    gaps = reply.get("gaps")
    if not isinstance(gaps, list) or any(g != "fixable wait for a free job slot" for g in gaps):
        return "worker needs attention, run machine doctor", ()
    if not slots:
        return "no free job slot", ()
    data = reply.get("load")
    fields = ("idle_cores", "available_mb", "memory_pressure", "disk_kb", "floor_kb",
              "promised_cores", "queue", "quiet_s", "busy", "exclusive", "usable_cores", "usable_mb",
              "lane_mb", "pending")
    if not isinstance(data, dict) or not all(type(data.get(k)) is int and 0 <= data[k] < 10**12 for k in fields):
        return "unknown load readings", ()
    if data["quiet_s"]:
        return f'quiet for {data["quiet_s"]}s', ()
    if data["busy"]:
        return "load or swap above limit", ()
    if data["memory_pressure"]:
        return "memory pressure", ()
    if data["disk_kb"] < data["floor_kb"]:
        return "disk below launch limit", ()
    if data["exclusive"]:
        return "exclusive job running", ()
    if data["queue"]:
        return "heavy work waiting", ()
    # The worker launches an agent even when the suggested task is a heavy check.
    lane = max(1, data["lane_mb"])
    free = min(data["idle_cores"], data["usable_cores"]) - data["pending"]
    ram = min(data["available_mb"], data["usable_mb"]) - data["pending"] * lane
    if free < cores:
        return f"{max(0, free)} usable cores, need {cores}", ()
    if ram < max(need, lane):
        return f"{max(0, ram)} MB usable, need {max(need, lane)} MB", ()
    return f"{free} usable cores and {ram} MB free", (free, ram, slots)


def rank(local, peers, cores, need, move, cloud):
    """Local admission has already applied queue order and worker scaling."""
    reasons, candidates = {}, []
    for name, reply in sorted(peers.items()):
        reason, score = fit(reply, cores, need)
        reasons[name] = move or reason
        if score and not move:
            candidates.append((name, score))
    if local:
        return "here", "", reasons
    if candidates:
        return "on", max(candidates, key=lambda item: item[1])[0], reasons
    return ("cloud" if cloud and not move else "wait"), "", reasons


def places(mode, spec, move, cloud):
    here = json.loads(sys.stdin.readline())
    peers = {}
    for line in sys.stdin:
        name, value = line.rstrip("\n").split("\t", 1)
        if not re.fullmatch(r"[a-z0-9][a-zA-Z0-9._-]{0,63}", name) or name == "auto":
            continue
        peers[name] = json.loads(value)
    if mode in ("check", "auto"):
        cores, need = 1, 0
        reason, score = fit(here, cores, need)
        if mode == "check":
            if not score:
                print(reason)
            return
        local = bool(score)
    else:
        cores, gb = spec.split()[:2]
        cores, need = int(cores), int(gb) * 1024
        local = here["fits"]
    pick, name, reasons = rank(local, peers, cores, need, move, cloud)
    if mode == "auto":
        if name:
            print(name)
    elif mode == "hint":
        print(pick, name)
    else:
        print("here:", here["description"])
        for host, why in reasons.items():
            print(f"on {host}: {why}")
        if cloud:
            print(f"cloud: {cloud} available with approval")
        print("pick:", {"here": "here", "on": f"on {name} (agent job)",
                        "cloud": "offer cloud", "wait": "wait here"}[pick])


def plan(directory, action, me, owner, project, cpu, mb, sample, sampled, pressure, quiet, spec):
    now, cpu, mb = int(time.time()), int(cpu), int(mb)
    first_file = directory / "first"
    first = first_file.read_text(encoding="ascii").strip() if first_file.is_file() else "off"
    if not LABEL.fullmatch(first):
        raise ValueError
    running, waiting = [], []
    for name in sys.stdin:
        name = name.strip()
        if not re.fullmatch(r"(running|waiting)\.[0-9]{1,12}", name):
            raise ValueError
        try:
            ticket = read_ticket(directory / name)
        except FileNotFoundError:
            if action in ("where", "compare", "room"):
                continue
            raise
        (running if name.startswith("running.") else waiting).append(ticket)
    if action == "room":
        print(json.dumps(snapshot(running, waiting, cpu, mb, sample, int(sampled), pressure, quiet)))
        return 0
    current = None
    if action != "status":
        cores, gb, kind, key, scalable, cs, gs = spec.split()
        current = next((w for w in waiting if w.pid == int(me)), None)
        if not current:
            seq = max((w.seq for w in waiting), default=0) + 1
            current = Ticket(int(me), int(cores), int(gb), owner, project, now, int(scalable), seq, cs, gs)
            waiting.append(current)
    age = setting("MAX_WAIT_SECS", 1200)

    def priority(w):
        if now - w.stamp >= age:
            return 0, w.seq
        return (1 if first != "off" and w.project == first else 2), w.seq

    waiting.sort(key=priority)
    cap, memory = budget(cpu, mb)
    solo = next((r for r in running if r.alone), None)
    front = waiting[0] if waiting else None
    # Only backfill while the heavy head cannot possibly run. Stop at its
    # age limit so repeated arrivals cannot keep the queue from draining.
    if (front and solo and len(running) == 1 and solo.stamp < int(sampled) - FRESH
            and now - front.stamp < age):
        front = next((w for w in waiting if w.light(cap, memory)), front)
    if action == "status":
        print(f"capacity {cpu} cores, {mb} MB (0 unknown), {sample}, first={first}")
        for r in running:
            print("running", r.summary(), "alone" if r.alone else "shared", "for", r.elapsed(now))
    for w in waiting:
        if current and w is not current:
            continue
        head = waiting[0]
        reason = quiet
        if not reason and w is not head and w is not front:
            blocker = front if w.light(cap, memory) else head
            reason = (f"behind {blocker.owner} pid={blocker.pid} project={blocker.project} "
                      f"waiting {blocker.elapsed(now)}")
        state = "waiting"
        workers = 0
        if not reason:
            state, workers, reason = decide(w, running, cpu, mb, sample, int(sampled), pressure)
        if solo and reason and not quiet:
            reason += f", held by {solo.owner} pid={solo.pid} for {solo.elapsed(now)}"
        impossible = ((w.cpu_source == "explicit" and w.cores > cap) or
                      (w.mem_source == "explicit" and mb and w.gb * 1024 > memory))
        if impossible:
            reason = f"request exceeds capacity after reserve ({cap} cores, {memory} MB)"
            if action == "run":
                print("heavy:", reason, file=sys.stderr)
                return 2
        verdict = "wait, " + reason if reason else "run"
        if workers and not reason:
            verdict += " with 1 worker" if workers == 1 else f" with {workers} workers"
        if state == "alone" and not reason:
            verdict += " alone"
        elif solo and not reason:
            verdict += f" alongside {solo.owner} pid={solo.pid} running for {solo.elapsed(now)}"
        if action == "status":
            print(f"waiting {w.summary()} for {w.elapsed(now)}: {verdict}")
        elif action in ("where", "compare"):
            description = f"{kind} project={project}, {cores} cores ({cs}), {gb} GB ({gs}): {verdict}"
            print(description if action == "where" else json.dumps(dict(fits=not reason, description=description)))
        else:
            print(state, f"{w.seq:012d}", workers, reason)
    return 0


def tree_usage(text, root):
    children, usage = {}, {}
    for line in text.splitlines():
        try:
            pid, parent, pct, rss = line.split()[:4]
            children.setdefault(int(parent), []).append(int(pid))
            usage[int(pid)] = float(pct), int(rss)
        except ValueError:
            continue
    todo, seen = [root], set()
    pct = rss = 0
    while todo:
        pid = todo.pop()
        if pid in seen or pid not in usage:
            continue
        seen.add(pid)
        pct += usage[pid][0]
        rss += usage[pid][1]
        todo.extend(children.get(pid, ()))
    return math.ceil(pct / 100), math.ceil(rss / 1024)


class Sampler:
    """The waiter never sleeps for a sample. Only ps runs outside this process."""
    def __init__(self, pid, directory):
        self.pid = pid
        self.ticket = directory / f"running.{os.getpid()}"
        self.stop = threading.Event()
        self.launch = threading.Lock()
        self.ps = None
        self.peak = (0, 0)

    def handoff(self, text):
        # Preserve the claim even if the supervisor itself is killed. Get the
        # child's birth from the same UTC snapshot as the first measurement.
        if self.ticket is None or os.name == "nt":
            return
        for line in text.splitlines():
            cols = line.split(None, 4)
            if len(cols) != 5 or cols[0] != str(self.pid):
                continue
            ticket, self.ticket = self.ticket, None
            try:
                _, _, claim = ticket.read_text(encoding="ascii").split("\n", 2)
                with tempfile.NamedTemporaryFile("w", dir=ticket.parent, delete=False) as out:
                    out.write(f"{self.pid}\n{cols[4].strip()}\n{claim}")
                os.replace(out.name, ticket)
            except (OSError, ValueError):
                pass
            return

    def sample(self):
        while not self.stop.is_set():
            try:
                # Serialize only the spawn with shutdown, never the read or sleep.
                with self.launch:
                    if self.stop.is_set():
                        return
                    self.ps = subprocess.Popen(
                        ["ps", "-axo", "pid=,ppid=,%cpu=,rss=,lstart="], stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                        env=dict(os.environ, LC_ALL="C", TZ="UTC0"))
                try:
                    data = self.ps.communicate(timeout=2)[0]
                except subprocess.TimeoutExpired:
                    self.ps.kill()
                    self.ps.communicate()
                    return
                if not self.stop.is_set() and not self.ps.returncode:
                    text = data.decode("ascii", "replace")
                    self.handoff(text)
                    sample = tree_usage(text, self.pid)
                    self.peak = tuple(map(max, self.peak, sample))
            except (OSError, ValueError, OverflowError):
                return
            self.stop.wait(5)

    def finish(self):
        self.stop.set()
        with self.launch:
            if self.ps is not None and self.ps.returncode is None:
                try:
                    self.ps.kill()
                except OSError:
                    pass
        return self.peak


def memory_pressure(unknown=False):
    try:
        if sys.platform == "darwin":
            p = subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=.3)
            return int(p.stdout) >= 2 if p.returncode == 0 else unknown
        fields = dict(re.findall(r"^(MemTotal|MemAvailable):\s+(\d+)",
                                 Path("/proc/meminfo").read_text(encoding="utf-8"), re.M))
        return int(fields["MemAvailable"]) * 20 < int(fields["MemTotal"])
    except (OSError, KeyError, ValueError, subprocess.TimeoutExpired):
        return unknown


def save(directory, row):
    path = directory / "history.jsonl"
    with (directory / "history.lock").open("ab") as lock:
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        rows = history(path)
        matching = [r for r in rows if r["hash"] == row["hash"]]
        if len(matching) == 50:
            rows.remove(matching[0])
        rows.append(row)
        with tempfile.NamedTemporaryFile("w", dir=directory, delete=False) as out:
            for r in rows[-LIMIT:]:
                out.write(json.dumps(r, separators=(",", ":")) + "\n")
        os.replace(out.name, path)


def record(directory, spec, seconds, code, peak, workers):
    cores, gb, kind, key, _, _, _ = spec.split()
    state = "finished"
    if code == 137 and memory_pressure():
        state = "memory_kill"
    elif code:
        state = "failed"
    c, mb = peak
    if state == "memory_kill":
        mb = max(mb, int(gb) * 1024) + 1024
        print(f"heavy: killed under memory pressure (137), next estimate "
              f"{math.ceil(mb / 1024)} GB before budget limits. No retry.", file=sys.stderr)
    elif workers or not usable(kind, code) or not mb:
        return
    save(directory, dict(hash=key, kind=kind, cores=max(1, c), mb=mb,
                         seconds=math.ceil(seconds), exit=code))


def shares_foreground(pid):
    # The controlling terminal can still signal a pipeline with redirected I/O.
    if not hasattr(os, "tcgetpgrp"):
        return False
    try:
        try:
            foreground = os.tcgetpgrp(0)
        except OSError:
            with open("/dev/tty", "rb", buffering=0) as tty:
                foreground = os.tcgetpgrp(tty.fileno())
        return foreground == os.getpgrp() == os.getpgid(pid)
    except OSError:
        return False


class GroupInterrupt:
    """Ask a tty group member whether it also received the interrupt."""

    def __init__(self):
        self.peer = None
        if not shares_foreground(os.getpid()) or signal.getsignal(signal.SIGINT) == signal.SIG_IGN:
            return
        try:
            self.peer = subprocess.Popen(
                [sys.executable, "-I", str(Path(__file__).with_name("load_interrupt.py"))],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
            if self.read(1) != b"R":
                self.close()
        except (OSError, ValueError):
            self.close()

    def read(self, timeout):
        stream = self.peer.stdout
        if select.select([stream], [], [], timeout)[0]:
            return os.read(stream.fileno(), 1)
        return b""

    def broadcast(self):
        if self.peer is None:
            return False
        try:
            # The terminal signals the group one process at a time. Let the peer get its copy.
            time.sleep(.02)
            os.write(self.peer.stdin.fileno(), b"?")
            reply = self.read(.2)
            if reply in (b"G", b"D"):
                return reply == b"G"
        except (OSError, ValueError):
            pass
        # A lost or stopped peer must never swallow a direct cancellation.
        self.close()
        return False

    def close(self):
        peer, self.peer = self.peer, None
        if peer is not None:
            peer.stdin.close()
            peer.stdout.close()
            try:
                peer.wait(timeout=.2)
            except subprocess.TimeoutExpired:
                peer.kill()
                peer.wait()


def execute(directory, spec, workers, argv):
    env = os.environ.copy()
    if workers:
        for name in classify(argv)[1]:
            env.setdefault(name, str(workers))
    if classify(argv)[0] == "gate":
        env["OSRC_CONFORMANCE_ADMITTED"] = "1"
    child = None
    pending = []

    def forward(sig, frame):
        if child is None:
            pending.append(sig)
        elif child.returncode is None:
            if sig == signal.SIGINT and interrupts.broadcast() and shares_foreground(child.pid):
                return
            if sig == getattr(signal, "SIGQUIT", None) and shares_foreground(child.pid):
                return
            try:
                os.kill(child.pid, sig)
            except ProcessLookupError:
                pass

    for name in ("SIGINT", "SIGTERM", "SIGHUP", "SIGQUIT", "SIGUSR1", "SIGUSR2"):
        sig = getattr(signal, name, None)
        if sig and signal.getsignal(sig) != signal.SIG_IGN:
            signal.signal(sig, forward)
    interrupts = GroupInterrupt()
    if signal.SIGINT in pending:
        # A broadcast during helper startup could not have reached the
        # command yet. Consume that observation before replaying the signal.
        interrupts.broadcast()
    start = time.monotonic()
    try:
        child = subprocess.Popen(argv, env=env, close_fds=False)
    except OSError as exc:
        interrupts.close()
        print("heavy: cannot start command:", exc.strerror, file=sys.stderr)
        return 127 if isinstance(exc, FileNotFoundError) else 126
    for sig in pending:
        forward(sig, None)
    sampler = Sampler(child.pid, directory)
    try:
        threading.Thread(target=sampler.sample, daemon=True).start()
    except RuntimeError:
        pass
    usage = None
    if hasattr(os, "wait4"):
        _, status, usage = os.wait4(child.pid, 0)
        child.returncode = -os.WTERMSIG(status) if os.WIFSIGNALED(status) else os.WEXITSTATUS(status)
    else:
        child.wait()
    elapsed = time.monotonic() - start
    c, mb = sampler.finish()
    interrupts.close()
    # Very short runs can finish before the first snapshot.
    if usage:
        unit = 1048576 if sys.platform == "darwin" else 1024
        mb = max(mb, math.ceil(usage.ru_maxrss / unit))
        if elapsed < FRESH:
            c = max(c, math.ceil((usage.ru_utime + usage.ru_stime) / max(elapsed, .001)))
        elif not c and not sampler.peak[1]:
            mb = 0  # A long run with no usable snapshot must not train on a single process.
    rc = child.returncode
    try:
        record(directory, spec, elapsed, rc if rc >= 0 else 128 - rc, (c, mb), workers)
    except (OSError, ValueError):
        pass
    if rc < 0:
        if -rc not in (signal.SIGKILL, signal.SIGSTOP):
            signal.signal(-rc, signal.SIG_DFL)
        os.kill(os.getpid(), -rc)
        return 128 - rc
    return rc


def main(op, *args):
    if op == "places":
        places(*args)
        return 0
    if op == "idle":
        print(idle(int(args[0])))
        return 0
    directory = Path(args[0])
    if op == "size":
        print(*size(directory, int(args[1]), int(args[2]), args[3], args[4], args[5:]))
        return 0
    if op == "plan":
        return plan(directory, *args[1:])
    if op == "exec":
        return execute(directory, args[1], int(args[2]), list(args[3:]))
    return 2


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.stdin.reconfigure(encoding="utf-8")
    try:
        sys.exit(main(*sys.argv[1:]))
    except (OSError, ValueError, IndexError):
        sys.exit("heavy: cannot read the local load plan")
