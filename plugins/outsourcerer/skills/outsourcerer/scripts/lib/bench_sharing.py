"""bench sharing: reserve whole groups before launch and score paired evidence."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
from math import comb
import os
from pathlib import Path
import random
import re
import signal
import subprocess
import sys
import time
import uuid

LIB = Path(__file__).resolve().parent
sys.path.insert(0, str(LIB))
import loop_guard as guard
from native_path import bash
from sharing_tasks import ARMS, KINDS, VARIANTS, exchange, fixture, parse, prompt, score

MODEL = "gpt-5.6-luna"
CALLS = 4  # Two workers, each drafting once and checking once, including reading.
SECONDS = 90
ROUNDS = 3  # Each fixed task repeats, because one lucky answer proves nothing.
MIN_PAIRS = len(VARIANTS) * ROUNDS
VERSION = 1


def schedule(seed, kinds):
    order = [[kind, v, arm, r] for kind in kinds for v in VARIANTS for arm in ARMS for r in range(ROUNDS)]
    random.Random(seed).shuffle(order)
    return order


def consistent(better, worse):
    """One-sided sign test at 5%: five wins to none pass, four to none could be luck."""
    n = better + worse
    return n > 0 and sum(comb(n, k) for k in range(better, n + 1)) * 20 <= 2 ** n


def verdict(solo, other):
    """Compare the same task and round with and without sharing."""
    base = {(r["variant"], r["round"]): r for r in solo}
    pairs = [(base[key], r) for r in other for key in [(r["variant"], r["round"])] if key in base]
    if len(pairs) < MIN_PAIRS or any(a["invalid"] or b["invalid"] for a, b in pairs):
        return "not enough to tell"
    def total(side, key):
        return sum(p[side][key] for p in pairs)
    def holds(key, sign):
        return consistent(sum((b[key] - a[key]) * sign > 0 for a, b in pairs),
                          sum((b[key] - a[key]) * sign < 0 for a, b in pairs))
    gain = total(1, "solved") - total(0, "solved")
    spread = total(1, "spread")
    solves_more = gain > spread and holds("solved", 1)
    saves = (gain == 0 and spread == 0 and holds("ms", -1)
             and total(0, "ms") > 0 and total(1, "ms") * 5 <= total(0, "ms") * 4)
    return "on for this kind of task" if total(1, "shown") and (solves_more or saves) else "off"


def report(run):
    print(f'{run["state"]}, reserved {run["reserved"]} dispatches, '
          f'{run["reserved"] - len(run["rows"]) * CALLS} unscored')
    for kind in run["kinds"]:
        done = {}
        for arm in ARMS:
            rows = done[arm] = [r for r in run["rows"] if r["kind"] == kind and r["arm"] == arm]
            counts = {key: sum(r[key] for r in rows)
                      for key in ("solved", "shown", "wrong", "spread", "invalid", "ms")}
            print(f'{kind} {arm} groups={len(rows)} solved={counts["solved"]}/{2*len(rows)} '
                  f'shown={counts["shown"]} wrong_shown={counts["wrong"]} '
                  f'spread={counts["spread"]} invalid={counts["invalid"]} worker_ms={counts["ms"]}')
        for arm in ARMS[1:]:
            print(kind, arm, verdict(done["solo"], done[arm]))


def save(root, run):
    temp = root / "run.new"
    with temp.open("w", encoding="ascii") as stream:
        json.dump(run, stream)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, root / "run.json")


@contextmanager
def exclusive(root):
    with (root / "run.lock").open("a+b") as lock:
        try:
            if os.name == "nt":
                import msvcrt
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except (BlockingIOError, PermissionError):
            raise BlockingIOError("This experiment is already running.") from None
        yield


def recover(root):
    for record in root.glob("call-*/delegate.json"):
        guard.reap(record.parent)


def finish_call(proc, directory, start, draft):
    answer = proc.communicate()[0]
    elapsed = round((time.monotonic() - start) * 1000)
    job = guard.job_id(directory, "delegate")
    code = directory / ("exit-" + job)
    if (directory / ("timeout-" + job)).exists():
        raise ValueError("Worker timed out.")
    if proc.returncode or not code.exists() or code.read_text(encoding="utf-8").strip() != "0":
        raise ValueError("Worker or launch gate failed. Check the dispatch diagnostics.")
    return parse(answer.decode("utf-8", "replace"), draft), elapsed


def pair(root, start_at, prompts, draft, args):
    # Use the existing process guard for deadlines, cancellation and crash recovery.
    children = []
    env = dict(os.environ, OSRC_HOME=str(args.home), OSRC_FALLBACK="0", OSRC_FAILOVER_MAX="0",
               OSRC_NO_AUTODETACH="1", OSRC_FORCE_AUTODETACH="0", OSRC_STREAM="0")
    # A configured engine can own its model catalog and reinterpret a native model ID.
    for name in ("OSRC_SOURCED", "OSRC_JOB_DIR", "OSRC_JOB_TOKEN", "OSRC_SPEND_OK",
                 "OSRC_PROVIDER", "OUTSOURCERER_PROVIDER", "OSRC_PROVIDER_EXPLICIT",
                 "OSRC_PROVIDER_ARG", "OSRC_PROVIDER_INJECTED"):
        env.pop(name, None)
    command = [bash(), args.script, "run", "--foreground", "--no-advise", "-m", MODEL, "--effort", "low"]
    if args.spend_ok:
        command.append("--spend-ok")
    if args.cloud_ack:
        command.append("--cloud-ack")
    for cap in args.cap:
        command.extend(["--cap", cap])
    with ThreadPoolExecutor(max_workers=2) as pool:
        try:
            for i, brief in enumerate(prompts):
                args.check()
                directory = root / f"call-{start_at+i}"
                work = directory / "work"
                work.mkdir(parents=True)
                (directory / "pid").write_text(str(os.getpid()), encoding="utf-8")
                (directory / "attempt").write_text("1", encoding="utf-8")
                start = time.monotonic()
                proc = subprocess.Popen(
                    [sys.executable, "-I", "-B", str(LIB / "loop_guard.py"), "run",
                     str(directory), "delegate", str(os.getpid()), str(SECONDS), *command, brief],
                    cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, env=env)
                children.append((directory, pool.submit(finish_call, proc, directory, start, draft)))
            while True:
                args.check()
                if all(f.done() for _, f in children):
                    break
                for _, f in children:
                    if f.done():
                        f.result()
                time.sleep(.05)
            answers, times = zip(*(f.result() for _, f in children))
            return answers, sum(times)
        finally:
            for directory, future in children:
                if not future.done():
                    (directory / ("cancel-" + guard.job_id(directory, "delegate"))).touch()


def group(root, spec, start_at, args):
    kind, variant, arm, repeat = spec
    tasks = [fixture(kind, variant, i) for i in range(2)]
    first = [prompt(kind, t, i, arm) for i, t in enumerate(tasks)]
    drafts, before = pair(root, start_at, first, True, args)
    messages = exchange(tasks, drafts, arm)
    second = [prompt(kind, t, i, arm, drafts[i], messages[i]) for i, t in enumerate(tasks)]
    finals, after = pair(root, start_at + 2, second, False, args)
    return dict(kind=kind, variant=variant, arm=arm, round=repeat, drafts=drafts, messages=messages,
                finals=finals, ms=before + after, **score(tasks, drafts, messages, finals))


def execute(root, run, args):
    def check():
        if args.interrupted or (root / "cancel").exists():
            raise KeyboardInterrupt

    args.check = check
    if run["state"] in ("finished", "stopped"):
        report(run)
        return 0
    if not args.cancel and args.budget < run["reserved"]:
        raise ValueError("Budget is cumulative. It cannot be below the existing reservation.")
    rc = 0
    try:
        recover(root)
        check()
        run["budget"] = args.budget
        run["caps"] = list(dict.fromkeys(run["caps"] + args.cap))
        args.cap = run["caps"]
        run["state"] = "running"
        save(root, run)
        while len(run["rows"]) < len(run["order"]):
            check()
            start_at = run["reserved"]
            if start_at + CALLS > args.budget:
                run["state"] = "paused_at_budget"
                break
            spec = run["order"][len(run["rows"])]
            run["reserved"] += CALLS
            save(root, run)
            print(f'Group {len(run["rows"])+1}/{len(run["order"])}', *spec, flush=True)
            row = group(root, spec, start_at, args)
            run["rows"].append(row)
            save(root, run)
        else:
            run["state"] = "finished"
    except KeyboardInterrupt:
        run["state"] = "stopped"
        rc = 130 if args.interrupted else 0
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        run["state"] = "failed"
        print(f"bench sharing: {exc}", file=sys.stderr)
        rc = 1
    save(root, run)
    report(run)
    return rc


def main(argv):
    parser = argparse.ArgumentParser(prog="bench sharing", allow_abbrev=False)
    parser.add_argument("--run", action="store_true")
    parser.add_argument("--budget", type=int, help="cumulative ceiling in worker dispatches")
    parser.add_argument("--kind", choices=KINDS)
    parser.add_argument("--seed", type=int)
    parser.add_argument("--cap", action="append", default=[])
    parser.add_argument("--cloud-ack", action="store_true")
    parser.add_argument("--spend-ok", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--resume", metavar="ID")
    mode.add_argument("--cancel", metavar="ID")
    args = parser.parse_args(argv[2:])
    args.script, args.home = argv[0], Path(argv[1]).resolve()
    if args.cancel and args.run:
        parser.error("--cancel cannot launch workers")
    if args.run and (args.budget is None or args.budget <= 0):
        parser.error("--run requires --budget with a positive dispatch count")
    rid = args.resume if args.resume is not None else args.cancel
    parent = args.home / "bench" / "sharing"
    os.umask(0o077)
    if rid is not None:
        if not re.fullmatch("[0-9a-f]{16}", rid) or args.kind or args.seed is not None:
            parser.error("use the saved ID alone to restore the original tasks and seed")
        root = parent / rid
        if not (root / "run.json").is_file():
            parser.error("unknown run ID")
        if args.cancel:
            (root / "cancel").touch()
    else:
        root = parent / uuid.uuid4().hex[:16]
    if args.run:
        root.mkdir(parents=True, exist_ok=bool(rid))
    if not rid:
        seed = 1229 if args.seed is None else args.seed
        kinds = [args.kind] if args.kind else list(KINDS)
        run = dict(version=VERSION, seed=seed, kinds=kinds, model=MODEL, order=schedule(seed, kinds),
                   state="planned", rows=[], reserved=0, caps=[])
    else:
        run = json.loads((root / "run.json").read_bytes())
        if run["version"] != VERSION or run["model"] != MODEL or run["order"] != schedule(run["seed"], run["kinds"]):
            parser.error("saved design differs from this bench version")
    count = len(run["order"])
    remaining = count - len(run["rows"])
    print(f'Model {MODEL} low, seed {run["seed"]}, arms: solo, sharing, sharing without plan goal (no-goal).')
    print(f'{len(run["kinds"]) * MIN_PAIRS} groups per arm, four dispatches per group '
          f'({CALLS * SECONDS} worker seconds maximum).')
    print(f'{count} groups, {remaining} left. Expected plan use for remaining work: {remaining*CALLS} '
          f'dispatches, about {remaining} minutes assuming 30 s per call in pairs, '
          f'{SECONDS} s limit per call including reads. Plan percentage varies.')
    if not args.run and not args.cancel:
        print("Dry run. Add --run --budget CALLS to dispatch.")
        report(run)
        return 0
    print("Run ID", root.name, flush=True)
    args.interrupted = False

    def interrupt(*_):
        args.interrupted = True

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupt)
    try:
        with exclusive(root):
            if rid:
                run = json.loads((root / "run.json").read_bytes())
            return execute(root, run, args)
    except BlockingIOError:
        if not args.cancel:
            raise
        print("Cancellation requested. The active runner stops its workers.")
        report(run)
        return 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        sys.exit(main(sys.argv[1:]))
    except (KeyError, OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"bench sharing: {exc}")
