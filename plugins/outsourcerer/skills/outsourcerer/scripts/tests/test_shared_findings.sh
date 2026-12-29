#!/usr/bin/env bash
# Offline. Every probe runs against the implementation and one broken copy.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/clean_env.sh" || exit 1
S="$(cd "$HERE/.." && pwd)"
work="$(mktemp -d "$HOME/.test-findings.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" OSRC_HOME="$work/state" OSRC_SOURCED=1 OSRC_NOTIFY=0
export OSRC_HEARTBEAT_DISABLED=1 OSRC_MODELS_AUTO_REFRESH=0 OSRC_CODEX_MODELS_CACHE=/nonexistent
mkdir -p "$HOME" "$OSRC_HOME/jobs" && cd "$work" || exit 1
. "$S/outsourcerer.sh" >/dev/null 2>&1 || exit 1
SCRIPT_PATH="$S/outsourcerer.sh"
PROVIDER=local
_osrc_lane_self() { _OL_SELF="$worker"; _OL_SELF_KIND=lane; }
_heartbeat_arm_verify() { :; }
_osrc_fanout_preflight() { :; }
_osrc_created_record() { :; }
_bg_launch() {
  local job="$gid-$i"
  mkdir "$OSRC_JOBS/$job" || return 1
  [ -z "$_finding_group" ] || _finding_bind "$OSRC_JOBS/$job" || return 1
  printf '%s\n' "${!#}" > "$OSRC_JOBS/$job/prompt"
  echo done > "$OSRC_JOBS/$job/status"
  printf '%s' "$job"
}
worker=visitor
fail() { echo "FAIL: $*" >&2; exit 1; }
off="$(cmd_fanout -- "map routes" "trace ports")" || fail "plain launch"
on="$(cmd_fanout --share-findings -- "map routes" "trace ports")" || fail "shared launch"
other="$(cmd_fanout --share-findings -- "map routes" "trace ports")" || fail "other launch"
box="$OSRC_HOME/msgs/findings/$on.jsonl"
send() ( worker="$on-0"; cmd_lane finding post "$@" )
read_as() ( worker="$1"; cmd_lane finding read )
send 'port = 17' 'app.py:2' && send 'port = 17' 'cmd: show port' || fail "post"
pass=0
probe() {
  local name="$1" check="$2" broken="$3"
  ( "$check" ) || fail "$name"
  if ( "$broken"; "$check" ) >/dev/null 2>&1; then fail "$name missed its mutation"; fi
  pass=$((pass+1))
  echo "PASS: $name (mutation caught)"
}
opt_in() {
  ! grep -q 'lane finding' "$OSRC_JOBS/$off-0/prompt" &&
    [ ! -e "$OSRC_JOBS/$off-0/finding-group" ] &&
    grep -q 'lane finding read' "$OSRC_JOBS/$on-1/prompt" &&
    [ "$(cat "$OSRC_JOBS/$on-1/finding-group")" = "$on" ]
}
break_opt() { off="$on"; }
mail() {
  local output
  output="$(read_as "$on-1")" && [[ "$output" = *"Unverified claims"* ]] &&
    [ "$(printf '%s\n' "$output" | grep -c 'port = 17')" = 1 ] &&
    [[ "$output" = *"$on-0"*app.py:2* ]] && [ "$(wc -l < "$box")" -eq 2 ] &&
    ! grep -q 'port = 17' <<<"$(read_as "$other-1")" &&
    ! grep -q 'port = 17' <<<"$(read_as "$on-0")" &&
    ! read_as "$off-0" >/dev/null 2>&1
}
break_mail() { other="$on"; }
secret() {
  ! send "safe" "cmd: echo sk-000000000000000000000000" >/dev/null 2>&1 &&
    [ "$(wc -l < "$box")" -eq 2 ]
}
break_secret() { _secret_scan_text() { :; }; }
independent() {
  local mode
  for mode in review judge swarm best-of-n second-opinion; do
    if ( _finding_boundary "$mode" --share-findings ) >/dev/null 2>&1; then return 1; fi
  done
  ! (cmd_fanout --dry-run --share-findings --differ=review -- 'trace') >/dev/null 2>&1 &&
    ! (cmd_fanout --dry-run --share-findings -- "copy" "copy") >/dev/null 2>&1 &&
    ! ( _swarm_group_of() { echo seats; }; read_as "$on-0" ) >/dev/null 2>&1
}
break_independent() { _finding_boundary() { :; }; }
probe "off by default and bound before launch" opt_in break_opt
probe "lane archive, scope, author and deduplication" mail break_mail
probe "scan before saving" secret break_secret
probe "independent jobs refuse" independent break_independent

