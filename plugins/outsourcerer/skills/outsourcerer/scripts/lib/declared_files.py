"""Compare the pinned ship trees with this plan's current file declarations."""
import json
from pathlib import Path, PurePosixPath, PureWindowsPath
import subprocess
import sys


def normalize(name):
    if not isinstance(name, str) or not name or "\0" in name:
        raise ValueError("expected a nonempty path string")
    path = PurePosixPath(name)
    windows = PureWindowsPath(name)
    if path.is_absolute() or windows.anchor or ".." in windows.parts:
        raise ValueError(f"use a repo-relative path without .. instead of {name!r}")
    return str(path)


def read(path):
    try:
        with path.open(encoding="utf-8") as stream:
            task = json.load(stream)
        if (not isinstance(task, dict) or task.get("id") != path.stem
                or not isinstance(task.get("strict", False), bool)
                or not isinstance(task.get("files", []), list)):
            raise ValueError("expected a matching task ID, boolean strict and list of files")
        return task, {normalize(name) for name in task.get("files", [])}
    except (OSError, ValueError) as error:
        raise ValueError(f"{path.name}: {error}") from error


def covers(paths, name):
    return "." in paths or any(name == p or name.startswith(p + "/") for p in paths)


def inspect(worktree, base, head, plan, tid):
    tasks = Path(plan) / "tasks"
    own = tasks / (tid + ".json")
    task, paths = read(own)
    owners = {}
    for path in sorted(tasks.iterdir()):
        if path == own or not path.match("t*.json") or not path.stem[1:].isdigit():
            continue
        other, claimed = read(path)
        if other.get("state") not in ("done", "cancelled", "canceled") and claimed:
            owners[path.stem] = claimed
    result = dict(status="not declared", outside=[], conflicts={}, note="Files not declared")
    if not paths:
        return result

    base = subprocess.check_output(
        ["git", "-C", worktree, "merge-base", base, head], timeout=60, stderr=subprocess.PIPE
    ).decode("ascii").strip()
    # Disabling rename detection reports both endpoints, even for a pure move.
    raw = subprocess.check_output([
        "git", "-C", worktree, "diff", "--no-ext-diff", "--no-textconv",
        "--no-renames", "--no-relative", "--ignore-submodules=none", "--name-only", "-z", base, head, "--"
    ], timeout=60, stderr=subprocess.PIPE)
    names = (item.decode("utf-8", "surrogateescape") for item in raw.split(b"\0") if item)
    outside = [name for name in names if not covers(paths, name)]
    if not outside:
        result.update(status="clean", note="")
        return result

    conflicts = result["conflicts"]
    for owner, claimed in owners.items():
        for name in outside:
            if covers(claimed, name) or any(p.startswith(name + "/") for p in claimed):
                conflicts.setdefault(name, []).append(owner)

    strict = task.get("strict") is True
    status = "blocked" if strict or conflicts else "warning"
    sample = outside if status == "blocked" else outside[:3]
    detail = ", ".join(json.dumps(p) + (" (" + ", ".join(conflicts[p]) + ")" if p in conflicts else "")
                       for p in sample)
    if len(outside) > len(sample):
        detail += ", see evidence.json for all paths"
    note = f'{status}{" (strict)" if strict else ""}: outside declared files: {detail}'
    # jq cannot read unpaired surrogates. Escape invalid bytes only after matching.
    def display(name):
        return name.encode("utf-8", "backslashreplace").decode("utf-8")

    result.update(status=status, outside=list(map(display, outside)), note=note,
                  conflicts={display(k): v for k, v in conflicts.items()})
    return result


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        if sys.argv[1] == "--paths":
            names = sys.argv[2].replace(",", "\n").split("\n")
            print("\n".join(sorted({normalize(n.strip()) for n in names if n.strip()})))
        else:
            print(json.dumps(inspect(*sys.argv[1:])))
    except subprocess.CalledProcessError as error:
        sys.exit(f"Cannot check declared files: {error.stderr.decode('utf-8', 'replace').strip() or error}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Cannot check declared files: {error}")
