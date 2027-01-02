#!/usr/bin/env bash
# Run from test_supervise_stop.sh in its private home. Hold the stopper after
# publication until a finishing side waiter has reset TERM (old implementation).
set -u
lib=$1
export HOME=$2 OSRC_HOME=$2/state
mkdir -p "$OSRC_HOME"
cp "$lib/supervise.sh" "$HOME/outsourcerer.sh"
sed -n '/^_pid_start_valid() {/,/^}/p; /^_pid_start_identity() {/,/^}/p' "$lib/../outsourcerer.sh" >> "$HOME/outsourcerer.sh"
cat >> "$HOME/outsourcerer.sh" <<'SH'
. "$1/supervise_dedupe.sh"
. "$1/pending_results.sh"
shift
SCRIPT_PATH=$0
_owner_sid() { echo owner; }
_sv_side_key() { echo owner@from-side; }
have() { return 0; }
until_file() {
  local i=0
  until [ -f "$1" ]; do
    i=$((i+1)); [ "$i" -lt 500 ] || exit 90
    sleep 0.02
  done
}
dir="$OSRC_HOME/supervise/owner@from-side"
_sv_main() {
  mkdir -p "$dir"
  : > "$dir/armed.$$"
  # Finish a batch after the request is published but before TERM.
  until_file "${stopmark:-$HOME/published}"
  rm -f "$dir/armed.$$"
  exit 0
}
trap() {
  builtin trap "$@"
  if [ "$1 $2" = "- TERM" ] && [ -e "$dir/stop.$$" ]; then
    : > "$HOME/reset"
    until_file "$HOME/sent"
  fi
}
kill() {
  if [ "$1" = -TERM ] && [ "$mode" = stop ]; then
    : > "$HOME/published"
    until_file "$HOME/reset"
    builtin kill "$@"
    : > "$HOME/sent"
  else builtin kill "$@"; fi
}
mode=$2
if [ "$mode" = stop ]; then
  until_file "$dir/armed.$3"
  cmd_supervise --stop --session owner
  : > "$HOME/published"
else
  cmd_supervise --session owner
fi
SH
bash "$HOME/outsourcerer.sh" "$lib" supervise wait >"$HOME/out" 2>&1 &
pid=$!
bash "$HOME/outsourcerer.sh" "$lib" supervise stop "$pid" 2>"$HOME/report" || exit 1
wait "$pid"; rc=$?
cat "$HOME/report" "$HOME/out"
echo "side waiter exit $rc"
[ "$rc" = 0 ] && grep -q 'stopped 1 waiter' "$HOME/report" &&
  grep -q 'stopped by supervise --stop' "$HOME/out" && ! grep -q 'killed by a signal' "$HOME/out"
