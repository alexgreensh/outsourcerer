"""Trusted map selection, closed step vocabulary and Mission Control fixtures."""
import fnmatch
import json
import os
from pathlib import Path
import re
import subprocess
import time

MAP = ".outsourcerer/product-map.json"
ARITY = {"open": 1, "click": 1, "type": 2, "press": 1, "wait for text": 1,
         "resize": 2, "reload": 0, "expect text": 1, "expect visible": 1,
         "expect not visible": 1, "expect no console error": 0,
         "expect nothing overflows sideways": 0}


def git(*args, optional=False):
    p = subprocess.run(["git", "--no-replace-objects", *args], stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, timeout=5, stdin=subprocess.DEVNULL)
    if p.returncode and not optional:
        raise ValueError("Cannot read checkout or revision with git " + args[0])
    return p.stdout.decode("utf-8", "surrogateescape").rstrip("\n") if not p.returncode else ""


def revision(ref):
    if not ref or ref.startswith("-"):
        raise ValueError("Expected a base revision")
    return git("rev-parse", "--verify", ref + "^{commit}")


def trusted(root, changed, pin):
    # The proof hook supplies its already resolved SHA. In a worker the caller
    # may narrow the diff, but cannot replace the lane's saved map source.
    if pin:
        if not re.fullmatch("[0-9a-f]{40}|[0-9a-f]{64}", pin):
            raise ValueError("No trusted proof base for this lane")
        return revision(pin), "proof base"
    branch = git("symbolic-ref", "-q", "--short", "HEAD", optional=True)
    if changed:
        sha = revision(changed)
        refs = git("for-each-ref", "--contains", sha, "--format=%(refname)",
                   "refs/heads", "refs/remotes").splitlines()
        if not any(r != "refs/heads/" + branch for r in refs):
            raise ValueError("Choose a base outside this lane's own history")
        return sha, "base"
    upstream = git("symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD", optional=True)
    if upstream and branch != upstream[len("origin/"):]:
        return revision(upstream), "base"
    if not upstream and branch not in ("main", "master"):
        for name in ("main", "master"):
            if git("rev-parse", "--verify", "refs/heads/" + name, optional=True):
                return revision("refs/heads/" + name), "base"
    if (not branch or (hasattr(os, "getuid") and root.stat().st_uid != os.getuid())
            or git("status", "--porcelain", "--untracked-files=normal")):
        raise ValueError("Choose a trusted base with --changed BASE or use a clean owned checkout")
    return revision("HEAD"), "clean checkout"


def strings(items):
    return isinstance(items, list) and items and all(
        isinstance(x, str) and x.strip() and "\0" not in x for x in items)


def validate(doc):
    if not isinstance(doc, dict) or doc.keys() - {"start", "root", "shared", "entries"}:
        raise ValueError("Unknown map fields")
    if not strings(doc.get("start")) or not any("{port}" in s for s in doc["start"]):
        raise ValueError("start needs an argument list with {port}")
    if not isinstance(doc.get("root", ""), str) or ("shared" in doc and not strings(doc["shared"])):
        raise ValueError("Expected a source root and shared path patterns")
    entries = doc.get("entries")
    if not isinstance(entries, list) or not entries:
        raise ValueError("No entries in product map")
    seen = set()
    for e in entries:
        if not isinstance(e, dict) or e.keys() - {"id", "what", "where", "steps", "proof", "paths", "seed"}:
            raise ValueError("Unknown entry fields")
        key = e.get("id")
        if (not strings([key, e.get("what"), e.get("where")]) or not strings(e.get("paths"))
                or not re.fullmatch(r"[a-z][a-z0-9_-]{0,63}", key) or key in seen
                or e.get("seed", "empty") not in ("mission-control", "choices", "empty", "hub-empty")):
            raise ValueError("Invalid or repeated entry " + str(key))
        seen.add(key)
        for group in ("steps", "proof"):
            if not isinstance(e.get(group), list) or not e[group]:
                raise ValueError(key + " needs " + group)
            for step in e[group]:
                if (not isinstance(step, list) or not step or not isinstance(step[0], str)
                        or ARITY.get(step[0]) != len(step) - 1
                        or (group == "proof" and not step[0].startswith("expect "))):
                    raise ValueError(key + " has an unknown step or proof")
                op, *args = step
                if op == "resize":
                    if not all(type(x) is int and 100 <= x <= 4096 for x in args):
                        raise ValueError("Invalid window size")
                elif args and not strings(args):
                    raise ValueError("Expected plain text in " + key)
                if op == "open" and not re.fullmatch(r"/(?!/)[^\s\\\x00-\x1f]*", args[0]):
                    raise ValueError("Open only a local path")
        if e["steps"][0][0] != "open":
            raise ValueError("Start with open")
    return entries


