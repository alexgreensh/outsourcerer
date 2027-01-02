"""Age and scope gates around the pressure policy's merged-lane proof."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_own as own
import disk_space as space
import disk_sweep as claims
from native_path import bash


def old_enough(home, owner):
    claims.condition("job:" + owner)
    job = home / "jobs" / owner
    end = job / "status" if discovery.metadata(job) else home / "loops" / owner / "state"
    try:
        info = end.lstat()
    except FileNotFoundError:
        raise ValueError("job record is gone, so this worktree is never removed automatically. "
                         "Run outsourcerer cleanup to review it.") from None
    return stat.S_ISREG(info.st_mode) and 0 < info.st_mtime <= time.time() - 7 * 86400


def eligible(home, path, found, problems, scope):
    owner = path.name
    if not old_enough(home, owner):
        raise ValueError("lane end less than seven days ago or unknown")
    if problems.journals or problems.manifest:
        raise ValueError("unverified claim or manifest")
    if discovery.keep_list()[0].overlaps(path):
        raise ValueError("protected by leftovers-keep.txt")
    watched = discovery.watched(home, problems)
    if scope == "own":
        own.check_watches(path, watched)
    for other, source in found.items():
        if other != path and source.get("manifest") == "worktree" and source["owner"] == owner:
            raise ValueError("multiple worktrees for this lane")
        if "claim" in source and (other == path or other in path.parents or
                                  (path in other.parents and discovery.metadata(other))):
            raise ValueError("overlapping claim")
    return own.verified_worktree(home, owner, path, found, problems, lane=True)


def reclaim(home, path, found, problems, preview, scope):
    identity = eligible(home, path, found, problems, scope)
    item = dict(path=str(path), kind="worktree", session=path.name, repo=str(path.parents[2]))
    script = Path(__file__).resolve().parents[1] / "outsourcerer.sh"
    env = dict(os.environ, OSRC_SOURCED="1", OSRC_HOME=str(home), OSRC_RECONCILE_READ_ONLY="1",
               GIT_OPTIONAL_LOCKS="0", GIT_NO_REPLACE_OBJECTS="1")
    for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "BASH_ENV"):
        env.pop(key, None)
    mode = "sweep-preview" if preview else "sweep"
    command = '. "$1" >/dev/null && _osrc_sweep_lane "$2" "$3" "$4" "$5"'
    process = subprocess.run([bash(), "--noprofile", "--norc", "-c", command, "disk", str(script),
                              json.dumps(item), mode, json.dumps(identity), str(claims.DEADLINE)],
                             env=env, cwd=home, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             timeout=max(0.1, claims.DEADLINE - time.monotonic()))
    if process.returncode:
        return "kept", process.stdout.decode(errors="replace").strip() or "merged and clean proof failed"
    return ("checking" if preview else "removed",
            ("would remove " if preview else "") + "clean merged worktree, lane ended at least seven days ago")


def guard(home, path, identity, deadline):
    # Called immediately before the shared HEAD and final file checks.
    import disk_pass as sweep
    claims.DEADLINE = deadline
    found, problems = {}, discovery.Problems()
    discovery.recorded(home, found, problems)
    scope = sweep.switch(home / "disk-claims")
    if scope == "off" or eligible(home, path, found, problems, scope) != identity:
        raise ValueError("worktree changed")
    sweep.check_log(home / "cleanup.log")
    claims.remaining()
    sweep.ready(home / "disk-claims", scope, False)


if __name__ == "__main__":
    try:
        guard(Path(sys.argv[1]).resolve(), discovery.absolute(sys.argv[2]),
              json.loads(sys.argv[3]), float(sys.argv[4]))
    except space.ERRORS:
        sys.exit(1)