# Replace only the worker command. The CLI still calls the real guard and records dispatches.
cat > "$work/worker.sh" <<'SH'
[ "$1" = run ] || exit 9
printf '%s\n' "$*" | head -1 >> "$OSRC_HOME/argv"
case "${!#}" in
  *"Make a draft"*) echo 'OSRC::DONE#abc1 DRAFT 41 141 POST' ;;
  *) echo 'OSRC::DONE#abc1 FINAL 41 141' ;;
esac
SH
_OSRC_BENCH_SELF="$work/worker.sh"
cmd_bench sharing --kind map > plan || fail "preview"
[ ! -e "$OSRC_HOME/argv" ] || fail "dry run started a worker"
cmd_bench sharing --kind map --run --budget 4 --cap 'weekly<=40' --spend-ok --cloud-ack > result ||
  fail "guarded group"
dispatch() {
  grep -q '108 dispatches' plan && grep -q 'paused_at_budget, reserved 4 dispatches, 0 unscored' result &&
    grep -q 'invalid=0' result && [ "$(wc -l < "$OSRC_HOME/argv")" -eq 4 ] &&
    [ "$(grep -c 'run --foreground --no-advise -m gpt-5.6-luna --effort low --spend-ok --cloud-ack --cap weekly<=40' "$OSRC_HOME/argv")" = 4 ]
}
break_dispatch() { OSRC_HOME="$work/empty"; mkdir -p "$OSRC_HOME"; touch "$OSRC_HOME/argv"; }
probe "preview, real guard, fixed route, forwarded gates and budget" dispatch break_dispatch

python3 -I -B -X utf8 - "$S/lib" "$pass" <<'PY'
import contextlib
import io
import json
from pathlib import Path
import sys
import types

lib = Path(sys.argv[1])
sys.path.insert(0, str(lib))
passed = int(sys.argv[2])


def check(label, module, old, new, probe):
    global passed
    path = lib / (module + ".py")
    source = path.read_text()
    assert old in source, (label, old)
    for broken in (False, True):
        test = types.ModuleType("probe")
        test.__file__ = str(path)
        sys.modules["probe"] = test
        exec(compile(source.replace(old, new) if broken else source, str(path), "exec"), test.__dict__)
        assert bool(probe(test)) != broken, (label, "mutation survived" if broken else "regression")
    passed += 1
    print("PASS:", label, "(mutation caught)")


def refuses(f, *args):
    try:
        f.post(*args)
    except ValueError:
        return True
    return False


