"""Prove job ownership without redirecting a build or replacing a user's claim."""
from collections import deque
import json
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_space as space
import disk_sweep as claims


def verified_worktree(home, owner, path, found, problems, *, lane=False):
    claims.condition("job:" + owner)
    problems.check_record(path)
    problems.check_root(path)
    source = found.get(path, {})
    if source.get("manifest") != "worktree" or source.get("owner") != owner:
        raise ValueError("no matching worktree manifest entry")
    identity = discovery.protect_path(home, path)
    job = home / "jobs" / owner
    if lane and not discovery.metadata(job):
        job = home / "loops" / owner
        if space.read_bytes(job / "state", 128).strip() != b"success":
            raise ValueError("loop still active or unverified")
    elif not claims.job_end(home, owner)[0]:
        raise ValueError("job still running")
    if job.resolve(strict=True) != job:
        raise ValueError("linked lane directory")
    receipt = json.loads(space.read_bytes(job / "worktree.json"))
    if (not isinstance(receipt, dict) or receipt.get("path") != str(path)
            or receipt.get("branch") != "outsourcerer/" + owner
            or discovery.identify(path)[0] != "worktree"
            or claims.git(path, "symbolic-ref", "-q", "HEAD") != "refs/heads/" + receipt["branch"]
            or Path(claims.git(path, "rev-parse", "--show-toplevel")) != path):
        raise ValueError("worktree receipt or branch changed")
    repo = path.parents[2]
    common = claims.git(repo, "rev-parse", "--git-common-dir")
    linked = claims.git(path, "rev-parse", "--git-common-dir")
    if (repo / common).resolve(strict=True) != (path / linked).resolve(strict=True):
        raise ValueError("worktree repository changed")
    return identity


def marked(home, root, *, watching=False):
    # Breadth first so a large source tree cannot bury a top-level target.
    pending = deque([root])
    device = discovery.protect_path(home, root)[0]
    while pending:
        claims.remaining()
        path = pending.popleft()
        try:
            if claims.folder(path)[0] != device or discovery.metadata(path / ".DO-NOT-DELETE"):
                continue
            kind, marker = discovery.identify(path)
            if kind == "build":
                yield path, marker
                continue
            if path != root and kind and (not watching or marker == "bare repository"):
                continue
            with os.scandir(path) as entries:
                for entry in entries:
                    claims.remaining()
                    if (not discovery.protected(entry.name) and not entry.name.startswith(".osrc-sweep-")
                            and entry.name != ".outsourcerer" and entry.is_dir(follow_symlinks=False)):
                        pending.append(Path(entry.path))
        except (OSError, ValueError):
            claims.remaining()


def claim_output(home, owner, worktree):
    root = claims.private(home / "disk-claims")
    found, problems = {}, discovery.Problems()
    discovery.recorded(home, found, problems)
    verified_worktree(home, owner, worktree, found, problems)
    if problems.journals:
        return
    reserved = discovery.Protection()
    for path, source in found.items():
        if "claim" in source:
            reserved.add(path)
    for path, marker in marked(home, worktree):
        if reserved.overlaps(path) or discovery.metadata(root / claims.journal_name(path)):
            continue
        identity = discovery.protect_path(home, path)
        with claims.locked(root / "ends.lock", wait=0):
            claims.register(home, path, "job output: " + marker, "job:" + owner, False,
                            adopt_identity=identity, worktree=worktree)


def check_watches(path, watched):
    protected = discovery.Protection()
    for root in watched:
        protected.add(root)
    if protected.overlaps(path):
        raise ValueError("watched output requires typed disk sweep on")


def check_scope(home, path, record, found, problems, watched):
    check_watches(path, watched)
    if record.get("build_dir") is True and path.parent == home / "builds":
        return
    if record.get("automatic") is not True or not record["until"].startswith("job:"):
        raise ValueError("hand or adopted claim requires typed disk sweep on")
    worktree = discovery.absolute(record["worktree"])
    if worktree not in path.parents:
        raise ValueError("outside recorded worktree")
    above = {str(p).casefold() for p in path.parents}
    if any("claim" in source and str(other).casefold() in above for other, source in found.items()):
        raise ValueError("inside another claim")
    owner = record["until"][4:]
    if verified_worktree(home, owner, worktree, found, problems) != record["worktree_identity"]:
        raise ValueError("worktree identity changed")
    if space.read_bytes(home / "jobs" / owner / "status", 128).strip() != b"done":
        raise ValueError("automatic output requires a successful job")
    # An ignored deliverable can be the only copy until the branch lands.
    repo = worktree.parents[2]
    _, tip, target = claims.branch_tips(repo, "outsourcerer/" + owner)
    if not claims.ancestor(repo, tip, target) or claims.git(worktree, "rev-parse", "HEAD") != tip:
        raise ValueError("automatic output requires a merged branch")
    if claims.git(worktree, "status", "--porcelain", "--untracked-files=normal", strict=True):
        raise ValueError("the worktree has uncommitted work")


if __name__ == "__main__":
    try:
        if hasattr(os, "nice"):
            try:
                os.nice(19)
            except PermissionError:
                pass
        claims.DEADLINE = time.monotonic() + 10
        claim_output(Path(sys.argv[1]).resolve(), sys.argv[2], discovery.absolute(sys.argv[3]))
    except space.ERRORS:
        sys.exit(1)
