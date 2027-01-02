#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1
set -eu
trap 'echo "quiet jobs failed at line $LINENO" >&2' ERR
s=$(cd "$(dirname "$0")/.." && pwd)
test_home=$(mktemp -d) || exit 1
export HOME="$test_home" OSRC_HOME="$test_home/state"
trap 'status=$?; rm -rf "$test_home"; exit "$status"' EXIT
mkdir -p "$OSRC_HOME"
. "$s/lib/quiet_jobs.sh"
printf '{}\n{}\n{}\n{}\n' > "$OSRC_HOME/created.jsonl"
test "$(OSRC_CLEANUP_LSOF_TIMEOUT=25 _quiet_scan_limit)" = 250
token=leader
empty_check() { test "$token" = leader; }
_quiet_run heartbeat 300 empty_check
test -z "$(_quiet_warning)"
receipt="$OSRC_HOME/heartbeat/check-heartbeat.json"
jq -e '.name=="heartbeat" and .started<=.finished and .interval==300 and .count==1 and .result=="nothing found"' "$receipt" >/dev/null
mkdir "$OSRC_HOME/heartbeat/leader"
echo '{"token":"leader"}' > "$OSRC_HOME/heartbeat/leader/owner.json"
export OSRC_HEARTBEAT_DISABLED=0 OSRC_FLEET_SUPERVISION=1 OSRC_PLATFORM=darwin
failed_check() { return 17; }
rc=0
_quiet_run heartbeat 300 failed_check || rc=$?
test "$rc" = 17
jq -e '.result=="failed"' "$receipt" >/dev/null
known=0
if jq -e '.boot' "$receipt" >/dev/null; then known=1; fi
test "$(_quiet_warning)" = "$(if [ "$known" = 1 ]; then echo "Background check failed: heartbeat"; fi)"
test -z "$(OSRC_HEARTBEAT_DISABLED=1 _quiet_warning)"
test -z "$(OSRC_FLEET_SUPERVISION=0 _quiet_warning)"
(
  . "$s/lib/lanemsg.sh"
  _ready_lanes() { echo local; }
  _session_limits() { :; }
  _osrc_brief_caps() { :; }
  _conserve_reco() { :; }
  have() { return 1; }
  _plan_lanes_meter() { :; }
  _exclude_notice_line() { :; }
  _osrc_lane_msg_inbox_line() { :; }
  _mode_read() { return 1; }
  _mode_menu() { :; }
  OSRC_BRIEF_NO_HEAL=1 cmd_brief
) > "$HOME/brief"
test "$(grep -cx 'Background check failed: heartbeat' "$HOME/brief" || :)" = "$known"
_quiet_run heartbeat 300 empty_check
jq -e '.count==3 and .result=="nothing found"' "$receipt" >/dev/null
test -z "$(_quiet_warning)"
fail=0
check() { if ! "$@"; then echo "FAIL $*"; fail=1; fi; }
(
  set +eu
  export OSRC_HOME="$test_home/wiring"
  mkdir -p "$OSRC_HOME"
  . "$s/outsourcerer.sh" >/dev/null 2>&1
  export OSRC_HEARTBEAT_DISABLED=0 OSRC_PLATFORM=darwin OSRC_FLEET_SUPERVISION=1
  mkdir -p "$OSRC_HOME/plans/sample" "$OSRC_HOME/owners/team" "$OSRC_HOME/sendq/.fleet"
  touch "$OSRC_HOME/owners/team/lane" "$OSRC_HOME/plans/sample/auto.log"
  echo '{"mode":"on"}' > "$OSRC_HOME/plans/sample/auto.json"
  _osrc_sweep_tick() { :; }
  _pa_eval() { PA_MOVE=1; }
  _pa_set() { :; }
  cmd_plan_run() { return "$code"; }
  _sv_observe_emit() { SV_K=done; }
  for code in 0 2 3 4 124 1; do
    (cmd_plan_keep sample)
    expected="found 1"; [ "$code" != 1 ] || expected=failed
    check jq -e --arg result "$expected" '.result==$result' "$OSRC_HOME/plans/sample/quiet.json"
  done
  _sv_observe_emit() { SV_K=running; SV_STOPPED=0; SV_WT=""; return 1; }
  _osrc_limit_sweep() { :; }
  _pa_sweep() { :; }
  _sv_remote_poll() { :; }
  _osrc_notify_drain() { :; }
  _sv_observe_all beacon && fail=1
  _sv_bounded() { return 0; }
  _sv_underused() { :; }
  _quiet_job() { echo "$*" >> "$HOME/calls"; }
  (_sv_main team 1 lane) > "$HOME/poll" 2>&1
  check test -s "$OSRC_HOME/supervise/team/alive"
  check grep -q 'observation failed for lane' "$HOME/poll"
  check test ! -s "$HOME/calls"
  . "$s/lib/quiet_jobs.sh"
  mkdir -p "$OSRC_HOME/sessions"
  ( _state_lock_acquire "$OSRC_HOME/sessions/fleet-main" || exit 1
    trap '_state_lock_release "$OSRC_HOME/sessions/fleet-main"' EXIT
    _quiet_run heartbeat 300 _quiet_beacon_checks
    jq -e '.result=="nothing found"' "$OSRC_HOME/heartbeat/check-heartbeat.json"
  ) || { echo "FAIL fleet lock"; fail=1; }
  _state_jsonl_read() { echo malformed; }
  . "$s/lib/disk_sweep.sh"
  ticks=0
  _loop_tick() { ticks=$((ticks+1)); return 1; }
  _sv_observe_all beacon || :
  _main_locked() { return 75; }
  _quiet_run heartbeat 300 _quiet_beacon_checks 2>/dev/null
  check test "$ticks" = 1
  check jq -e '.result=="failed: delegates obligations"' "$OSRC_HOME/heartbeat/check-heartbeat.json"
  check test "$(find "$OSRC_HOME/heartbeat" -name 'check-*.json' | wc -l)" -eq 1
  exit "$fail"
) || fail=1
. "$s/lib/watch_health.sh"
_ws_root() { echo "$OSRC_HOME/watchsvc"; }
_ws_mine() { return 0; }
_sv_now() { date +%s; }
_sv_bounded() { return 124; }
_ws_log() { echo "$*" >> "$OSRC_HOME/watchsvc/service.log"; }
mkdir -p "$OSRC_HOME/watchsvc/run.lock"
echo 42 > "$OSRC_HOME/watchsvc/run.lock/pid"
iv=7 _ws_cycle 60
check jq -e '.timeout==60 and .interval==7' "$OSRC_HOME/heartbeat/check-watcher.json"
check test "$(_quiet_warning)" = "$(if [ "$known" = 1 ]; then echo "Background check failed: watcher"; fi)"
touch "$OSRC_HOME/watchsvc/stopping"
check test -z "$(_quiet_warning)"
python3 -I -B - "$s/lib" "$OSRC_HOME" <<'PY'
from pathlib import Path
import sys
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
import quiet_jobs as q
import hub_server as hub
q.boot_id = lambda: "test-boot"

