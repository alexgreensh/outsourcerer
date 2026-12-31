"""Find stopped descendants for display even when neither receipt survives."""
import sys
from pathlib import Path


def read(path):
    try:
        return path.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeError):
        return ""


def candidates(jobs, policy):
    parents = {}
    stopped = set()
    for line in sys.stdin.buffer:
        fields = line.decode("ascii", errors="replace").split()
        if len(fields) == 3:
            pid, parent, flags = fields
            parents[pid] = parent
            if "T" in flags:
                stopped.add(pid)
    if not stopped:
        return
    roots = {}
    for field in ("pid", "supervisor_pid"):
        for path in jobs.glob("*/" + field):
            roots[read(path)] = path.parent / "disk-paused"
    for path in (policy / "procs").glob("*"):
        fields = read(path).split("|")
        if (fields[0] == "fg" and len(fields) >= 3) or (fields[0] == "tmux" and len(fields) >= 5):
            root = fields[1] if fields[0] == "fg" else fields[3]
            roots.setdefault(root, policy / "paused" / path.name)
    for pid in sorted(stopped):
        ancestor = pid
        seen = set()
        while ancestor in parents and ancestor not in seen:
            if ancestor in roots:
                print(pid, roots[ancestor], sep="|")
                break
            seen.add(ancestor)
            ancestor = parents[ancestor]


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    candidates(Path(sys.argv[1]), Path(sys.argv[2]))
