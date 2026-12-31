#!/usr/bin/env bash
# Offline inventory checks. The captain runs this suite after the benchmark.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd -P)" || exit 1
scratch="$(mktemp -d "${TMPDIR%/}/osrc-scan.XXXXXX")" || exit 1
cd -P "$scratch" || exit 1
export HOME="$PWD/home" OSRC_HOME="$PWD/osrc" XDG_CONFIG_HOME="$PWD/config"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_CATALOG_VALIDATE=0 OSRC_HUB_NO_OPEN=1
export OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0 OUTSOURCERER_DEPTH=0
mkdir -p "$HOME/.claude/state" "$OSRC_HOME" "$PWD/bin" || exit 1
export PATH="$PWD/bin:$PATH"
cat > bin/df <<'SH'
#!/usr/bin/env bash
printf 'Filesystem blocks used available capacity mounted\nmock 10000 5000 5000 50%% /\n'
SH
cat > bin/du <<'SH'
#!/usr/bin/env bash
printf '1024\t%s\n' "$2"
SH
cat > bin/lsof <<'SH'
#!/usr/bin/env bash
case "$*" in
  *busy*) echo open; exit 1 ;;
  *uncertain*) echo warning >&2; exit 1 ;;
  *) exit 1 ;;
esac
SH
chmod +x bin/* || exit 1
OSRC_SOURCED=1 . "$scripts/outsourcerer.sh" || exit 1
disk() { _osrc_disk_dispatch "$@"; }
reject() {
  if disk "$@" >/dev/null 2>&1; then echo "FAIL: accepted $*" >&2; exit 1; fi
}
root="$HOME/watch here"
cache="$root/old output"
mkdir -p "$cache" "$root/target" "$HOME/outside" "$root/linked" || exit 1
signature='Signature: 8a477f597d28d172789f06886806bc55'
echo "$signature" > "$cache/CACHEDIR.TAG"
echo "$signature" > "$HOME/outside/CACHEDIR.TAG"
echo wrong > "$root/target/CACHEDIR.TAG"
ln -s "$HOME/outside" "$root/alias" || exit 1
reject watch "$HOME"
reject watch /
reject watch "$root/alias"
disk watch "$root" --json | jq -e --arg p "$root" '.path==$p' >/dev/null || exit 1
disk watch "$root" || exit 1
reject adopt "$HOME/outside" --until idle:3
reject adopt "$root/alias" --until idle:3
reject adopt "$root/target" --until idle:3
disk adopt "$cache" --until date:2099-01-01 --json |
  jq -e '.state=="claimed" and .until=="date:2099-01-01"' >/dev/null || exit 1
reject adopt "$cache" --until idle:4
disk check "$cache" | jq -e '.until=="date:2099-01-01"' >/dev/null || exit 1
disk release "$cache" >/dev/null || exit 1
echo "PASS: watch scope and adoption use the existing claim journal"

python3 -I - "$scripts/lib" "$root" <<'PY' || exit 1
import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import disk_scan as scan
import disk_cursor as cursor
import disk_discovery as discovery
import disk_space as space
import disk_sweep as claims

root, home = Path(sys.argv[2]), Path(os.environ["OSRC_HOME"])
state = home / "disk-claims"
cache = root / "old output"
keep = Path.home() / ".claude/state/leftovers-keep.txt"
gone = root / "gone"
keep.write_text(f"# retained\n{root / 'held here'}\towner note\n{gone}\n")
original = keep.read_bytes()
def mark(path):
    path.mkdir(parents=True, exist_ok=True)
    (path / "CACHEDIR.TAG").write_bytes(discovery.SIGNATURE + b"\n# cache\n")
    return path

def end(path):
    claims.claim(home, path, "test", "date:2099-01-01")
    claims.current(home, path, "release")

def old(path):
    for p in (path / "CACHEDIR.TAG", path):
        os.utime(p, (100, 100))

old(cache)
if os.name == "posix":
    import disk_pass as sweep
    unclaimed = mark(root / "preview-only")
    old(unclaimed)
    assert sweep.switch(state) == "off"
    sweep.save(state / "sweep.on", b"disk sweep own\n")
    assert sweep.switch(state) == "own"
    preview = "\n".join(sweep.run_pass(home, preview=True))
    assert str(cache) in preview and "typed disk sweep on" in preview, preview
    assert str(unclaimed) in preview and "no claim" in preview, preview
    with patch.object(os, "getloadavg", return_value=(0, 0, 0)):
        sweep.run_pass(home)
    assert cache.exists() and unclaimed.exists()
    unclaimed.rename(Path.home() / "outside-preview")
    print("PASS: own preview names adopted and unclaimed output and keeps both")
for name in ("held here", "busy", "uncertain", "new", "linked", "large", "nested", "private"):
    path = mark(root / name)
    end(path)
    if name != "new":
        old(path)
(root / "linked/link").symlink_to(Path.home() / "outside")
(root / "nested/.git").mkdir()
(root / "private/.env").write_text("preserve")
outside = mark(Path.home() / "claimed elsewhere")
claims.claim(home, outside, "builder", "date:2099-01-01")
for name in (".venv", "node_modules", "store", "state", ".env", "Devin", "restic",
             ".total-recall", "chats", ".claude", "memory"):
    mark(root / name / "data")
cargo = root / "cargo"
(cargo / "release").mkdir(parents=True)
(cargo / ".rustc_info.json").write_text("{}")
work = root / "work"
work.mkdir()
(work / ".git").write_text("gitdir: ../metadata\n")
(work / "unsaved").write_text("keep")
repo = Path.home() / "other"
created = repo / ".outsourcerer/worktrees/lane"
created.mkdir(parents=True)
(created / ".git").write_text("gitdir: ../metadata\n")
(home / "created.jsonl").write_text(json.dumps(dict(path=str(created), kind="worktree",
                                                   session="lane", repo=str(repo))) + "\n")
real_age = scan.tree_age
def limited(path, device, *args):
    if path.name == "large":
        raise scan.Review("too large")
    return real_age(path, device, *args)

with patch.object(scan, "tree_age", limited), patch.object(space, "start_worker") as spawn:
    report = scan.scan(home)
    spawn.assert_called_once()
    snapshot = spawn.call_args[0][1]
with patch.object(subprocess, "Popen") as spawn:
    space.start_worker(state, snapshot)
    assert "_measure" in spawn.call_args[0][0] and spawn.call_args[1]["start_new_session"]
assert report["watched"] == [str(root)] and not report["warnings"], report
assert report["gone"] == [str(gone)] and keep.read_bytes() == original
rows = {Path(r["path"]): r for r in report["items"]}
assert rows[cache]["group"] == "candidate" and rows[cache]["age_s"] > 3600
assert {p for p in rows if rows[p]["group"] == "candidate"} == {cache}
assert rows[outside]["group"] == "kept" and rows[outside]["owner"] == "builder"
assert rows[created]["owner"] == "lane" and rows[work]["kind"] == "worktree"
assert rows[cargo]["group"] == "unclaimed" and rows[cargo]["size_kb"] is None
assert rows[root / "large"]["group"] == "review"
for name in ("busy", "uncertain", "new", "linked", "nested", "private", "held here"):
    assert rows[root / name]["group"] == "kept", rows[root / name]
assert root / "target" not in rows and Path.home() / "outside" not in rows
assert not any(p.name == "data" for p in rows)
assert report["free_kb"] == 5000 and "snapshots" in report["note"]
print("PASS: marker evidence, manifest, owner, check failures, keep entries and review groups")

with claims.journal(home, cache, False):
    try:
        claims.current(home, cache, "check")
    except ValueError as exc:
        assert "another check is running" in str(exc) and "Errno" not in str(exc)
    else:
        raise AssertionError("concurrent lock ignored")
empty = discovery.Protection()
with patch.object(claims, "DEADLINE", time.monotonic() - 1):
    assert scan.inspect_folder(home, cache, {}, empty, False, {})["group"] == "kept"
with patch.object(scan, "tree_age", side_effect=PermissionError("unreadable")):
    assert scan.inspect_folder(home, cargo, {}, empty, False, {})["group"] == "kept"
try:
    scan.adopt(home, root / "held here", "date:2099-01-01")
except ValueError as exc:
    assert "leftovers-keep" in str(exc)
else:
    raise AssertionError("adopted a protected folder")
print("PASS: lock conflict, timeout and missing evidence fail closed")

ts = int(time.time()) - 86400
space.save(state / "sizes.json", {str(cargo): dict(kb=24, ts=ts, identity=claims.folder(cargo))})
with patch.object(os, "nice", create=True) as nice:
    space.measure(state, snapshot)
    nice.assert_called_once_with(19)
with patch.object(os, "nice", create=True), patch.object(subprocess, "run") as du:
    space.measure(state, "stale")
    du.assert_not_called()
sizes = space.load(state / "sizes.json")
sized = scan.inspect_folder(home, cargo, {}, empty, False, sizes)
assert sized["size_kb"] == 1024 and sized["size_age_s"] >= 0, sized
assert not space.sample(sizes, str(cargo), [0, 1])
status = space.status(home)
assert status["waiting"] == sum(r["group"] in ("review", "unclaimed") for r in rows.values())
assert status["fastest"]["path"] == str(cargo) and status["freed_week_kb"] is None
now = dt.datetime.now(dt.timezone.utc)
log = home / "cleanup.log"
log.write_text(f"{now.isoformat()}\tremoved\t{cargo}\n")
assert space.week_gain(home, now) is None
record = dict(ts=now.isoformat(), event="removed", device=home.stat().st_dev,
              before_kb=900, after_kb=914)
log.write_text("\n".join(json.dumps(r) for r in (record, dict(record, device=-1),
    dict(record, ts=(now - dt.timedelta(days=8)).isoformat()))))
assert space.week_gain(home, now) == 14
with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("df", 1)):
    assert space.free_kb(home) is None
print("PASS: low-priority sizes, cache identity, growth and paired weekly df readings")

# Separate watch log and claims so the CLI checks below see the original fixtures.
home = Path(os.environ["OSRC_HOME"]).with_name("records")
projects = Path.home() / "projects"
changed = projects / "changed"
changed.mkdir(parents=True)
discovery.watch(home, projects)
discovery.watch(home, changed)
changed.rename(projects / "original")
held = mark(changed / "new output")
good = mark(projects / "independent")
damaged = mark(projects / "damaged")
parent = mark(projects / "parent")
child = parent / "child"
child.mkdir()
for path in (held, good, parent):
    end(path)
    old(path)
for path in (damaged, child):
    (home / "disk-claims" / claims.journal_name(path)).write_bytes(b"{")
(home / "created.jsonl").write_text("{\n")

def inventory():
    with patch.object(space, "start_worker"):
        return {Path(r["path"]): r for r in scan.scan(home)["items"]}

rows = inventory()
assert rows[good]["group"] == "candidate", rows[good]
assert rows[held]["group"] == "kept" and "disk watch" in rows[held]["reason"]
for path, journal in ((damaged, damaged), (parent, child)):
    assert rows[path]["group"] == "kept" and claims.journal_name(journal) in rows[path]["reason"]
discovery.watch(home, changed)
assert inventory()[held]["group"] == "candidate"
with patch.object(discovery, "keep_list", side_effect=PermissionError("unreadable")):
    blocked = inventory()
    assert blocked and all(r["group"] == "kept" and "leftovers-keep.txt" in r["reason"]
                           for r in blocked.values())
print("PASS: replaced roots and torn claims hold only affected output, unreadable keeps hold all")

home = home.with_name("git-records")
projects = Path.home() / "git projects"
projects.mkdir()
discovery.watch(home, projects)
checkout = projects / "checkout"
lane = projects / "linked worktree"
def git(*args):
    subprocess.run(["git", "-C", str(checkout), *args], check=True)

checkout.mkdir()
git("init", "-q")
(checkout / ".gitignore").write_text("target/\ntracked/\ninside/\nfree/\n")
git("add", ".gitignore")
git("-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-qm", "fixture")
git("worktree", "add", "-q", "--detach", str(lane))
target = checkout / "target"
(target / "debug").mkdir(parents=True)
(target / ".rustc_info.json").write_text("{}")
tracked = mark(checkout / "tracked")
git("add", "-f", "tracked/CACHEDIR.TAG")
inside = mark(checkout / "inside")
(inside / "sub/.git").mkdir(parents=True)
free = mark(checkout / "free")
tool = mark(lane / "tool cache")
mixed = mark(lane / "mixed")
for path in (tool, mixed):
    (path / ".gitignore").write_text("*\n" if path == tool else "*\n!notes\n")
    (path / "generated\nfile").write_text("output")
(mixed / "notes").write_text("keep")
for path in (target, tracked, inside, tool, mixed):
    end(path)
    for entry in (*path.rglob("*"), path):
        os.utime(entry, (100, 100))
rows = inventory()
for path in (target, tool):
    assert rows[path]["group"] == "candidate", rows[path]
for path in (tracked, inside, mixed):
    assert rows[path]["group"] == "kept", rows[path]
assert rows[free]["group"] == "unclaimed"
with patch.object(claims, "git", side_effect=subprocess.TimeoutExpired("git", 1)):
    assert inventory()[target]["group"] == "kept"
print("PASS: ignored Cargo and worktree caches qualify, tracked, nested or mixed output stays kept")

home = Path(os.environ["OSRC_HOME"]).with_name("sliced")
wide = Path.home() / "wide"
expected = {mark(wide / str(i) / "cache") for i in range(7)}
mark(wide / "node_modules" / "private")
(wide / "alias").symlink_to(Path.home() / "outside")
discovery.watch(home, wide)
with patch.object(cursor, "ENTRY_LIMIT", 3), patch.object(space, "start_worker"):
    seen, count = set(), 0
    for step in range(12):
        report = scan.scan(home)
        progress = report["discovery"]
        assert count <= progress["entries"] <= count + 3
        count = progress["entries"]
        paths = {Path(r["path"]) for r in report["items"]}
        assert seen <= paths <= expected, report
        seen = paths
        if not report["partial"]:
            assert progress["state"] == "complete" and progress["next"] is None
            break
        if progress["entries"] > 9:
            (wide / "busy").touch()   # ordinary activity must not restart the walk
        assert progress["state"] == "partial" and progress["next"] and report["warnings"]
        assert space.status(home)["partial"]
    else:
        raise AssertionError("discovery never finished")
    assert step > 1 and seen == expected and count == 16, report
    assert scan.scan(home)["discovery"]["entries"] == 3
    with patch.object(cursor, "visit", side_effect=KeyboardInterrupt):
        try:
            scan.scan(home)
        except KeyboardInterrupt:
            pass
        else:
            raise AssertionError("did not interrupt discovery")
    assert scan.scan(home)["discovery"]["entries"] == 6
    problems = discovery.Problems()
    expired = discovery.discover(discovery.watched(home, problems), {}, problems, 0, home=home)
    assert expired["entries"] == 6 and expired["state"] == "partial" and problems.warnings
    (wide / "0" / ".DO-NOT-DELETE").touch()
    for step in range(12):
        report = scan.scan(home)
        assert str(wide / "0" / "cache") not in [r["path"] for r in report["items"]]
        if not report["partial"]:
            break
    assert not report["partial"]
    assert scan.scan(home)["partial"]
    discovery.watch(home, wide, unwatch=True)
    other = mark(Path.home() / "replacement")
    discovery.watch(home, other)
    report = scan.scan(home)
    assert not report["partial"] and [r["path"] for r in report["items"]] == [str(other)]
print("PASS: bounded discovery resumes inside a wide folder, keeps earlier hits and resets on watch changes")
PY

disk scan --json | jq -e --arg p "$cache" 'any(.items[]; .path==$p and .size_kb==1024)' >/dev/null || exit 1
disk status --json | jq -e '.free_kb==5000 and .freed_week_kb==14 and .waiting>0' >/dev/null || exit 1
_osrc_hub_limits_cached() { echo '[]'; }
_osrc_hub_also() { echo '[]'; }
_osrc_hub_unowned_project() { :; }
_osrc_hub_export_run | jq -e '.disk | contains("free now") and contains("freed this week") and contains("waiting for you")' >/dev/null || exit 1
[ -f "$cache/CACHEDIR.TAG" ] && [ -f "$root/private/.env" ] && [ -f "$root/work/unsaved" ] || exit 1
echo "PASS: CLI JSON, Mission Control and fixture contents"

missing="$HOME/old project"
mkdir "$missing" && disk watch "$missing" && mv "$missing" "$HOME/moved" || exit 1
disk scan --json | jq -e --arg p "$missing" --arg c "$cache" '
  .gone_watched==[$p] and (.partial|not) and
  any(.items[]; .path==$c and .group=="candidate")' >/dev/null || exit 1
disk unwatch "$missing" --json | jq -e --arg p "$missing" '.path==$p' >/dev/null || exit 1
disk scan --json | jq -e --arg p "$root" '.gone_watched==[] and .watched==[$p]' >/dev/null || exit 1
echo "PASS: a missing watch leaves other candidates eligible and can be unwatched"
