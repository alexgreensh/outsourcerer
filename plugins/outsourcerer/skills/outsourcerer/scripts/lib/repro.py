"""Choose a product check from data, then collect fresh evidence at immutable revisions."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import platform
import re
import secrets
import signal
import sys
import time
from types import SimpleNamespace

LIB = Path(__file__).resolve().parent
sys.path.insert(0, str(LIB))
import drive
import repro_draft as drafts
import repro_report as reports
from drive_map import git, revision, read_map, check_launcher

BUDGET = 480
PROBES = 6
OUTCOMES = {"reproduced": "reproduced", "fixed": "already fixed", "unseen": "cannot reproduce",
            "questions": "needs information", "incomplete": "could not check"}


def save(path, data):
    tmp = path.with_suffix(".new")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="ascii")
    tmp.replace(path)


@contextmanager
def checkout(folder, root, sha):
    # A local shared clone owns its worktree metadata. A hard crash leaves no registration
    # or branch in the captain's repository. Never inherit the source's checkout hooks.
    with drive.scratch(folder) as tmp:
        tree = tmp / "tree"
        git("clone", "--local", "--shared", "--no-checkout", "--no-tags", "--",
            str(root), str(tree))
        git("-C", str(tree), "-c", "core.hooksPath=" + str(tmp / "no-hooks"),
            "checkout", "--detach", "--quiet", sha)
        old = Path.cwd()
        try:
            os.chdir(tree)
            if revision("HEAD") != sha or git("status", "--porcelain"):
                raise ValueError("Expected a clean pinned worktree")
            yield tree, tmp
        finally:
            os.chdir(old)


def matches(check, row):
    entry = check["entry"]
    steps = entry["steps"] if entry["proof"] else entry["steps"][:-1]
    step = (entry["proof"] or entry["steps"])[-1]
    cause = check["symptom"]
    # Drive prefixes the reason with the last successful interaction.
    last = ""
    for op, *args in steps:
        if op in ("click", "type", "press", "reload"):
            last = {"click": "Clicked", "type": "Typed in", "press": "Pressed",
                    "reload": "Reloaded"}[op] + " " + " ".join(args[:1]) + ". "
    reason = row.get("reason", "")
    if cause == "console":
        return reason == last + "Expected no console error" and bool(row["console"])
    target = step[1] if len(step) > 1 else ""
    goal = {"click": "to click", "type": "to type in", "wait for text": "text"}.get(step[0], step[0][7:])
    prefix = last + f"Expected {goal} {target!r}. "
    if not reason.startswith(prefix):
        return False
    problem = reason[len(prefix):]
    if cause == "overflow":
        return problem.startswith(("Content extends ", "Off screen: "))
    if cause == "covered":
        return problem.startswith(target + " is covered by ")
    return problem == {"missing": "Cannot find " + target, "still visible": target + " is still visible",
                       "disabled": target + " disabled", "off screen": target + " is off screen"}.get(cause)


def replay(tree, scratch, evidence, sha, check, deadline):
    stop = min(deadline, time.monotonic() + drive.RUN_SECONDS)
    check_launcher(tree, sha, check["start"])
    site = scratch / "site"
    site.mkdir()
    entry = check["entry"]
    with drive.browser(scratch, stop) as (chrome, page):
        with drive.server(site, check["start"], entry.get("seed", "empty"), stop) as (app, url, key):
            def healthy():
                drive.left(stop)
                drive.alive(chrome, "Browser")
                drive.alive(app, "Server")

            browser = page.call("Browser.getVersion", stop)["product"]
            row = drive.drive_one(page, entry, url, key, healthy, stop, evidence)
            healthy()
            return dict(row, browser=browser)


def reported(version, base):
    if not version:
        return None
    # Resolve only local release names or literal commit IDs already in base history.
    sha = git("rev-parse", "--verify", "refs/tags/" + version + "^{commit}", optional=True)
    if not sha and re.fullmatch("[0-9a-f]{7,64}", version):
        sha = revision(version)
    if not sha or git("merge-base", sha, base) != sha:
        raise ValueError("Reported version is unavailable in local base history")
    return sha


def locate(old, base, attempt):
    """A bounded search on the first-parent path. Never move refs or enter git bisect."""
    path = git("rev-list", "--first-parent", "--max-count=65", old + ".." + base).splitlines()
    if not path or len(path) > 2 ** PROBES or git("rev-parse", path[-1] + "^1") != old:
        return {"commit": None, "release": "unknown", "note": "Outside the first-parent search window"}
    path.reverse()
    lo, hi = -1, len(path) - 1
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if attempt(path[mid], "history"):
            lo = mid
        else:
            hi = mid
    fix = path[hi]
    tags = git("tag", "--contains", fix, "--merged", base).splitlines()
    releases = sorted(t for t in tags if re.fullmatch(r"v?\d+\.\d+(?:\.\d+)?", t))
    return dict(commit=fix, previous=path[lo] if lo >= 0 else old,
                release="tagged" if releases else "no local release tag", tags=releases)


def run(source, ref, folder, previous=None, model=None):
    started = time.monotonic()
    deadline = started + BUDGET
    record = dict(id=folder.name, source=source, ref=ref, cwd=str(Path.cwd()), resumed_from=previous,
                  states=[], attempts=[],
                  system=dict(os=platform.system(), release=platform.release(), cpu=platform.machine(),
                              python=platform.python_version()))
    path = folder / "result.json"

    def transition(state):
        record["states"].append(state)
        record["seconds"] = round(time.monotonic() - started, 2)
        save(path, record)

    def attempt(sha, role):
        drive.left(deadline)
        attempts = record["attempts"]
        if len(attempts) >= 4 + PROBES:
            raise ValueError("Attempt limit reached")
        evidence = folder / ("attempt-" + str(len(attempts) + 1))
        evidence.mkdir()
        item = dict(commit=sha, role=role)
        attempts.append(item)
        save(path, record)
        with checkout(folder, root, sha) as (tree, scratch):
            row = replay(tree, scratch, evidence, sha, check, deadline)
        item.update(row)
        save(path, record)
        if row["id"] != check["entry"]["id"] or row["result"] not in ("passed", "failed"):
            raise ValueError("Driver could not finish the check")
        shot = evidence / (row["id"] + ".png")
        if row.get("screenshot") != str(shot) or not shot.is_file() or shot.is_symlink() or not shot.stat().st_size:
            raise ValueError("Missing driver evidence")
        if row["result"] == "failed":
            if "drafted_by" in check:
                # A wait and the final assertion can have identical failure messages.
                if row.get("failed_step") != len(check["entry"]["steps"]) + 1:
                    raise ValueError("A step before the drafted expectation failed")
            elif not matches(check, row):
                raise ValueError("A different step or symptom failed")
        return row["result"] == "failed"

    transition("reading")
    try:
        if os.environ.get("OSRC_REPRO_REFUSAL"):
            raise ValueError(os.environ["OSRC_REPRO_REFUSAL"])
        root = Path(git("rev-parse", "--show-toplevel")).resolve()
        base = revision(ref)
        record.update(repo=str(root), base=base)
        record["system"]["git"] = git("--version")
        text = reports.unpack(reports.read(source), record)
        transition("selecting")
        check = None
        if text and text.strip():
            doc, entries = read_map(SimpleNamespace(entries=[], changed=None, list=True), base, {})
            check = reports.select(text, entries, record.get("job"))
            if not check and model:
                transition("drafting")
                with checkout(folder, root, base) as (_, scratch):
                    check = drafts.draft(scratch, model, text, doc, deadline)
                if check and not drafts.known(check, base):
                    check = None
                    record["reason"] = "The product never mentions the drafted text, so its absence proves nothing."
        if not check:
            record["draft"] = reports.QUESTIONS
            if not model:
                record["hint"] = "Use --model ID to have a worker draft a check."
            elif "drafting" in record["states"]:
                record.setdefault("reason", "The report does not name the drafted target or symptom.")
            transition("questions")
        else:
            if "drafted_by" in check:
                record["review"] = drafts.REVIEW
            check.update(start=doc["start"], base=base)
            record["check"] = check
            save(folder / "check.json", check)
            transition("replaying")
            count = sum(attempt(base, "base") for _ in range(2))
            if count:
                record["frequency"] = "sometimes, 1 of 2" if count == 1 else "2 of 2"
                if count == 1 and "drafted_by" in check:
                    raise ValueError("The drafted expectation failed only once")
                transition("reproduced")
            else:
                old = reported(record.get("version"), base)
                failures = sum(attempt(old, "reported") for _ in range(2)) if old and old != base else 0
                if failures == 2:
                    record["fix"] = locate(old, base, attempt)
                    transition("fixed")
                elif failures:
                    record["frequency"] = "reported version only: sometimes, 1 of 2"
                    raise ValueError("An intermittent old failure does not establish a fix")
                else:
                    transition("unseen")
        drive.left(deadline)
        if revision(ref) != base:
            raise ValueError("Base moved during the run. Retry against the new head")
    except (Exception, KeyboardInterrupt) as error:
        record["reason"] = str(error)[:400] or "Cancelled"
        transition("incomplete")
    record["result"] = OUTCOMES[record["states"][-1]]
    transition("recorded")
    return record


def prior(root, name):
    if not re.fullmatch("[0-9a-f]{24}", name):
        raise ValueError("Invalid run id")
    folder = root / name
    data = json.loads((folder / "result.json").read_text(encoding="ascii"))
    current = str(Path(git("rev-parse", "--show-toplevel")).resolve())
    same = data["repo"] == current if "repo" in data else data.get("cwd") == str(Path.cwd())
    if data["id"] != name or not same:
        raise ValueError("Choose a run in this checkout")
    return data


def hold(root, name):
    record = prior(root, name)
    spec = json.loads((root / name / "check.json").read_text(encoding="ascii"))
    if (record.get("result") != "reproduced" or record["states"][-1] != "recorded"
            or record["check"] != spec or revision(record["ref"]) != spec["base"]):
        raise ValueError("Choose a completed reproduction on the current base")
    job = spec["entry"]["id"]
    if not re.fullmatch("[a-z][a-z0-9_-]{0,63}", job):
        raise ValueError("Invalid saved check")
    question = "Start work on this reproduced bug?"
    prompt = f"Read the attached driver steps and verify the repair with outsourcerer drive {job}."
    if "drafted_by" in spec:
        question = drafts.REVIEW + " " + question
        prompt = "Read the attached draft and verify the repair against its steps and final expectation."
    # A remembered answer must never auto-release a fresh reproduction.
    return dict(title=f"Repair {job} ({name})", shape="ship", state="held",
                spec=str(root / name / "check.json"), deps=[],
                prompt=prompt, hold=dict(reason=question, learn=False))


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer repro", allow_abbrev=False)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--file", metavar="REPORT")
    group.add_argument("--issue", metavar="OWNER/REPO#N")
    group.add_argument("--resume", metavar="ID")
    group.add_argument("--hold", metavar="ID", help="attach a reproduced check to a held task")
    parser.add_argument("--base", metavar="REF")
    parser.add_argument("--model", metavar="ID", help="draft a check only if no single map check matches")
    args = parser.parse_args()
    os.umask(0o077)
    for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY",
                "GIT_ALTERNATE_OBJECT_DIRECTORIES"):
        os.environ.pop(key, None)
    os.environ.update(GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="file")
    root = Path(os.environ["OSRC_HOME"]).resolve() / "repro"
    if args.hold:
        print(json.dumps(hold(root, args.hold)))
        return 0
    ref = args.base or "HEAD"
    if args.resume:
        data = prior(root, args.resume)
        source, ref = data["source"], args.base or data["ref"]
    elif args.file is not None:
        source = dict(file=os.path.abspath(args.file))
    else:
        source = dict(issue=args.issue)
    folder = root / secrets.token_hex(12)
    folder.mkdir(parents=True)
    for sig in (signal.SIGTERM, signal.SIGINT, getattr(signal, "SIGHUP", None)):
        if sig:
            signal.signal(sig, signal.default_int_handler)
    print("Repro run " + folder.name, file=sys.stderr, flush=True)
    if hasattr(signal, "alarm"):
        def expired(*_):
            raise TimeoutError("Reproduction deadline reached")
        signal.signal(signal.SIGALRM, expired)
        signal.alarm(BUDGET)
    try:
        result = run(source, ref, folder, args.resume, args.model)
    finally:
        if hasattr(signal, "alarm"):
            signal.alarm(0)
    print(json.dumps(result, indent=2))
    return 2 if result["result"] == "could not check" else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        sys.exit(main())
    except (Exception, KeyboardInterrupt) as exc:
        print(json.dumps(dict(result="could not check", reason=str(exc)[:400] or "Cancelled")))
        sys.exit(2)
