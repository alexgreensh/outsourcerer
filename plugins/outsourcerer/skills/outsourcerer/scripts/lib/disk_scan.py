"""Read-only disk inventory and explicit adoption into the folder claim journal."""
import argparse
from contextlib import nullcontext
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time

# -I excludes the script directory. Load only siblings of this installed file.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import disk_discovery as discovery
import disk_remove as tree
import disk_space as space
import disk_sweep as claims

SCAN_ENTRIES = 10_000
SCAN_SECONDS = 0.2


class Review(ValueError):
    pass


def tree_age(path, device, problems=None, files=None, observed=None):
    pending = [path]
    newest = path.lstat().st_mtime
    stop = time.monotonic() + SCAN_SECONDS
    count = 0
    steps = 0
    linked = False
    offset = len(str(path)) + 1

    def budget():
        nonlocal steps
        large = count > SCAN_ENTRIES or time.monotonic() >= stop
        if observed is None:
            if large:
                raise Review("large, the sweep checks it in full")
        else:
            observed.large |= large
            if count > tree.MAX_ENTRIES:
                raise Review(f"over {tree.MAX_ENTRIES:,} entries, keeping folder")
            if steps % 256 == 0:
                observed.poll()
            steps += 1
        claims.remaining()

    while pending:
        current = pending.pop()
        budget()
        if claims.folder(current)[0] != device:
            raise ValueError("nested mount point or link")
        if problems and current != path:
            problems.check_record(current)
            problems.check_root(current)
        if (discovery.metadata(current / "HEAD") and discovery.metadata(current / "objects")
                and discovery.metadata(current / "refs")):
            raise ValueError("contains a Git repository")
        with os.scandir(current) as entries:
            for entry in entries:
                count += 1
                budget()
                if discovery.protected(entry.name):
                    raise ValueError("contains a protected path: " + entry.name)
                info = entry.stat(follow_symlinks=False)
                if info.st_dev != device:
                    raise ValueError("crosses a volume boundary")
                newest = max(newest, info.st_mtime)
                if stat.S_ISDIR(info.st_mode):
                    pending.append(Path(entry.path))
                elif stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
                    linked |= stat.S_ISREG(info.st_mode) and info.st_nlink > 1
                    if files is not None:
                        files.append(entry.path)
                else:
                    raise Review("contains a special file")
                if observed is not None:
                    observed.entries[entry.path[offset:]] = tree.stamp(info, device)
    return max(0, int(time.time() - newest)), linked


def ignored_output(repo, path, files):
    if Path(claims.git(repo, "rev-parse", "--show-toplevel", strict=True)) != repo:
        raise ValueError("Git checkout root changed")
    relative = path.relative_to(repo).as_posix()
    if claims.git(repo, "--literal-pathspecs", "ls-files", "--cached", "-z", "--", relative, strict=True):
        raise ValueError("Git tracks files under this folder")
    if claims.git(repo, "check-ignore", "-q", "--", "./" + relative,
                  missing=True, strict=True) is not None:
        return "Git ignores the folder and tracks nothing under it"
    # An internal .gitignore can cover the contents without covering the folder.
    # Exit status alone proves only one match. Compare every name, including the marker.
    names = b"".join(os.fsencode(Path(p).relative_to(repo).as_posix()) + b"\0" for p in files)
    if not names or claims.git(repo, "check-ignore", "-z", "--stdin", missing=True,
                               strict=True, stdin_bytes=names) != names:
        raise ValueError("Git does not ignore every file in this folder")
    return "Git ignores every file and tracks none"


