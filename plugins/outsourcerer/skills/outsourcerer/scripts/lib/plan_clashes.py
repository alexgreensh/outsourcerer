"""Preview overlapping finished builds. Cache clean results and conflicts by commit."""
import itertools
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)


def cached(path, compute):
    try:
        paths = json.loads(path.read_text(encoding="utf8"))
        if isinstance(paths, list) and all(isinstance(p, str) for p in paths):
            return paths
    except (OSError, ValueError):
        pass
    paths = compute()
    if paths is not None:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
            json.dump(paths, f)
        os.replace(f.name, path)
    return paths


def changed(repo, base, head):
    diff = git(repo, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z",
               base + "..." + head, "--")
    if not diff.returncode:
        return [os.fsdecode(p) for p in diff.stdout.split(b"\0") if p]


def combine(repo, left, right):
    result = git(repo, "merge-tree", "--write-tree", "--name-only", "-z", left, right)
    if result.returncode == 129:
        raise NotImplementedError
    if result.returncode == 0:
        return []
    if result.returncode == 1:
        # The tree id and unmerged names precede an empty field and Git's messages.
        names, sep, _ = result.stdout.partition(b"\0\0")
        files = names.split(b"\0")[1:]
        if sep and files:
            return [p.decode("utf8", "replace") for p in files]


def clashes(pd, tasks):
    builds = [(t["id"], t["head_sha"]) for t in tasks
              if t.get("state") == "done" and t.get("shape") == "ship"
              and re.fullmatch(r"t[0-9]+", t["id"])
              and re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", t.get("head_sha") or "")]
    if len(builds) < 2:
        return []
    plan = json.loads((pd / "plan.json").read_text(encoding="utf8"))
    repo = plan["repo"]
    base_ref = "refs/heads/" + plan["base_branch"] if plan.get("base_branch") else "HEAD"
    tip = git(repo, "rev-parse", "--verify", base_ref + "^{commit}")
    if tip.returncode:
        return []
    base = tip.stdout.decode().strip()
    cache = pd / "clashes"
    cache.mkdir(mode=0o700, exist_ok=True)
    by_path = {}
    for build in builds:
        head = build[1]
        paths = cached(cache / f"{base}-{head}.json", lambda: changed(repo, base, head))
        for name in paths or []:
            by_path.setdefault(name, []).append(build)
    pairs = {pair for group in by_path.values() for pair in itertools.combinations(group, 2)}
    warnings = []
    for (a, left), (b, right) in sorted(pairs):
        if left == right:
            continue
        key = f"{base}-{left}-{right}"
        files = cached(cache / (key + ".json"), lambda: combine(repo, left, right))
        if files:
            warnings.append(dict(base=base, tasks=[a, b], commits=[left, right], files=files))
    return warnings


if __name__ == "__main__":
    try:
        print(json.dumps(clashes(Path(sys.argv[1]), json.load(sys.stdin.buffer))))
    except (OSError, ValueError, KeyError, TypeError, NotImplementedError):
        print("[]")
