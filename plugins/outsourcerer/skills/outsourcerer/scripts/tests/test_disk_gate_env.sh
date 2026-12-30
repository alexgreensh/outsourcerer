#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_disk_gate_env.sh -- the disk gate's override path:
#   * OSRC_DISK_MIN_GB / OSRC_DISK_PAUSE_GB in the environment beat the settings file, and reach
#     every launch a `task start` / `plan run` makes; the critical floor and OSRC_DISK_POLICY_OFF
#     still come only from the file, and the monitor uses the file only.
#   * a refusal names the floor and where it came from (default, env, settings file).
#   * a disk refusal on `task start` leaves the task ready (never failed), writes the refusal to its
#     launch.log at once, and prints the one-line retry with the one-use code; the code still binds
#     to one command, and is still required below the floor.
# No real delegate runs: _task_bg_launch (the seam into cmd_bg) is stubbed and runs the real launch
# gate (_osrc_disk_gate job) the way cmd_bg does. Free space and volume size are read from files.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP: git not installed"; exit 0; }

TMP="$(mktemp -d "${TMPDIR%/}/test-disk-gate-env.XXXXXX")" || { echo "FAIL: no scratch dir"; exit 1; }
TMP="$(cd "$TMP" && pwd -P)"
export GIT_CEILING_DIRECTORIES="$(dirname "$TMP")"
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" OSRC_HOME="$TMP/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$OSRC_HOME/disk-policy"
cleanup_all() {
  local f; for f in "$OSRC_HOME"/disk-policy/monitor.lock/owner; do [ -f "$f" ] && kill "$(cut -d'|' -f1 "$f")" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup_all EXIT
export OSRC_FLEET_SUPERVISION=0 OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_CATALOG_VALIDATE=0 OUTSOURCERER_DEPTH=0
export OSRC_DISK_POLICY_POLL=1 OSRC_DISK_MONITOR_IDLE_TICKS=1 OSRC_FACTORY_LOAD_MAX=0 OSRC_FACTORY_SWAP_MAX_PCT=0
unset OSRC_DISK_MIN_GB OSRC_DISK_PAUSE_GB OSRC_DISK_CRITICAL_GB OSRC_DISK_POLICY_OFF OSRC_DISK_OK
export FREEF="$TMP/free_kb" VOLF="$TMP/vol_kb"
G=1048576
printf '%s' $(( 100 * G )) > "$VOLF"   # 100G volume: default floors launch 10G, pause 4G, critical 1G
setfree() { printf '%s' $(( $1 * G )) > "$FREEF"; }
settings() { printf '%s' "${1:-}" > "$OSRC_HOME/disk-policy/settings"; }
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

LIB="$TMP/lib.sh"
cat > "$LIB" <<EOF
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
_osrc_free_kb() { cat "\$FREEF" 2>/dev/null; }
_osrc_disk_vol_kb() { cat "\$VOLF" 2>/dev/null; }
_osrc_cleanup_items() { return 0; }
_osrc_fp_load1() { echo 0.10; }
_task_bg_launch() {
  _osrc_disk_gate job || return 1
  local id="20261128-120000-\$(printf '%06d' \$RANDOM)\${RANDOM}"
  mkdir -p "\$OSRC_JOBS/\$id"; echo running > "\$OSRC_JOBS/\$id/status"
  printf '%s|%s\n' "\$id" "\${OSRC_DISK_MIN_GB:-unset}" >> "$TMP/launches"
  echo "\$id"
}
EOF
L() { bash -c ". \"$LIB\"; $1" 2>&1; }
floors() { L '_osrc_disk_floors_kb'; }
tstate() { jq -r "$2" "$OSRC_HOME/plans/$1/tasks/t1.json" 2>/dev/null; }

echo "=== floors: env beats the file, never for the critical floor ==="
settings ''
[ "$(floors)" = "$(( 10 * G )) $(( 4 * G )) $G" ] && ok "default floors on a 100G volume" || bad "default floors: $(floors)"
[ "$(OSRC_DISK_MIN_GB=8 floors)" = "$(( 8 * G )) $(( 4 * G )) $G" ] && ok "env OSRC_DISK_MIN_GB=8 sets the launch floor" || bad "env launch floor ignored: $(OSRC_DISK_MIN_GB=8 floors)"
settings 'OSRC_DISK_MIN_GB=20
OSRC_DISK_CRITICAL_GB=2
'
[ "$(OSRC_DISK_MIN_GB=8 floors | cut -d' ' -f1)" = $(( 8 * G )) ] && ok "env beats the settings file" || bad "file beat env: $(OSRC_DISK_MIN_GB=8 floors)"
[ "$(OSRC_DISK_MIN_GB=1 OSRC_DISK_CRITICAL_GB=0 floors | cut -d' ' -f3)" = $(( 2 * G )) ] && ok "env never lowers the critical floor (nor sets it)" || bad "critical moved by env: $(OSRC_DISK_MIN_GB=1 OSRC_DISK_CRITICAL_GB=0 floors)"
settings ''
[ "$(OSRC_DISK_POLICY_OFF=1 floors)" = "$(floors)" ] && ok "env OSRC_DISK_POLICY_OFF is ignored" || bad "env turned the policy off"
[ "$(OSRC_DISK_PAUSE_GB=3 floors | cut -d' ' -f2)" = $(( 3 * G )) ] && ok "env OSRC_DISK_PAUSE_GB sets the pause floor" || bad "env pause floor ignored"
[ "$(OSRC_DISK_MIN_GB=8 L '_OSRC_DISK_NOENV=1 _osrc_disk_floors_kb' | cut -d' ' -f1)" = $(( 10 * G )) ] && ok "no-env mode (the monitor) reads the file only" || bad "no-env mode read env"
out="$(L 'declare -f _osrc_disk_monitor_loop')"
grep -q '_OSRC_DISK_NOENV=1' <<<"$out" && ok "the monitor loop runs in no-env mode" || bad "monitor loop honours a launcher's env floors"

echo "=== disk status names both sources ==="
settings 'OSRC_DISK_MIN_GB=20
'
out="$(OSRC_DISK_MIN_GB=8 L '_osrc_disk_report_oneline; echo; _osrc_disk_floor_src launch')"
grep -q 'OSRC_DISK_MIN_GB=8 from the environment, over OSRC_DISK_MIN_GB=20 in .*/disk-policy/settings' <<<"$out" && grep -q 'launch floor 8.0G' <<<"$out" \
  && ok "disk status: env floor named, with the file value it overrides" || bad "status source: $out"
out="$(L '_osrc_free_kb() { echo 1048576; }; _osrc_disk_vol_kb() { :; }; _osrc_disk_report_oneline')"
grep -q '(free 1.0G/unknown, launch floor ' <<<"$out" && ok "disk status: a missing volume size keeps the known free space" || bad "partial reading: $out"
out="$(L '_osrc_disk_floor_src launch')"
grep -q 'OSRC_DISK_MIN_GB=20 in .*/disk-policy/settings' <<<"$out" && ok "disk status: settings floor named" || bad "settings source: $out"
settings ''
out="$(L '_osrc_disk_floor_src launch')"
grep -q '^default: 5% of the volume' <<<"$out" && ok "disk status: default floor named" || bad "default source: $out"
out="$(OSRC_DISK_MIN_GB=abc L '_osrc_disk_floor_src launch')"
grep -q 'OSRC_DISK_MIN_GB=abc rejected' <<<"$out" && ok "a rejected env value is named" || bad "rejected env: $out"

echo "=== refusal names the floor and its source ==="
setfree 9
out="$(L '_osrc_disk_gate check; echo rc=$?')"
grep -q '< 10.0G launch floor, default: 5% of the volume' <<<"$out" && ! grep -q 'rc=0' <<<"$out" && ok "refusal: default floor value and source" || bad "default refusal: $out"
out="$(OSRC_DISK_MIN_GB=12 L '_osrc_disk_gate check; echo rc=$?')"
grep -q '< 12.0G launch floor, OSRC_DISK_MIN_GB=12 from the environment' <<<"$out" && ok "refusal: env floor value and source" || bad "env refusal: $out"
grep -q 'OSRC_DISK_OK=[0-9a-f]\{8\}' <<<"$out" && ok "check mode offers the one-use code" || bad "check mode: no code: $out"
out="$(OSRC_DISK_MIN_GB=8 L '_osrc_disk_gate job; echo rc=$?')"
grep -q 'rc=0' <<<"$out" && ok "env floor under free space admits a launch" || bad "env admit: $out"
grep -q 'env-floor OSRC_DISK_MIN_GB=8' "$OSRC_HOME/disk-policy/override.log" 2>/dev/null && ok "an env-floor admit is logged" || bad "env admit not logged"

echo "=== task start: env reaches the launch ==="
mkdir -p "$TMP/work"
( cd "$TMP/work" && bash "$SRC" plan new p --no-repo >/dev/null 2>&1 && bash "$SRC" task add 'scout the code' --plan p >/dev/null 2>&1 )
[ "$(tstate p .state)" = todo ] || bad "fixture: plan p/t1 not created"
setfree 9; rm -f "$TMP/launches"
out="$(cd "$TMP/work" && OSRC_DISK_MIN_GB=8 L 'cmd_task start t1 --plan p; echo rc=$?')"
grep -q 'rc=0' <<<"$out" && [ "$(tstate p .state)" = running ] && ok "OSRC_DISK_MIN_GB=8 on task start passes the 10G default at 9G free" || bad "env did not reach task start: $out"
grep -q '|8$' "$TMP/launches" 2>/dev/null && ok "the launch itself sees the env floor" || bad "launch env: $(cat "$TMP/launches" 2>/dev/null)"

echo "=== task start refusal: ready, not failed; one retry line; single-use code ==="
( cd "$TMP/work" && bash "$SRC" plan new q --no-repo >/dev/null 2>&1 && bash "$SRC" task add 'scout more' --plan q >/dev/null 2>&1 )
rm -f "$OSRC_HOME/disk-policy/override.code" "$OSRC_HOME"/disk-policy/override.taken.*
out="$(cd "$TMP/work" && L 'cmd_task start t1 --plan q; echo rc=$?')"
! grep -q 'rc=0' <<<"$out" && ok "below the floor task start is refused" || bad "launched below the floor: $out"
[ "$(tstate q .state)" = todo ] && [ "$(tstate q '.attempts // 0')" = 0 ] && ok "refused task stays ready (todo, no attempt used)" || bad "refused task: $(tstate q '.state + " " + ((.attempts//0)|tostring)')"
LOGF="$OSRC_HOME/plans/q/tasks/t1/launch.log"; [ -f "$LOGF" ] || LOGF="$(find "$OSRC_HOME/plans/q" -name launch.log | head -1)"
grep -q 'launch floor, default' "$LOGF" 2>/dev/null && ok "the refusal is in launch.log at once" || bad "launch.log: '$(cat "$LOGF" 2>/dev/null)'"
code="$(sed -n 's/.*OSRC_DISK_OK=\([0-9a-f]\{8\}\) outsourcerer task start t1 --plan q$/\1/p' <<<"$out" | head -1)"
[ -n "$code" ] && ok "stderr prints the exact one-line retry with the code" || bad "no retry line: $out"
jq -e 'select(.task=="t1" and .event=="disk-refused")' "$OSRC_HOME/plans/q/events.jsonl" >/dev/null 2>&1 && ok "the refusal is a task event" || bad "no disk-refused event"
out="$(cd "$TMP/work" && OSRC_DISK_OK=deadbeef L 'cmd_task start t1 --plan q; echo rc=$?')"
! grep -q 'rc=0' <<<"$out" && [ "$(tstate q .state)" = todo ] && ok "a wrong code is refused and the task stays ready" || bad "wrong code: $out"
out="$(cd "$TMP/work" && OSRC_DISK_OK="$code" L 'cmd_task start t1 --plan q; echo rc=$?')"
grep -q 'rc=0' <<<"$out" && [ "$(tstate q .state)" = running ] && ok "the retry line starts the task (2 commands, not 3)" || bad "retry with code: $out"
( cd "$TMP/work" && bash "$SRC" task add 'scout again' --plan q >/dev/null 2>&1 )
out="$(cd "$TMP/work" && OSRC_DISK_OK="$code" L 'cmd_task start t2 --plan q; echo rc=$?')"
! grep -q 'rc=0' <<<"$out" && [ "$(jq -r .state "$OSRC_HOME/plans/q/tasks/t2.json")" = todo ] && ok "the code is single-use: another command is refused" || bad "code reused: $out"
setfree 0
out="$(cd "$TMP/work" && L 'cmd_task start t2 --plan q; echo rc=$?')"
grep -q 'critical floor' <<<"$out" && grep -q 'Free disk space, then: outsourcerer task start t2 --plan q' <<<"$out" && [ "$(jq -r .state "$OSRC_HOME/plans/q/tasks/t2.json")" = todo ] \
  && ok "under the critical floor: no code offered, task ready, retry line says free space" || bad "critical: $out"

echo "=== a launch refused after the precheck is unclaimed, not failed ==="
( cd "$TMP/work" && bash "$SRC" plan new r --no-repo >/dev/null 2>&1 && bash "$SRC" task add 'scout late' --plan r >/dev/null 2>&1 )
# Free space drops between the precheck and the launch: the precheck passes at 50G, then the REAL
# launch gate (_osrc_disk_gate job, reached through the _task_bg_launch seam) refuses. One run per
# refusal shape the gate has; each must leave the task ready with no attempt used.
LATE='eval "$(declare -f _task_disk_precheck | sed "1s/_task_disk_precheck/_real_precheck/")"
  _task_disk_precheck() { _real_precheck "$@"; local rc=$?; printf "%s" "$DROP" > "$FREEF"; return $rc; }'
for shape in nothing-pending safe-items ask-items scan-failed critical unreadable lib-missing; do
  setfree 50; DROP=$(( 9 * G )); stub=""; want='nothing Outsourcerer-created is pending cleanup'
  case "$shape" in
    safe-items)  want='SAFE to delete'; stub='_osrc_cleanup_items() { echo "{\"verdict\":\"SAFE\",\"kind\":\"tmp\",\"path\":\"/nowhere\",\"session\":\"x\"}"; }' ;;
    ask-items)   want='need your decision'; stub='_osrc_cleanup_items() { echo "{\"verdict\":\"ASK\",\"kind\":\"tmp\",\"path\":\"/nowhere\",\"session\":\"x\"}"; }' ;;
    scan-failed) want='scan did not finish'; stub='_osrc_cleanup_items() { return 1; }' ;;
    critical)    want='under the critical floor'; DROP=0 ;;
    unreadable)  want='cannot read free disk'; DROP="" ;;
    lib-missing) want='did not load'; stub='eval "$(declare -f _task_bg_launch | sed "1s/_task_bg_launch/_real_launch/")"; _task_bg_launch() { unset -f _osrc_disk_cmd; _real_launch "$@"; }' ;;
  esac
  export DROP
  out="$(cd "$TMP/work" && L "$LATE
    $stub
    cmd_task start t1 --plan r; echo rc=\$?")"
  grep -q 'disk-gate-refused' <<<"$out" && grep -q "$want" "$(find "$OSRC_HOME/plans/r" -name launch.log | head -1)" 2>/dev/null \
    || bad "$shape: the real launch gate did not refuse with '$want': $out"
  [ "$(tstate r .state)" = todo ] && [ "$(tstate r '.attempts // 0')" = 0 ] && grep -q 'was not started and is still ready (not failed)' <<<"$out" \
    && ok "late refusal ($shape): task ready, no attempt used, retry line printed" || bad "late refusal ($shape): $(tstate r '.state + " attempts=" + ((.attempts//0)|tostring)') $out"
  if [ "$(tstate r .state)" != todo ]; then   # reset a failed task so the next shape starts from ready
    jq '.state = "todo" | .attempts = 0 | .launch_failed = false' "$OSRC_HOME/plans/r/tasks/t1.json" > "$TMP/t1.json" && mv "$TMP/t1.json" "$OSRC_HOME/plans/r/tasks/t1.json"
  fi