def no_open_files(path, limit=1):
    result = subprocess.run(["lsof", "-nP", "+D", str(path)], timeout=min(limit, claims.remaining()),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.stderr or result.returncode not in (0, 1):
        raise ValueError("could not verify open files")
    if result.stdout:
        raise ValueError("files open under this folder")


def check_open_files(path, identity, observed):
    if observed is None or not observed.large:
        return no_open_files(path)
    # +D walks every entry again. Match the open descriptors to our lstat
    # identities instead, including directories and names outside the tree.
    # Linux names other users' processes without showing their files, which reads as an incomplete listing.
    # Their own files under this folder already keep it (check_owner).
    mine = ["-u", str(os.getuid())] if sys.platform.startswith("linux") and os.getuid() else []
    result = subprocess.run(["lsof", "-nP", *mine, "-F0pftDin"], timeout=min(8, claims.remaining()),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.stderr or result.returncode or not result.stdout.endswith(b"\0\n"):
        raise ValueError("could not verify open files")
    opened = set()
    pid = None
    saw_self = False
    direct_check = False
    for line in result.stdout.splitlines():
        if not line.endswith(b"\0"):
            raise ValueError("incomplete open file listing")
        fields = {part[:1]: part[1:] for part in line[:-1].split(b"\0")}
        if b"p" in fields:
            pid = int(fields[b"p"])
            continue
        if pid and fields.get(b"f") and b"t" not in fields and fields.get(b"n") == b"(revoked)":
            continue  # macOS keeps the number of a revoked descriptor. It reaches no file.
        if (sys.platform == "darwin" and pid and fields.get(b"f") and b"t" not in fields
                and fields.get(b"n", b"").endswith((b"no more information", b": FD unavailable"))):
            # macOS can omit descriptor identities in a global listing, or a file closes while it is read.
            # Require a successful direct folder check before declaring it clear.
            direct_check = True
            continue
        if not pid or not fields.get(b"f") or fields.get(b"t") in (None, b"", b"unknown"):
            raise ValueError("incomplete open file listing")
        if b"D" in fields and b"i" in fields:
            device, inode = int(fields[b"D"], 16), int(fields[b"i"])
            if pid == os.getpid() and fields[b"f"] == b"cwd":
                cwd = os.stat(".")
                saw_self = (device, inode) == (cwd.st_dev, cwd.st_ino)
            if device == identity[0]:
                opened.add(inode)
        elif fields[b"t"] in (b"REG", b"DIR", b"LINK", b"VREG", b"VDIR", b"VLNK"):
            raise ValueError("incomplete open file identity")
    if not saw_self:
        raise ValueError("could not verify open file listing")
    if identity[1] in opened or any(item[0] in opened for item in observed.entries.values()):
        raise ValueError("files open under this folder")
    if direct_check:
        no_open_files(path, 8)


def adopt(home, path, until):
    identity = discovery.protect_path(home, path)
    root = claims.private(home / "disk-claims")
    problems = discovery.Problems()
    roots = discovery.watched(home, problems)
    problems.check_root(path)
    if not any(roots.get(parent, [None])[0] == identity[0] for parent in (path, *path.parents)):
        raise ValueError("use disk watch on the owning project first")
    if discovery.keep_list()[0].overlaps(path):
        raise ValueError("protected by leftovers-keep.txt")
    kind, marker = discovery.identify(path)
    if kind not in ("build", "worktree"):
        raise ValueError(marker)
    if discovery.metadata(root / claims.journal_name(path)):
        raise ValueError("already claimed, use disk claim to renew")
    return claims.claim(home, path, "adopted " + marker, until, adopt_identity=identity)


def inspect_folder(home, path, source, keep, problems, cache, *, held=None, observed=None):
    row = dict(path=str(path), kind=source.get("manifest", "folder"),
               owner=source.get("owner", "unknown"), age_s=None, size_kb=None,
               size_age_s=None, claim=None, measure=False,
               sources=[key for key in ("claim", "manifest", "watched") if key in source])
    row["group"] = "found"
    try:
        claims.remaining()
        if problems:
            if problems.global_hold:
                raise ValueError(problems.global_hold)
            problems.check_root(path)
            problems.check_record(path)
        identity = discovery.protect_path(home, path)
        row.update(identity=identity, age_s=max(0, int(time.time() - path.stat().st_mtime)))
        if keep.overlaps(path):
            raise ValueError("protected by leftovers-keep.txt")
        if "error" in source:
            raise ValueError(source["error"])
        kind, marker = discovery.identify(path)
        if kind:
            row["kind"] = kind
        if kind == "checkout":
            raise ValueError(marker)
        old = space.sample(cache, str(path), identity)
        if old:
            row.update(size_kb=old["kb"], size_age_s=int(time.time() - old["ts"]))
        record = source.get("claim")
        if record:
            row["claim"] = {k: record[k] for k in ("claim_id", "until", "why")}
            if record["until"].startswith(("job:", "session:")):
                row["owner"] = record["until"]
            elif "owner" not in source:
                row["owner"] = record["why"]
            try:
                claims.verify(record, path)
            except ValueError as exc:
                raise ValueError(f"disk-claims/{claims.journal_name(path)}: {exc}, "
                                 "verify the folder before renewing with disk claim") from exc
        elif discovery.metadata(home / "disk-claims" / claims.journal_name(path)):
            raise ValueError("claim unavailable or changed, retry")
        if "nested" in source:
            raise ValueError("contains another claimed or recorded folder")
        if not kind:
            row["measure"] = bool(record or "manifest" in source)
            raise ValueError(marker + (", see cleanup for existing rules" if "manifest" in source else ""))
        if row["owner"] == "unknown":
            row["owner"] = "likely project " + path.parent.name
        repo = None
        if kind == "build":
            if record:
                repo = next((p for p in path.parents if discovery.metadata(p / ".git")), None)
            files = [] if repo else None
            row["age_s"], linked = tree_age(path, identity[0], problems, files, observed)
            if linked:
                marker += ", hard links may make the gain smaller than the size"
        row["measure"] = True
        if not record:
            row["group"] = "unclaimed"
            row["reason"] = marker + ", no claim, listed only"
            if kind == "worktree":
                row["reason"] += ", uncommitted or unpushed work has not been ruled out"
            return row
        if kind == "worktree" or "manifest" in source:
            raise ValueError("requires cleanup SAFE checks for owner and saved work")
        if home in path.parents and path.parent != home / "builds":
            raise ValueError("protected application data")
        # A sweep already owns the journal. Reopening it would deadlock.
        result = (claims.current(home, path, "check") if held is None
                  else claims.check(home, path, record.copy(), idle_age_s=row["age_s"]))
        row["claim"].update(state=result["state"], reason=result["reason"])
        if result["claim_id"] != record["claim_id"]:
            raise ValueError("claim changed during scan, retry")
        if result["state"] != "ended":
            if result["reason"] == "idle check timed out":
                raise Review(result["reason"])
            raise ValueError(result["reason"])
        if row["age_s"] < 3600:
            raise ValueError("changed within the last hour")
        if observed is not None:
            observed.poll()
        if repo:
            marker += ", " + ignored_output(repo, path, files)
            if observed is not None:
                observed.poll()
        check_open_files(path, identity, observed)
        with (nullcontext(held) if held is not None else claims.journal(home, path, False)) as stream:
            stream.seek(0)
            claims.verify(record, path)
            if claims.latest(stream) != record:
                raise ValueError("claim changed during scan, retry")
        row["group"] = "candidate"
        row["reason"] = f"{marker}, claim ended ({result['reason']}), idle at least 1h, no open files"
    except Review as exc:
        row["measure"] = True
        row["group"] = "review"
        row["reason"] = str(exc)
    except space.ERRORS as exc:
        row["group"] = "kept"
        row["reason"] = str(exc)
    return row


def scan(home):
    root = claims.private(home / "disk-claims")
    start = time.monotonic()
    claims.DEADLINE = start + 4
    problems = discovery.Problems()
    warnings, found = problems.warnings, {}
    keep, gone, roots, cache = discovery.Protection(), [], {}, {}
    try:
        try:
            keep, gone = discovery.keep_list()
        except space.ERRORS as exc:
            problems.hold_all(f"cannot read leftovers-keep.txt: {exc}, repair the keep list and rescan")
        try:
            discovery.recorded(home, found, problems)
        except space.ERRORS as exc:
            problems.hold_all(f"cannot list disk-claims: {exc}, restore access and rescan")
        try:
            roots = discovery.watched(home, problems)
        except space.ERRORS as exc:
            problems.hold_all(f"cannot read disk-claims/watch: {exc}, repair the watch log and rescan")
        try:
            cache = space.load(root / "sizes.json")
        except space.ERRORS as exc:
            warnings.append(f"could not read sizes: {exc}")
        parents = {p for folder in found for p in folder.parents}
        progress = discovery.discover(roots, found, problems, start + 2, home=home)
        rows = []
        # Check claims and discovered output before routine job records.
        for path, source in sorted(found.items(), key=lambda pair: set(pair[1]) == {"manifest", "owner"}):
            if time.monotonic() >= claims.DEADLINE:
                warnings.append("scan time limit reached, results are partial")
                break
            if path in parents:
                source["nested"] = True
            rows.append(inspect_folder(home, path, source, keep, problems, cache))
    finally:
        claims.DEADLINE = None
    try:
        space.queue(root, rows, bool(warnings) or progress["state"] != "complete")
    except space.ERRORS as exc:
        warnings.append(f"could not schedule size refresh: {exc}")
    return dict(items=rows, warnings=warnings, partial=bool(warnings) or progress["state"] != "complete",
                gone=gone, discovery=progress,
                watched=list(map(str, roots)), gone_watched=problems.gone_watched,
                free_kb=space.free_kb(home), note=space.NOTE)


def display(report):
    print(f"Free now on the state volume: {space.amount(report['free_kb'])}. {space.NOTE}")
    for key, title in (("candidate", "Could go after a fresh check"),
                       ("review", "Needs manual review"), ("unclaimed", "Unclaimed, listed only"),
                       ("kept", "Kept")):
        selected = [r for r in report["items"] if r["group"] == key]
        if not selected:
            continue
        print(title)
        for row in selected:
            size = space.amount(row["size_kb"])
            if row["size_age_s"] is not None:
                size += f" measured {space.age(row['size_age_s'])} ago"
            elif row["measure"]:
                size = "size pending"
            print(f"  {ascii(row['path'])} ({row['kind']}, {size}, age {space.age(row['age_s'])}, "
                  f"owner {ascii(row['owner'])}) | {ascii(row['reason'])}")
    if not report["items"] and not report["partial"]:
        print("No folders listed. Use disk watch ROOT to include a project.")
    for name in report["gone"]:
        print("Missing from disk, still on the keep list:", ascii(name))
    for name in report["gone_watched"]:
        print("Watched root gone, use disk unwatch with this path:", ascii(name))
    for warning in report["warnings"]:
        print("Partial scan:", ascii(warning))


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer disk")
    parser.add_argument("home", type=Path)
    commands = parser.add_subparsers(dest="verb", required=True)
    for verb in ("watch", "unwatch", "adopt", "scan", "status", "_measure"):
        cmd = commands.add_parser(verb, allow_abbrev=False)
        cmd.add_argument("--json", action="store_true")
        if verb in ("watch", "unwatch", "adopt"):
            cmd.add_argument("path")
        if verb == "adopt":
            cmd.add_argument("--until", required=True, help=claims.HELP)
        if verb == "_measure":
            cmd.add_argument("snapshot")
    args = parser.parse_args()
    home = args.home.resolve()
    if args.verb == "_measure":
        space.measure(home / "disk-claims", args.snapshot)
        return
    if args.verb == "watch":
        result = discovery.watch(home, discovery.local_path(args.path))
        message = "Watching " + ascii(result["path"])
    elif args.verb == "unwatch":
        result = discovery.watch(home, discovery.local_path(args.path, missing_ok=True), unwatch=True)
        message = "Stopped watching " + ascii(result["path"])
    elif args.verb == "adopt":
        result = adopt(home, discovery.local_path(args.path), args.until)
        message = f"Claimed {ascii(result['path'])} until {ascii(args.until)}"
    elif args.verb == "status":
        result = space.status(home)
        message = result["line"]
    else:
        result = scan(home)
        if not args.json:
            return display(result)
    print(json.dumps(result, sort_keys=True) if args.json else message)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        main()
    except space.ERRORS as error:
        print("disk:", error, file=sys.stderr)
        sys.exit(1)
