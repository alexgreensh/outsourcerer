#!/bin/bash
# Exercise the real outer and stop command with a deliberately unresponsive worker.
set -u
lib=$1
export HOME=$2 OSRC_HOME=$2/state
mkdir -p "$OSRC_HOME"
sed '/^    ( _sv_main /i\
    if [ "$mode" = fork ]; then kill -TERM "$$"; fi
' "$lib/supervise.sh" > "$HOME/outsourcerer.sh"
sed -n '/^_pid_start_valid() {/,/^}/p; /^_pid_start_identity() {/,/^}/p' "$lib/../outsourcerer.sh" >> "$HOME/outsourcerer.sh"
cat >> "$HOME/outsourcerer.sh" <<'SH'
. "$1/supervise_dedupe.sh"
. "$1/pending_results.sh"
SCRIPT_PATH=$0
_owner_sid() { echo owner; }
_sv_side_key() { return 1; }
have() { return 0; }
printf() {
  case "$1" in *'stopped by supervise --stop'*) kill -TERM "$$" ;; esac
  builtin printf "$@"
}
mode=$3
if [ "$mode" = fork ]; then
  _sv_lanes() { sleep .1; echo "$HOME/lanes"; }
  _sv_arm_seq() { : > "$HOME/orphan"; exit 0; }
else
  _sv_main() {
    trap '' TERM
    local release="$HOME/release"
    [ "$mode" != late ] || release="$HOME/release-late"
    : > "$wdir/armed.$$"
    while [ ! -f "$release" ]; do sleep .05; done
    exit 0
  }
fi
case "$mode" in
  blind*) ps() { [ "$1" != -o ] && command ps "$@"; } ;;
esac
case "$3" in
  legacy) : > "$HOME/live"; while :; do sleep .1; done ;;
  stop|blindstop) cmd_supervise --stop --session owner ;;
  *) cmd_supervise --session owner ;;
esac
SH
dir=$OSRC_HOME/supervise/owner
mkdir -p "$dir"
run_case() { bash "$HOME/outsourcerer.sh" "$lib" supervise "$1"; }
until_file() {
  local i=0
  until [ -f "$1" ]; do sleep .05; i=$((i+1)); [ "$i" -lt 100 ] || exit 90; done
}
fail=0
check() { if "$@"; then echo "PASS $*"; else echo "FAIL $*"; fail=1; fi; }
bash "$HOME/outsourcerer.sh" "$lib" supervise legacy &
pid=$!
until_file "$HOME/live"
: > "$dir/loop.$pid"
run_case stop 2>"$HOME/report"
check grep -q "$pid.*still running" "$HOME/report"
check grep -q 'supervise.*replace' "$HOME/report"
echo yesterday > "$dir/ready.$pid.old"
echo yesterday > "$dir/stop.ready.99999999.dead"
run_case stop 2>"$HOME/report"
check grep -q 'stopped 0' "$HOME/report"
check test ! -e "$dir/stop.ready.$pid.old"
check test ! -e "$dir/stop.ready.99999999.dead"
kill "$pid"; wait "$pid" 2>/dev/null
rm -f "$dir/loop.$pid"
run_case fork >"$HOME/out" 2>&1
check test "$?" = 2
check grep -q 'killed by a signal' "$HOME/out"
check test ! -e "$HOME/orphan"
bash "$HOME/outsourcerer.sh" "$lib" supervise blind >"$HOME/out" 2>&1 &
pid=$!
for i in $(seq 1 100); do
  [ -f "$dir/armed.$pid" ] && break
  kill -0 "$pid" 2>/dev/null || break
  sleep .05
done
check test -f "$dir/armed.$pid"
run_case blindstop 2>"$HOME/report"
check grep -q "$pid.*identity" "$HOME/report"
check kill -0 "$pid"
: > "$HOME/release"
wait "$pid"; check test "$?" = 0
for mode in stray closing; do
  rm -f "$HOME/release"
  bash "$HOME/outsourcerer.sh" "$lib" supervise "$mode" >"$HOME/out" 2>&1 &
  pid=$!
  until_file "$dir/armed.$pid"
  if [ "$mode" = stray ]; then
    kill -TERM "$pid"
    sleep .5
    check grep -q 'EVENT failed supervise' "$HOME/out"
    : > "$HOME/release"
    wait "$pid"; check test "$?" = 2
    check test "$(grep -c 'EVENT failed supervise' "$HOME/out")" = 1
  else
    run_case stop 2>"$HOME/report" &
    stopper=$!
    for i in $(seq 1 100); do
      test -f "$dir"/stop.ready."$pid".* && break
      sleep .05
    done
    sleep .2
    check test ! -s "$HOME/report"
    run_case stop 2>"$HOME/retry"
    check grep -q "$pid.*not confirmed" "$HOME/retry"
    check test "$(grep -c 'stopped 0' "$HOME/retry")" = 0
    bash "$HOME/outsourcerer.sh" "$lib" supervise late >"$HOME/late" 2>&1 &
    late=$!
    until_file "$dir/armed.$late"
    : > "$HOME/release"
    wait "$pid"; check test "$?" = 0
    wait "$stopper"
    : > "$HOME/release-late"
    wait "$late"
    check test "$(grep -c "$late.*older version" "$HOME/report")" = 0
    check grep -q 'stopped 1' "$HOME/report"
  fi
done
exit "$fail"