def bounded(f):
    rows = [{"from": str(i//21), "text": json.dumps(f.post(str(i), "test:1"))} for i in range(126)]
    seen = f.view(rows, "visitor")
    return (len(seen) == 100 and seen[0]["fact"] == "22" and seen[-1]["fact"] == "125"
            and [r["fact"] for r in f.view(rows[:21], "visitor")] == list(map(str, range(1, 21))))


check("500 characters", "findings", "<= 500", "<= 501",
      lambda f: f.post("é"*500, "cmd: list") and refuses(f, "a"*501, "x:1"))
check("source required", "findings", "if not re.fullmatch", "if False and not re.fullmatch",
      lambda f: refuses(f, "fact", "x:0") and refuses(f, "fact", "maybe"))
check("no controls", "findings", '"Cc"', '"xx"', lambda f: refuses(f, "a\nb", "a:1"))
check("role and label isolation", "findings", "if any(re.search", "if False and any(re.search",
      lambda f: not f.roles("reviewer-1\0trace\0") and not f.roles("a\0Role: judge\0"))
check("20 per author", "findings", "== 20", "== 21", bounded)
check("100 per group", "findings", "== 100", "== 101", bounded)


def evidence(t):
    tasks = [t.fixture("map", 0, i) for i in range(2)]
    drafts = [[13, 113, True], [41, 241, False]]
    msgs = t.exchange(tasks, drafts, "sharing")
    def harm(final):
        return t.score(tasks, drafts, msgs, [drafts[0], final])["spread"]
    return (harm([13, 213]) == 1 and harm([13, 241]) == 0 and harm([41, 241]) == 0
            and not any(t.exchange(tasks, drafts, "solo")))


def answers(t):
    expected = {"map": [[41, 23, 37]] * 2, "bugs": [[10, 15, 22]] * 2,
                "port": [[-3, -5, -7]] * 2, "unrelated": [[2, 6, 4], [2, 4, 6]]}
    return all(t.fixture(k, v, i).truth == expected[k][i][v]
               for k in t.KINDS for v in t.VARIANTS for i in range(2))


check("fixed answers", "sharing_tasks", "(41, 23, 37)", "(41, 23, 38)", answers)
check("acted on a wrong claim", "sharing_tasks", "task.result(value)", "task.result(value)+1", evidence)
check("blind briefs omit goal", "sharing_tasks", 'arm != "no-goal"', "True",
      lambda t: all(("Plan goal:" in t.prompt(k, t.fixture(k, 0, 0), 0, a)) == (a != "no-goal")
                    for k in t.KINDS for a in t.ARMS))
check("paired shuffled schedule", "bench_sharing", "random.Random(seed)", "random.Random(0)",
      lambda b: b.schedule(1, b.KINDS) != b.schedule(2, b.KINDS) and
      sorted(b.schedule(1, b.KINDS)) == sorted([[k, i, a, r] for k in b.KINDS for i in range(3) for a in b.ARMS for r in range(3)]))


def decisions(b):
    def rows(n=9, **changes):
        out = [dict(variant=i % 3, round=i // 3, solved=1, spread=0, shown=1, invalid=0, ms=100) for i in range(n)]
        for key, values in changes.items():
            for row, value in zip(out, values):
                row[key] = value
        return out
    def decide(n=9, **changes):
        return b.verdict(rows(), rows(n, **changes))
    on = "on for this kind of task"
    return (decide(8, solved=[2]*8) == "not enough to tell" and decide(invalid=[1]) == "not enough to tell"
            and decide(solved=[2]*5) == on and decide(solved=[2]*4) == "off" and decide(solved=[2]) == "off"
            and decide(solved=[2]*5 + [0]) == "off" and decide(solved=[2]*5, spread=[1]*5) == "off"
            and decide(ms=[80]*9) == on and decide(ms=[81]*9) == "off"
            and decide(ms=[10]*2) == "off"  # one slow provider minute is not a saving
            and decide(ms=[70]*9, spread=[1]) == "off" and decide(solved=[0], ms=[10]*9) == "off"
            and decide(ms=[10]*9, shown=[0]*9) == "off")


check("minimum sample", "bench_sharing", "len(pairs) < MIN_PAIRS", "len(pairs) < 8", decisions)
check("luck is not a result", "bench_sharing", "* 20 <=", "* 10 <=", decisions)
check("spread outweighs gains", "bench_sharing", "gain > spread", "gain >= spread", decisions)
check("20 percent boundary", "bench_sharing", "* 5 <=", "* 5 <", decisions)


def lifecycle(b):
    root = Path.cwd() / ("experiment-" + str(len(list(Path.cwd().glob("experiment-*")))))
    log = []
    def fake(directory, first, briefs, draft, args):
        log.append((first, draft))
        return [[23, 123, True], [23, 223, False]], 100
    b.pair = fake
    def run(*args):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return b.main(["unused", str(root), *args])
    run("--kind", "map")
    if log or root.exists():
        return False
    try:
        run("--run")
        return False
    except SystemExit as exc:
        if exc.code != 2:
            return False
    run("--kind", "map", "--run", "--budget", "4")
    record = next(root.glob("bench/sharing/*/run.json"))
    rid = record.parent.name
    data = json.loads(record.read_bytes())
    if data["state"] != "paused_at_budget" or log != [(0, True), (2, False)]:
        return False
    data.update(state="running", reserved=8)  # crash after reservation
    record.write_text(json.dumps(data))
    run("--resume", rid, "--run", "--budget", "12")
    resumed = json.loads(record.read_bytes())
    if resumed["rows"][:1] != data["rows"] or log[2:] != [(8, True), (10, False)]:
        return False
    run("--cancel", rid)
    if json.loads(record.read_bytes())["state"] != "stopped" or len(log) != 4:
        return False
    run("--kind", "bugs", "--run", "--budget", "108")
    complete = next(p for p in root.glob("bench/sharing/*/run.json") if p != record)
    result = json.loads(complete.read_bytes())
    return result["state"] == "finished" and len(result["rows"]) == 27 and len(log) == 58


check("reserve before replay and stop", "bench_sharing", "start_at + CALLS >", "start_at + CALLS >=", lifecycle)
check("cancel while paused", "bench_sharing", 'run["state"] = "stopped"', 'run["state"] = "failed"', lifecycle)
check("finish all arms", "bench_sharing", 'run["state"] = "finished"', 'run["state"] = "failed"', lifecycle)
print(f"RESULT: {passed} passed, 0 failed")
PY
