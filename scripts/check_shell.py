#!/usr/bin/env python3
"""Fail if ShellCheck finds an error-level problem in a tracked shell script.

usage: check_shell.py [file ...]      no files: every shell script git tracks

Error level only: broken syntax and commands that cannot do what they say.
A false alarm gets `# shellcheck disable=SCxxxx` and a reason on the line above it.
"""
import concurrent.futures
import os
import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHEBANG = re.compile(rb"^#!\s*\S*?(?:/env\s+(?:-S\s+)?|/)(ba|da)?sh\b")
BATCH = 12


def dialect(path):
    """'bash', 'sh', or None when the file is not a shell script."""
    with open(path, "rb") as stream:
        found = SHEBANG.match(stream.readline(200))
    if found:
        return "bash" if found.group(1) == b"ba" else "sh"
    return "bash" if path.suffix == ".sh" else None   # a sourced library has no shebang


def tracked():
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], check=True, stdout=subprocess.PIPE).stdout
    paths = (ROOT / os.fsdecode(name) for name in out.split(b"\0") if name)
    return [p for p in paths if p.suffix in ("", ".sh") and p.is_file() and not p.is_symlink()]


def batches(paths):
    """(dialect, files) groups, biggest files first so one huge script does not run last and alone."""
    groups = {"bash": [], "sh": []}
    for path in sorted(paths, key=lambda p: -p.stat().st_size):
        kind = dialect(path)
        if kind:
            groups[kind].append(str(path))
    for kind, files in groups.items():
        if files:
            yield kind, files[:1]
        for start in range(1, len(files), BATCH):
            yield kind, files[start:start + BATCH]


def check(job):
    kind, files = job
    run = subprocess.run(["shellcheck", "-S", "error", "-s", kind, "-f", "gcc", "--", *files],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return run.returncode, run.stdout.decode("utf-8", "replace")


def main(argv):
    if not shutil.which("shellcheck"):
        print("shell: shellcheck is not installed, so nothing was checked", file=sys.stderr)
        return 2
    jobs = list(batches([pathlib.Path(a) for a in argv[1:]] or tracked()))
    if not jobs:
        print("shell: no shell scripts found, so nothing was checked", file=sys.stderr)
        return 2
    with concurrent.futures.ThreadPoolExecutor(min(4, os.cpu_count() or 1)) as pool:
        results = list(pool.map(check, jobs))
    for code, text in results:
        if code:
            print(text or f"shellcheck stopped with exit {code}", file=sys.stderr)
    bad = any(code for code, _ in results)
    if not bad:
        print(f"shell: OK ({sum(len(files) for _, files in jobs)} checked)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