import os
home = Path(sys.argv[2]) / "clock"
def row(name):
    return q.read(q.path_for(home, name))

owners = {
    "heartbeat": "heartbeat/leader/owner.json",
    "cleanup": "heartbeat/leader/owner.json",
    "watcher": "watchsvc/run.lock/pid",
    "disk": "disk-policy/monitor.lock/owner",
    "hub-limits": "hub/serve.json",
    "hub-refresh": "hub/serve.json",
    "plan/example": "plans/example/keeper.lock/owner",
}
def start(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('{"token":"test","pid":42}', encoding="utf-8")
    if path.name == "serve.json":
        return q.hold_server(path)

errors = []
def expect(label, expected=""):
    got = q.warning(home)
    if got != expected:
        errors.append((name, label, expected, got))

for name, relative in owners.items():
    home = Path(sys.argv[2]) / "clock" / name
    owner = home / relative
    handle = start(owner)
    if name.startswith("plan/"):
        (home / "plans/example/auto.json").write_text('{"mode":"on"}', encoding="utf-8")
    with patch.object(q.time, "monotonic", return_value=1000) as clock:
        with q.Check(home, name, 20, 90):
            pass
        expect("healthy")
        with patch.object(q.time, "time", return_value=9999999999):
            expect("slept")
        clock.return_value += 20
        q.record(home, name, "old", 20, timeout=90)
        q.record(home, name, "new", 20, timeout=90)
        q.record(home, name, "old", 0, "failed")
        assert row(name)["finished"] is None and row(name)["token"] == "new"
        clock.return_value = 1110
        expect("at deadline")
        clock.return_value += 1
        expect("overdue", "Background check overdue: " + name)
        q.record(home, name, "new", 0, "failed")
        expect("failed", "Background check failed: " + name)
        with patch.object(q, "boot_id", return_value=None):
            expect("unknown boot")
        with patch.object(q, "boot_id", return_value="next"):
            expect("rebooted")
        os.utime(owner, ns=(owner.stat().st_atime_ns, owner.stat().st_mtime_ns + 1000000))
        expect("restarted")
        with patch.object(q, "owner_age", return_value=111):
            expect("restart missed first pass", "Background check overdue: " + name)
        with q.Check(home, name, 20, 90) as failed:
            failed.result = "failed"
        if handle:
            handle.close()
        else:
            owner.unlink()
        expect("stopped")
        if handle:
            owner.unlink()
assert not errors, errors

home = home / "all"
handles = [start(home / rel) for rel in set(owners.values())]
(home / "plans/example/auto.json").write_text('{"mode":"on"}', encoding="utf-8")
for name in owners:
    with q.Check(home, name, 30, 60) as check:
        check.result = "failed"
assert sum(name in q.warning(home) for name in owners) == 5, q.warning(home)
with q.Check(home, "cleanup", 30, 60):
    pass
with patch.object(q.time, "monotonic", return_value=q.time.monotonic() + 91):
    line = q.warning(home)
    assert "overdue: cleanup" in line and "failed: disk" in line, line
for handle in handles:
    if handle:
        handle.close()
home = home / "api"
start(home / owners["heartbeat"])

class StopLoop(BaseException):
    pass

class FakeHub:
    checked_export = hub.Hub.checked_export
    osrc_home = str(home)
    last_poll = export_end = export_took = 0
    def record(self):
        pass
    def note_error(self, exc):
        raise exc

with patch.object(hub.time, "sleep", side_effect=StopLoop):
    try:
        hub.Hub.refresh_loop(FakeHub())
    except StopLoop:
        pass
assert row("hub-refresh")["result"] == "skipped: idle"

# Run main's startup thread synchronously. A saved export can serve requests
# during the first refresh, and Ctrl-C must retire even a failed receipt.
from unittest.mock import MagicMock
startup = MagicMock(osrc_home=str(home))
startup.checked_export = hub.Hub.checked_export.__get__(startup)
def cold():
    first = row("hub-refresh")
    assert first["timeout"] == hub.EXPORT_SECS and first["finished"] is None
    with patch.object(q.time, "monotonic", return_value=q.time.monotonic() + 75):
        assert not q.warning(home)
    export_clock.return_value += 2
    raise RuntimeError("cold export")
startup.run_export = hub.Hub.run_export.__get__(startup)
startup._export.side_effect = lambda *args: cold()
startup.last_poll = q.time.time()
real_hub = hub.Hub
def refresh_once():
    with patch.object(hub.time, "sleep", side_effect=StopLoop):
        try:
            real_hub.refresh_loop(startup)
        except StopLoop:
            pass

def limits_once():
    with patch.object(hub.time, "sleep", side_effect=[None, StopLoop]):
        try:
            real_hub.limits_loop(startup)
        except StopLoop:
            pass

def check_passes():
    refresh_once()
    assert row("hub-refresh")["result"] == "skipped: resting"
    expect("rest after failure", "Background check failed: hub-refresh")
    startup.last_poll = 0
    refresh_once()
    expect("idle after failure", "Background check failed: hub-refresh")
    startup.last_poll = q.time.time()
    startup.export_took = 0
    startup.last_state_mtime = 0
    startup.state_mtime.return_value = 0
    startup.cache_ts = q.time.time()
    refresh_once()
    expect("unchanged after failure", "Background check failed: hub-refresh")
    startup.state_mtime.return_value = 1
    startup.run_export = MagicMock()
    refresh_once()
    expect("refresh recovered")
    with patch.object(hub.subprocess, "run") as run:
        run.return_value.returncode = 1
        limits_once()
        expect("limits failure", "Background check failed: hub-limits")
        startup.export_lock.acquire.return_value = False
        limits_once()
        expect("export running", "Background check failed: hub-limits")
        startup.last_poll = 0
        limits_once()
        expect("idle limits", "Background check failed: hub-limits")
        startup.last_poll = q.time.time()
        startup.export_lock.acquire.return_value = True
        run.return_value.returncode = 0
        run.return_value.stdout = '{"limits":[]}'
        limits_once()
        expect("limits recovered")
startup.refresh_loop.side_effect = check_passes
(home / "hub").mkdir(exist_ok=True)
argv = ["hub", "--page", "page", "--engine", "engine", "--state-home", str(home), "--no-open"]
with patch.object(sys, "argv", argv), patch.object(hub, "Hub", return_value=startup), \
     patch.object(hub, "HubHTTPServer") as server, patch.object(hub.threading, "Thread") as thread, \
     patch("builtins.print"):
    thread.side_effect = lambda target, daemon: MagicMock(start=target)
    server.return_value.server_address = ("localhost", 0)
    server.return_value.serve_forever.side_effect = KeyboardInterrupt
    with patch.object(q.time, "monotonic", return_value=q.time.monotonic()) as export_clock:
        hub.main()
assert isinstance(startup.note_error.call_args.args[0], RuntimeError)
assert not q.warning(home)

import fcntl
serve = home / "hub/serve.json"
with serve.open(encoding="utf-8") as reader:
    fcntl.flock(reader, fcntl.LOCK_SH)
    with patch.object(q.time, "sleep", side_effect=lambda _: fcntl.flock(reader, fcntl.LOCK_UN)):
        lease = q.hold_server(serve)
    if lease is None:
        errors.append("lost lease to brief reader")
    else:
        assert q.owner_stamp(home, "hub-refresh")
        lease.close()
with serve.open(encoding="utf-8") as descriptor:
    with patch.object(q, "open", return_value=descriptor, create=True), \
         patch.object(fcntl, "flock", side_effect=OSError):
        assert q.hold_server(serve) is None
    if not descriptor.closed:
        errors.append("leaked lease descriptor")

# Exercise the actual projects response without opening a port.
from types import SimpleNamespace
service = SimpleNamespace(osrc_home=str(home), note_tab=lambda: None, warming=False,
                          first_export=SimpleNamespace(wait=lambda timeout: True),
                          projects_payload=lambda: ({"projects": []}, ""))
handler = hub.make_handler(service)
payload = {}
request = SimpleNamespace(path="/api/projects", _host_ok=lambda: True, _token_ok=lambda: True,
                          _send_json=payload.update)
with q.Check(home, "heartbeat", 300) as check:
    check.result = "failed"
handler.do_GET(request)
assert payload["background_warning"] == "Background check failed: heartbeat"
payload.clear()
with q.Check(home, "heartbeat", 300):
    pass
handler.do_GET(request)
assert "background_warning" not in payload
class Busy(FakeHub):
    last_poll = q.time.time()
    last_state_mtime = 0
    def state_mtime(self):
        return 1
    def run_export(self):
        raise hub.ExportBusy("occupied")
    def note_error(self, exc):
        assert isinstance(exc, hub.ExportBusy)

with patch.object(hub.time, "sleep", side_effect=StopLoop):
    try:
        hub.Hub.refresh_loop(Busy())
    except StopLoop:
        pass
if row("hub-refresh")["result"] != "skipped: export busy":
    errors.append("busy export")
assert not errors, errors
PY
test "$fail" = 0
echo "quiet jobs passed"