done
setfree 50
out="$(cd "$TMP/work" && L '_task_bg_launch() { echo "ERROR: something else broke" >&2; return 1; }; cmd_task start t1 --plan r; echo rc=$?')"
[ "$(tstate r .state)" = failed ] && ok "any other launch failure still fails the task" || bad "other failure: $(tstate r .state)"

echo "=== plan run: env reaches the plan's launches ==="
( cd "$TMP/work" && bash "$SRC" plan new s --no-repo >/dev/null 2>&1 && bash "$SRC" task add 'scout plan' --plan s >/dev/null 2>&1 )
setfree 9; rm -f "$TMP/launches"
out="$(cd "$TMP/work" && L 'cmd_plan run s --once' )"
grep -q 'launches paused: .*launch floor, default' <<<"$out" && [ "$(tstate s .state)" = todo ] && ok "plan run below the default floor pauses launches and names the floor" || bad "plan run paused: $out"
out="$(cd "$TMP/work" && OSRC_DISK_MIN_GB=8 L 'cmd_plan run s --once' )"
grep -q 't1: started job' <<<"$out" && grep -q '|8$' "$TMP/launches" 2>/dev/null && ok "OSRC_DISK_MIN_GB=8 on plan run reaches its task launches" || bad "plan run env: $out"

echo
echo "RESULTS: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
