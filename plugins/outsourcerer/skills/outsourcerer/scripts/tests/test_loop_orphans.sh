#!/usr/bin/env bash
# Real signals and fake delegates only. Python starts Bash with SIGINT enabled.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
export HOME="$OSRC_TEST_ROOT/h" OSRC_HOME="$OSRC_TEST_ROOT/o"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_CLOUD_ACK=1 OSRC_NO_ADVISE=1 OSRC_NOTIFY=0
unset OSRC_JOB_DIR OSRC_CASH_CAP OSRC_SPEND_OK OSRC_CAPS
cat > "$OSRC_TEST_ROOT/run" <<'SH'
args=("$@"); set --
OSRC_SOURCED=1
. "$ENGINE" >/dev/null 2>&1
_new_job_id() { printf '%s' "$CASE"; }
_osrc_heavy_gate() { OSRC_HEAVY_MODE=run; }
_verdict_loop() {
  if [ "${KILL_AFTER_CHECK:-}" = "$2" ]; then kill -KILL "$$"; fi
}
osrc_lane_billing() { echo metered; }
SCRIPT_PATH="$OSRC_TEST_ROOT/mock"
case "${args[0]}" in tick) _osrc_sweep_tick ;; *) cmd_loop "${args[@]}" ;; esac
SH
cat > "$OSRC_TEST_ROOT/mock" <<'SH'
#!/usr/bin/env bash
d="$OSRC_HOME/loops/$CASE"
yes=0
if [ "$1" = --spend-ok ]; then yes=1; shift; fi
model="$3"
if [ "$model" = "${PAID:-none}" ] && [ "$yes" = 0 ]; then
  printf 'EVENT approval dv 1 paid-lane\nNEXT mock\nERROR: spend gate: denied\n'
  exit 1
fi
printf '%s %s %s %s\n' "$OSRC_LOOP_RUN_ID" "$model" "$yes" "${OSRC_CASH_CAP:-none}" >> "$d/calls"
printf '%s\n' "$4" > "$d/prompt"
if [ -n "${COST:-}" ]; then
  printf '{"run_id":"%s","cost_usd":"%s"}\n' "$OSRC_LOOP_RUN_ID" "$COST" >> "$OSRC_HOME/ledger.jsonl"
fi
if [ "$model" = "${SLEEP_ON:-none}" ]; then
  ( trap '' TERM; exec sleep 35 ) &
  echo "$$ $!" > "$d/sleeping"
  wait
fi
if [ "$model" = "${BLOCK_ON:-none}" ]; then echo "OSRC::BLOCKED need input"; fi
exit 0
SH
chmod +x "$OSRC_TEST_ROOT/mock" || exit 1
export ENGINE="$HERE/../outsourcerer.sh"
python3 -I - "$OSRC_TEST_ROOT" <<'PY'
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root = Path(sys.argv[1])
loops = root / "o/loops"
passed = 0
processes = []


def ok(message):
    global passed
    passed += 1
    print("PASS:", message, flush=True)


def start(case, *args, **env):
    def enable_interrupt():
        signal.signal(signal.SIGINT, signal.SIG_DFL)

    with (root / "log").open("ab") as log:
        p = subprocess.Popen(["bash", "run", *args], cwd=root, stdin=subprocess.DEVNULL,
                             preexec_fn=enable_interrupt if os.name == "posix" else None,
                             env=dict(os.environ, CASE=case, **env), stdout=log, stderr=log)
    processes.append(p)
    return p


def run(case, rc, *args, **env):
    p = start(case, *args, **env)
    assert p.wait(timeout=60) == rc, (case, p.returncode, (root / "log").read_text()[-900:])


def wait_for(fn):
    end = time.monotonic() + 30
    while not fn():
        if time.monotonic() > end:
            raise AssertionError((root / "log").read_text()[-900:])
        time.sleep(.05)


def live(pid):
    stat = subprocess.run(["ps", "-p", str(pid), "-o", "stat="], stdout=subprocess.PIPE).stdout
    return bool(stat.strip()) and b"Z" not in stat


def calls(case):
    return (loops / case / "calls").read_text().splitlines()


def cancel(case, sig, *args, **env):
    p = start(case, *args, **env)
    f = loops / case / "sleeping"
    wait_for(lambda: f.exists() and len(f.read_text().split()) == 2)
    pids = [int(n) for n in f.read_text().split()]
    assert all(map(live, pids))
    p.send_signal(sig)
    assert p.wait(timeout=30) in (-sig, 128 + sig)
    return pids


# Shared helpers must leave the group of whatever starts them, or ending a loop ends them too.
scripts = Path(os.environ["ENGINE"]).parent
not_shared = ("__runjob", '"$shimf"', '"$broker"', "_cloudrun_winpty_broker", '"${cmd[@]}"', "sudo|doas", "setsid nohup")
for source in [scripts / "outsourcerer.sh", *sorted((scripts / "lib").glob("*.sh"))]:
    lines = source.read_text(encoding="utf-8").splitlines()
    for n, line in enumerate(lines):
        code = line.split(" #")[0]
        if not code.lstrip().startswith("#") and "nohup " in code and ("&" in code or code.endswith("\\")) and not any(x in line for x in not_shared):
            assert "set -m" in "\n".join(lines[max(0, n - 3):n + 1]), (source.name, n + 1, line)
ok("every shared helper starts in its own process group")

