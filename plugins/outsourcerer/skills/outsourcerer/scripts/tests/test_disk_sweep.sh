#!/usr/bin/env bash
# Each destructive case is confined to the fresh physical scratch root.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -euo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d "${TMPDIR%/}/osrc-sweep.XXXXXX")"
cd -P "$scratch"
export HOME="$PWD/home" OSRC_HOME="$PWD/osrc"
mkdir -m 700 "$HOME" "$OSRC_HOME"
[ "$(cd "$OSRC_HOME" && pwd -P)" = "$PWD/osrc" ] && [ "$(cd "$HOME" && pwd -P)" = "$PWD/home" ] || exit 1
_OSRC_FACTORY_DIR="$scripts"
. "$scripts/lib/disk_sweep.sh"
if python3 -I -c 'import os,sys; sys.exit(os.name != "nt")'; then
  grep -q 'Dry run. Disk sweep is off' <<<"$(_osrc_disk_dispatch sweep)"
  echo "SKIP: descriptor-relative removal unavailable on Windows"
  exit 0
fi
grep -q 'Dry run. Disk sweep is off' <<<"$(_osrc_disk_dispatch sweep)"
[ ! -e "$OSRC_HOME/disk-claims/sweep.on" ]
if _osrc_disk_dispatch sweep on </dev/null || _osrc_disk_dispatch sweep own </dev/null ||
   _osrc_disk_dispatch sweep _tick; then
  echo "FAIL: accepted unattended opt-in or private tick" >&2
  exit 1
fi
_osrc_disk_dispatch sweep off
hint="Disk sweep is off. Run disk sweep own to turn on cleanup of Outsourcerer's own output."
grep -Fq "$hint" <<<"$(_osrc_disk_dispatch sweep)"
mv "$OSRC_HOME/disk-claims/sweep.on" "$PWD/old-switch"
grep -Fq "$hint" <<<"$(_osrc_disk_dispatch sweep)"
(
  set +eu
  OSRC_SOURCED=1 . "$scripts/outsourcerer.sh" || exit 1
  # Two stalled listings must cost only one timeout. Even the fast checks
  # are fixtures so neither the host's load nor its disk contents decide.
  _osrc_disk_summary() { echo 'disk free fixture'; }
  _osrc_disk_records() { echo 'partial list'; }
  _osrc_disk_audit() { exec sleep 30; }
  _osrc_disk_top() { echo 'top fixture'; }
  _osrc_disk_reclaim_report() { echo 'partial list'; exec sleep 30; }
  _osrc_inventory() { echo 'inventory fixture'; }
  _osrc_disk_lock_alive() { return 1; }
  _osrc_disk_any_paused() { return 0; }
  # Hold monitor startup open across the listing timeout, then require
  # a live response after the caller has received EOF (including fd 5).
  _osrc_disk_monitor_ensure() {
    local until=$((SECONDS+30))
    : > "$PWD/starting"
    while [ ! -f "$PWD/ping" ] && [ "$SECONDS" -lt "$until" ]; do sleep 0.1; done
    [ ! -f "$PWD/ping" ] || : > "$PWD/pong"
  }
  start=$SECONDS
  report="$(_osrc_disk_dispatch status 5>&1)" || exit 1
  elapsed=$((SECONDS-start))
  [ -f starting ] || { echo 'FAIL: needed monitor never started'; exit 1; }
  : > ping
  for ((i=0;i<100;i++)); do [ ! -f pong ] || break; sleep 0.05; done
  [ -f pong ] || { echo 'FAIL: monitor lost during listing timeout'; exit 1; }
  expected="disk free fixture
Incomplete disk status: paused lanes and monitor unavailable or timed out.
top fixture
Incomplete disk status: reclaimable folders unavailable or timed out.
inventory fixture
$hint"
  [ "$elapsed" -le 10 ] && [ "$report" = "$expected" ] && [ ! -e "$OSRC_HOME/disk-claims/sweep.on" ] ||
    { echo "FAIL: disk status after ${elapsed}s: $report"; exit 1; }
  echo "PASS: ordered disk status in ${elapsed}s, monitor still responding"
)
python3 -I "$scripts/tests/disk_sweep_cases.py" "$PWD"
python3 -I "$scripts/tests/test_disk_safety.py"
