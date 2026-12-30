#!/usr/bin/env bash
# Exercise the real writer and real process identities without a terminal.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(mktemp -d "${TMPDIR%/}/.reservation.XXXXXX")" || exit 1
trap 'rm -rf "$root"' EXIT
export HOME="$root" OSRC_HOME="$root/state" OSRC_SOURCED=1
set --
. "$here/../outsourcerer.sh" >/dev/null 2>&1
fail=0
check() {
  if [ "$1" = "$2" ]; then echo "PASS $3"
  else echo "FAIL $3 (got $1, expected $2)"; fail=1; fi
}
reserve() {
  _obligation_admit "$1" lane || exit 1
  if [ "$1" = typed ]; then _obligation_append "$1" lane typing_started "" || exit 1; fi
  : > "$root/$1"
  while :; do sleep 0.1; done
}
for id in pending1 typed; do
  reserve "$id" & child=$!
  for ((i=0;i<100;i++)); do [ ! -f "$root/$id" ] || break; sleep 0.05; done
  [ -f "$root/$id" ] || { kill -9 "$child" 2>/dev/null; wait "$child" 2>/dev/null; echo "FAIL child readiness"; exit 1; }
  check "$(jq -r 'select(.state=="pending") | .pid' "$OSRC_OBLIGATIONS" | tail -1)" "$child" "records actual $id sender"
  _obligation_admit "$id" lane
  check "$?" 2 "live $id stays closed"
  kill -9 "$child" || exit 1
  wait "$child" 2>/dev/null
  _obligation_admit "$id" lane
  rc=$?
  if [ "$id" = typed ]; then check "$rc" 2 "dead writer with intent stays closed"
  else check "$rc" 0 "dead writer before intent allows replay"; fi
done
_obligation_append legacy lane pending ""
_obligation_admit legacy lane
check "$?" 2 "legacy reservation stays closed"
_obligation_admit unreadable lane
( _pid_start_identity() { return 1; }; _obligation_admit unreadable lane )
check "$?" 2 "inconclusive probe stays closed"
_obligation_admit reused lane
( _pid_start_identity() { echo 'Mon Jan 1 00:00:00 2024'; }; _obligation_admit reused lane )
check "$?" 0 "a different start time proves pid reuse"
_obligation_admit changed lane
( _pid_start_identity() { echo 'Mon Jan 1 00:00:00 2024'; }
  _obligation_lock() {
    _state_lock_acquire "$OSRC_OBLIGATIONS" || return 1
    printf '%s\n' '{"obligation_id":"changed","state":"typing_started"}' >> "$OSRC_OBLIGATIONS"
  }
  _obligation_admit changed lane )
check "$?" 2 "new intent under lock prevents reclaim"
( _pid_start_identity() { return 1; }; _obligation_admit blind lane )
check "$?" 0 "a machine that hides start times can still send"
_obligation_admit blind lane
check "$?" 2 "and that reservation is never taken over"
_managed_endpoint_live() { return 0; }
_osrc_screen_engine_of() { echo cc; }
_osrc_screen_capture() { return 1; }
_tmux_reset_input() { echo reset >> "$root/keys"; }
tmux() { echo key >> "$root/keys"; }
_obligation_append() { return 1; }
_managed_session_send lane hello
check "$?" 1 "intent write failure refuses send"
check "$([ ! -e "$root/keys" ]; echo $?)" 0 "no reset or text before intent"
exit "$fail"
