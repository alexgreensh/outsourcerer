"""Move a named branch at a known tip, keeping its checkout in sync."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def git(root, *args):
    result = subprocess.run(["git", "-C", root, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        reason = result.stderr.decode("utf8", "replace").strip() or f"git {args[0]} failed"
        raise ValueError(reason)
    return result.stdout


def checkout(root, ref):
    """Only a complete inventory can establish absence. Reject duplicate checkouts."""
    try:
        data = git(root, "worktree", "list", "--porcelain", "-z")
    except ValueError as error:
        if "unknown switch" not in str(error):
            raise
        # Git before 2.36 separates fields by line. advance checks the path again.
        data = git(root, "worktree", "list", "--porcelain").replace(b"\n", b"\0")
    if not data.endswith(b"\0\0"):
        raise ValueError("empty or incomplete worktree list")
    found = []
    for record in data[:-2].split(b"\0\0"):
        path, *fields = record.split(b"\0")
        if not path.startswith(b"worktree ") or not path[9:]:
            raise ValueError("invalid worktree path")
        states = [f for f in fields if f in (b"bare", b"detached") or f.startswith(b"branch ")]
        if len(states) != 1:
            raise ValueError("cannot determine worktree branch")
        if states[0] == b"branch " + os.fsencode(ref):
            found.append(os.fsdecode(path[9:]))
    if not found:
        return ""
    if len(found) != 1 or found[0].endswith("\n"):
        raise ValueError("ambiguous checkout")
    return found[0]


def common_dir(root):
    path = git(root, "rev-parse", "--git-common-dir").rstrip(b"\n")
    if not path:
        raise ValueError("missing Git common directory")
    return os.path.join(root, os.fsdecode(path))


def refuse_untracked(co, old, new):
    """read-tree overwrites ignored files, so stop when one stands where it would restore a path."""
    def tracked(rel, path):
        # On a disk that ignores case, a renamed file still answers to its old name.
        names = git(co, "ls-files", "-z", "--", ":(literal,icase)" + rel).split(b"\0")
        return any(os.fsdecode(n) == rel or os.path.lexists(p := os.path.join(co, os.fsdecode(n)))
                   and os.path.samestat(os.lstat(p), os.lstat(path)) for n in names if n)

    changes = git(co, "diff", "--no-renames", "--raw", "--no-abbrev", "--diff-filter=A", "-z", new, old).split(b"\0")
    for meta, name in zip(changes[::2], changes[1::2]):
        module = meta.split()[1] == b"160000"   # Git leaves a submodule's folder in place either way
        parts = os.fsdecode(name).split("/")
        for depth in range(1, len(parts) + 1):
            rel = "/".join(parts[:depth])
            path = os.path.join(co, rel)
            if not os.path.lexists(path):
                break
            if os.path.isdir(path) and not os.path.islink(path):
                if depth < len(parts) or module or not git(co, "ls-files", "--others", "-z", "--", ":(literal)" + rel):
                    continue
            elif tracked(rel, path):
                break
            raise ValueError(f"your file {rel} is in the way of undoing an interrupted landing, move it and retry")


def sync_checkout(co, old, new, hooks, undo=False):
    # Give Git a private detached HEAD but the real index and files. This keeps
    # merge's ignored-file protection without letting merge choose a branch.
    index = git(co, "rev-parse", "--git-path", "index").rstrip(b"\n")
    gitdir = Path(os.fsdecode(git(co, "rev-parse", "--absolute-git-dir").rstrip(b"\n")))
    if any((gitdir / name).exists() for name in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD")):
        raise ValueError("checkout has an unfinished Git operation")
    if undo:
        # A two-tree merge refuses to overwrite local edits and untracked paths.
        if git(co, "write-tree").strip() != git(co, "rev-parse", new + "^{tree}").strip():
            raise ValueError("index changed during landing recovery")
        git(co, "diff", "--quiet", "--no-ext-diff", "--ignore-submodules=none")
        refuse_untracked(co, old, new)
        git(co, "-c", "core.hooksPath=" + hooks, "read-tree", "-u", "-m", new, old)
        return
    with tempfile.TemporaryDirectory(dir=hooks) as scratch:
        Path(scratch, "HEAD").write_text(old + "\n", encoding="ascii")
        # These belong to one checkout, so Git looks for them beside HEAD.
        Path(scratch, "info").mkdir()
        for path in (gitdir / "config.worktree", gitdir / "info/sparse-checkout", *gitdir.glob("sharedindex.*")):
            if path.is_file():
                shutil.copyfile(path, Path(scratch, path.relative_to(gitdir)))
        env = dict(os.environ, GIT_DIR=os.path.abspath(scratch), GIT_WORK_TREE=co,
                   GIT_COMMON_DIR=common_dir(co),
                   GIT_INDEX_FILE=os.path.join(co, os.fsdecode(index)))
        # A split index would leave its shared half in this temporary folder.
        subprocess.check_call(["git", "-C", co, "-c", "core.hooksPath=" + hooks, "-c", "core.splitIndex=false",
                               "merge", "-q", "--ff-only", "--no-overwrite-ignore", new],
                              env=env, stdout=subprocess.DEVNULL)


def advance(root, ref, co, old, new, hooks, message, undo=False):
    wd = co or root
    hooks = os.path.abspath(hooks)
    if co and not os.path.samefile(common_dir(root), common_dir(co)):
        raise ValueError("checkout belongs to another repository")
    if co and git(co, "rev-parse", "--show-ref-format").strip() == b"reftable":
        raise ValueError("cannot sync a checked-out reftable branch because Git ignores the temporary HEAD file")
    git(wd, "merge-base", "--is-ancestor", old, new)
    # Prepare locks the named ref at old. An update from its own worktree also
    # locks HEAD for the reflog. Re-read both while the transaction is open.
    cmd = ["git", "-C", wd, "-c", "core.hooksPath=" + hooks,
           "update-ref", "--no-deref", "-m", message, "--stdin"]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        proc.stdin.write(os.fsencode(f"start\nupdate {ref} {new} {old}\nprepare\n"))
        proc.stdin.flush()
        if proc.stdout.readline() != b"start: ok\n" or proc.stdout.readline() != b"prepare: ok\n":
            raise ValueError("cannot lock the expected branch and commit")
        # Closing stdin before commit aborts the prepared transaction.
        current = checkout(root, ref)
        if bool(current) != bool(co) or (co and not os.path.samefile(current, co)):
            raise ValueError("target checkout changed")
        if co:
            if (git(co, "symbolic-ref", "--no-recurse", "-q", "HEAD").rstrip(b"\n") != os.fsencode(ref)
                    or git(co, "rev-parse", "HEAD").strip() != old.encode()):
                raise ValueError("checkout changed branch or commit")
            sync_checkout(co, old, new, hooks, undo)
        if undo:
            # Closing the prepared transaction releases both locks without moving the ref.
            return
        result, _ = proc.communicate(b"commit\n")
        if proc.returncode or result != b"commit: ok\n":
            raise ValueError("ref commit failed, inspect the checkout and index before retrying")


def recover_sync(root, branch, ref, receipt):
    """Undo a complete file sync left behind before the branch transaction committed."""
    if receipt.get("target") != branch:
        return
    old, new, head = (receipt.get(key, "") for key in ("target_before", "merged_sha", "verified_head"))
    if not all(isinstance(sha, str) and len(sha) in (40, 64) and
               all(c in "0123456789abcdef" for c in sha) for sha in (old, new, head)):
        return
    co = checkout(root, ref)
    if not co or git(co, "rev-parse", ref).strip() != old.encode():
        return
    if not git(co, "diff", "--cached", "--name-only", "-z", old):
        return
    if git(co, "rev-list", "--parents", "-1", new).split() != [new.encode(), old.encode(), head.encode()]:
        raise ValueError("saved merge does not match the landing receipt")
    if git(co, "write-tree").strip() != git(co, "rev-parse", new + "^{tree}").strip():
        raise ValueError("staged files differ from the interrupted landing, inspect the index before retrying")
    with tempfile.TemporaryDirectory(dir=common_dir(co)) as hooks:
        advance(root, ref, co, old, new, hooks, "recover interrupted landing", undo=True)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    root, branch, *move = sys.argv[1:]
    ref = "refs/heads/" + branch
    try:
        git(root, "check-ref-format", ref)
        if move[:1] == ["--recover"]:
            recover_sync(root, branch, ref, json.loads(move[1]))
            move = []
        if move:
            advance(root, ref, *move)
        else:
            print(checkout(root, ref))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Cannot verify or update the target worktree: {error}")