def select(doc, ids, changed):
    entries = validate(doc)
    missing = set(ids) - {e["id"] for e in entries}
    if missing:
        raise ValueError("Unknown entry " + ", ".join(sorted(missing)))
    if changed is None:
        return [e for e in entries if not ids or e["id"] in ids]
    return [e for e in entries if any(
        fnmatch.fnmatchcase(name, doc.get("root", "") + pat)
        for name in changed for pat in doc.get("shared", []) + e["paths"])]


def check_launcher(root, sha, argv):
    # A trusted argv must not silently pick up a replacement launch script.
    first = argv[0]
    if Path(first).name in ("bash", "sh", "python", "python3", "node"):
        first = next((s for s in argv[1:] if not s.startswith("-")), "")
    elif "/" not in first:
        return
    path = Path(first)
    if not first or path.is_absolute() or not path.is_file():
        return
    if ".." in path.parts or path.resolve() != root / path:
        raise ValueError("Refusing an indirect launcher path")
    name = path.as_posix()
    if (not git("ls-tree", sha, "--", name).startswith(("100644 blob ", "100755 blob "))
            or git("hash-object", "--no-filters", "--", name) != git("rev-parse", sha + ":" + name)):
        raise ValueError("Launch script differs from trusted base: " + name)


def read_map(args, pin, report):
    root = Path(git("rev-parse", "--show-toplevel")).resolve()
    os.chdir(root)
    sha, label = trusted(root, args.changed, pin)
    report["source"] = label + " " + sha
    if not git("ls-tree", sha, "--", MAP).startswith(("100644 blob ", "100755 blob ")):
        raise ValueError("No regular " + MAP + " at " + sha)
    doc = json.loads(git("show", sha + ":" + MAP))
    changed = None
    if args.changed:
        base = revision(args.changed)
        diff = git("diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", base, "--")
        changed = set((diff + git("ls-files", "--others", "--exclude-standard", "-z")).split("\0")) - {""}
    entries = select(doc, args.entries, changed)
    if entries and not getattr(args, "list", False):
        check_launcher(root, sha, doc["start"])
    return doc, entries


def seed(state, kind, key, worker_pid):
    if kind == "empty":
        return
    hub = state / "hub"
    hub.mkdir(mode=0o700)
    # Supply a new test key before startup. No need to read any user's hub link.
    (hub / "token").write_text(key, encoding="utf-8")
    now = int(time.time())
    iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
    windows = {"claude5h": {"left": 70, "renews_at": now + 10800},
               "claude7d": {"left": 45, "renews_at": now + 300000}}
    limits = [{"name": "Claude Code", "id": "claude", "state": "ok", "left": "45% left",
               "updatedAt": iso, "windows": windows}]
    (hub / "limits-cache.json").write_text(json.dumps([] if kind == "hub-empty" else limits), encoding="utf-8")
    if kind == "hub-empty":
        return
    # Like the hub rehearsal, use a live PID we own for the running lane.
    job = state / "jobs" / "job-alerts"
    job.mkdir(parents=True)
    (job / "pid").write_text(str(worker_pid) + "\n", encoding="utf-8")
    (job / "status").write_text("running\n", encoding="utf-8")
    if kind == "choices":
        from choice_inbox import publish
        meta = dict(id=job.name, cwd=str(state), provider="codex", model="Codex", lane="codex", verb="edit")
        (job / "meta.json").write_text(json.dumps(meta), encoding="utf-8")
        for title, undo in (("Archive old receipts", "no"), ("DeliveryAlerts" * 9, "yes"),
                            ("Keep a backup", "yes")):
            publish(job, dict(choice=title, undo=undo, why="Keep the inbox clear.",
                              rejected=[], touches=["Delivery alerts"], commit=None))
        return
    (job / "task_ref").write_text("Delivery alerts\n", encoding="utf-8")
    (job / "meta.json").write_text(json.dumps(dict(provider="codex", model="Codex", lane="codex", verb="edit")), encoding="utf-8")
    owner = state / "owners" / "parcel"
    owner.mkdir(parents=True)
    (owner / job.name).touch()
    tasks = [dict(id="T1", short="Delivery alerts", model="Codex", status="Building",
                  pct=40, note="Retrying late deliveries", branch="alerts"),
             dict(id="T2", short="Receipt formatting", status="Merged", pct=100, reviewer="Mira")]
    card = dict(name="Parcel delivery", status="building", reportedAt=iso,
                board=dict(updated=iso, tasks=tasks))
    decision = dict(id="D1", q="When should we send the digest?", options=["Friday", "Monday"],
                    status="wait", weight="High", askedAt=iso)
    for folder, data in (("projects", card), ("decisions", [decision])):
        (hub / folder).mkdir()
        (hub / folder / "parcel.json").write_text(json.dumps(data), encoding="utf-8")