verify = ["verify", "-m", "haiku", "--check", "true", "--max", "2", "fix"]
ladder = ["escalate", "--ladder", "haiku,opus", "--per-tier", "1", "--max", "3",
          "--check", 'grep -q " opus " "$OSRC_HOME/loops/$CASE/calls" || { echo FAIL-low; false; }', "fix"]
try:
    if os.name == "posix":
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            case = "signal-" + str(int(sig))
            children = cancel(case, sig, *verify, SLEEP_ON="haiku")
            wait_for(lambda: not any(map(live, children)))
            assert not (loops / case / "delegate.json").exists()
            ok(sig.name + " drained the delegate and stubborn child")

        children = cancel("tick", signal.SIGKILL, *verify, SLEEP_ON="haiku")
        record = loops / "tick/delegate.json"
        original = json.loads(record.read_bytes())
        for key, value in (("start", "different"), ("job", "other-a1-delegate"), ("pid", os.getpid())):
            record.write_text(json.dumps(dict(original, **{key: value})))
            run("tick", 1, "resume", "tick")
            run("tick", 0, "tick")
            assert all(map(live, children)) and len(calls("tick")) == 1
            ok("mismatched " + key + " prevented both a signal and another launch")
        record.unlink()
        run("tick", 1, "resume", "tick")
        assert all(map(live, children)) and len(calls("tick")) == 1
        record.write_text(json.dumps(original))
        run("tick", 0, "tick")
        wait_for(lambda: not any(map(live, children)))
        assert not record.exists()
        ok("a missing record fails closed and the regular tick reaps a proven orphan")

        children = cancel("climb", signal.SIGKILL, *ladder, "--spend-ok", SLEEP_ON="opus")
        run("climb", 3, "resume", "climb", PAID="opus")
        wait_for(lambda: not any(map(live, children)))
        assert (loops / "climb/state").read_text().strip() == "needs-approval"
        assert len(calls("climb")) == 2
        run("climb", 0, "resume", "climb", "--spend-ok", PAID="opus")
        assert calls("climb") == ["climb-a1 haiku 1 none", "climb-a2 opus 1 none", "climb-a3 opus 1 none"]
        assert "FAIL-low" in (loops / "climb/prompt").read_text()
        rows = (loops / "climb/receipts.tsv").read_text().splitlines()
        assert [r.split("\t")[5] for r in rows] == ["fail", "interrupted", "pass"]
        ok("resume cleans up first, keeps feedback, charges the kill and asks again on rung two")

        run("verdict", -signal.SIGKILL, *ladder, KILL_AFTER_CHECK="1")
        run("verdict", 0, "resume", "verdict")
        assert [line.split()[1] for line in calls("verdict")] == ["haiku", "opus"]
        ok("a kill after grading but before the receipt cannot repeat the cheap rung")

        children = cancel("limit", signal.SIGKILL, *ladder, "--max", "1", SLEEP_ON="haiku")
        run("limit", 2, "resume", "limit")
        wait_for(lambda: not any(map(live, children)))
        assert len(calls("limit")) == 1 and (loops / "limit/state").read_text().strip() == "max_turns"
        ok("a kill on the last allowed attempt grants no extra attempt")

    run("cash", 3, *ladder, BLOCK_ON="opus", OSRC_CASH_CAP="3", COST="1")
    run("cash", 1, "resume", "cash", OSRC_CASH_CAP="4")
    run("cash", 0, "resume", "cash", COST="1")
    assert calls("cash") == ["cash-a1 haiku 0 3", "cash-a2 opus 0 2", "cash-a3 opus 0 1"]
    assert json.loads((loops / "cash/ladder.json").read_bytes())["spent"] == "3"
    ok("cash remaining follows the original limit across a block and resume")

    run("spent", 3, *ladder, BLOCK_ON="haiku", OSRC_CASH_CAP="1", COST="1")
    run("spent", 3, "resume", "spent")
    assert len(calls("spent")) == 1
    ok("no delegation with an exhausted cap")

    run("unknown", 3, *ladder, BLOCK_ON="haiku", OSRC_CASH_CAP="1")
    run("unknown", 3, "resume", "unknown")
    assert len(calls("unknown")) == 1
    ok("missing metered cost cannot restore the original cash allowance")

    run("expired", 3, *ladder, "--max-minutes", "0.05", BLOCK_ON="haiku")
    time.sleep(3.1)
    run("expired", 2, "resume", "expired")
    assert len(calls("expired")) == 1 and (loops / "expired/state").read_text().strip() == "max_time"
    ok("time stopped still counts against the deadline")

    run("frozen", 3, *ladder, BLOCK_ON="opus")
    meta = loops / "frozen/meta.json"
    doc = json.loads(meta.read_bytes())
    doc["check"] = "touch changed"
    meta.write_text(json.dumps(doc))
    run("frozen", 1, "resume", "frozen")
    assert not (root / "changed").exists() and len(calls("frozen")) == 2
    ok("a changed check cannot run")

    run("last", 3, *ladder, "--check", "false")
    run("last", 1, "resume", "last")
    assert len(calls("last")) == 2
    ok("an exhausted final rung stays closed")
finally:
    for p in processes:
        if p.poll() is None:
            p.kill()
            p.wait()
    for record in loops.glob("*/delegate.json"):
        active = record.with_name("delegate.active")
        if active.is_file():
            record.write_bytes(active.read_bytes())
        run(record.parent.name, 0, "tick")
print("RESULT: %d passed, 0 failed" % passed)
PY
