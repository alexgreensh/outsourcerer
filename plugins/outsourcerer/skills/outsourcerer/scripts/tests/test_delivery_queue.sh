#!/usr/bin/env bash
# Pause the real send path at a terminal boundary, then kill only our flusher.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
if [ "${1:-}" = flusher ]; then
  root="$2"; sid="$3"; stop="$sid"
else
  root="$(mktemp -d "${TMPDIR%/}/.delivery-queue.XXXXXX")" || exit 1
  trap 'rm -rf "$root"' EXIT
  stop=""
fi
export HOME="$root" OSRC_HOME="$root/state" OSRC_SOURCED=1
set --
. "$here/../outsourcerer.sh" >/dev/null 2>&1
fail=0
check() {
  if [ "$1" = "$2" ]; then echo "PASS $3"
  else echo "FAIL $3 (got $1, expected $2)"; fail=1; fi
}
pause_at() {
  [ "$stop" = "$1" ] || return 0
  : > "$root/ready-$sid"
  while :; do sleep 0.1; done
}
_managed_endpoint_live() { pause_at before; }
_endpoint_mutation_lock() { :; }
_endpoint_mutation_unlock() { :; }
_osrc_screen_engine_of() { echo cc; }
_osrc_screen_capture() { echo screen; }
_osrc_screen_analyze_text() {
  OSRC_SCR_STATE=idle; OSRC_SCR_COMPOSER_FOUND=1
  OSRC_SCR_COMPOSER="$(cat "$root/$sid.draft")"
}
_osrc_scr_history_count() { echo 0; }
_managed_composer_state() { if [ -s "$root/$sid.draft" ]; then echo unknown; else echo empty; fi; }
_managed_pane_tail() { echo tail; }
_osrc_send_verify_screen() { return 0; }
tmux() {
  case "$*" in
    *" C-u") : > "$root/$sid.draft" ;;
    *" -l -- "*) printf '%s' "${!#}" >> "$root/$sid.draft"; echo text >> "$root/$sid.keys"; pause_at typed ;;
    *" Enter") pause_at submitting; echo enter >> "$root/$sid.keys"; : > "$root/$sid.draft"; pause_at entered ;;
  esac
}
if [ -n "$stop" ]; then osrc_sendq_flush "$sid"; exit $?; fi
for sid in before typed submitting entered; do
  : > "$root/$sid.draft"; : > "$root/$sid.keys"
  osrc_sendq_put "$sid" payload || exit 1
  bash "$0" flusher "$root" "$sid" & child=$!
  for ((i=0;i<200;i++)); do [ ! -f "$root/ready-$sid" ] || break; sleep 0.05; done
  [ -f "$root/ready-$sid" ] || { kill -9 "$child" 2>/dev/null; wait "$child" 2>/dev/null; echo "FAIL $sid readiness"; exit 1; }
  check "$(osrc_sendq_count "$sid")" 1 "$sid claim visible to supervisor"
  osrc_sendq_flush "$sid" >/dev/null 2>&1
  check "$?" 1 "$sid live owner blocks a second flush"
  kill -9 "$child" || exit 1
  wait "$child" 2>/dev/null
  if [ "$sid" = typed ]; then
    printf other > "$root/$sid.draft"
    osrc_sendq_flush "$sid" 2>>"$root/reports"
    check "$(cat "$root/$sid.draft")" other "different draft is never erased"
    check "$(osrc_sendq_count "$sid")" 1 "different draft keeps the retry queued"
    printf payload > "$root/$sid.draft"
  fi
  osrc_sendq_flush "$sid" 2>>"$root/reports"
  osrc_sendq_flush "$sid" 2>>"$root/reports"
  if [ "$sid" = submitting ]; then
    check "$(tr '\n' ' ' < "$root/$sid.keys")" "text " "crash just before Enter requires a decision"
  else check "$(tr '\n' ' ' < "$root/$sid.keys")" "text enter " "$sid crash types and submits once"; fi
done
review="$OSRC_HOME/sendq/entered"
ticket=""
for item in "$review"/.review-*/uncertain; do
  [ -f "$item" ] || continue
  ticket="${item%/*}"; ticket="${ticket##*.review-}"
done
check "$(cat "$review/.review-$ticket/uncertain" 2>/dev/null)" payload "uncertain payload preserved"
for action in resend drop; do
  check "$(grep -cF "outsourcerer session queue entered $ticket $action" "$root/reports")" 1 "one exact $action instruction"
done
check "$(grep -c 'session queue entered' "$OSRC_WAKE_QUEUE" 2>/dev/null)" 1 "one durable notice for silent supervisor"
( _heartbeat_log_append() { echo "$1" >> "$root/heartbeat"; }
  _wake_notify_external() { :; }; _heartbeat_emit_attached() { :; }
  _wake_consume )
check "$(grep -cF "outsourcerer session queue entered $ticket drop" "$root/heartbeat" 2>/dev/null)" 1 "heartbeat preserves full command"
( session queue entered "$ticket" resend ) >/dev/null 2>&1
check "$?" 0 "explicit resend succeeds"
osrc_sendq_flush entered >/dev/null 2>&1
check "$(tr '\n' ' ' < "$root/entered.keys")" "text enter text enter " "only a person can request a second attempt"
( session queue entered "$ticket" resend ) >/dev/null 2>&1
check "$?" 1 "decision cannot be repeated"
sid=broken
osrc_sendq_put "$sid" original || exit 1
mv "$OSRC_SENDQ_LAST" "$OSRC_SENDQ_LAST.sending.broken" || exit 1
( _wake_append() { return 1; }; osrc_sendq_flush "$sid" ) 2>>"$root/reports"
check "$(osrc_sendq_count "$sid")" 1 "failed notice stays visible to supervisor"
osrc_sendq_flush "$sid" 2>>"$root/reports"
osrc_sendq_flush "$sid" 2>>"$root/reports"
check "$(cat "$OSRC_HOME/sendq/broken"/.review-*/damaged 2>/dev/null)" original "damaged claim set aside intact"
check "$(grep -c 'damaged' "$root/reports")" 1 "damage reported once"
check "$(grep -c 'damaged' "$OSRC_WAKE_QUEUE" 2>/dev/null)" 1 "damage recorded once"
sid=ambiguous
: > "$root/$sid.draft"; : > "$root/$sid.keys"
osrc_sendq_put "$sid" uncertain || exit 1
( _osrc_send_verify_screen() { return 4; }; osrc_sendq_flush "$sid" ) 2>>"$root/reports"
osrc_sendq_flush "$sid" 2>>"$root/reports"
check "$(tr '\n' ' ' < "$root/$sid.keys")" "text enter " "failed verification never causes automatic replay"
for item in "$OSRC_HOME/sendq/$sid"/.review-*/uncertain; do
  ticket="${item%/*}"; ticket="${ticket##*.review-}"
done
( session queue "$sid" "$ticket" drop ) >/dev/null 2>&1
check "$?" 0 "explicit drop succeeds"
check "$(cat "$OSRC_HOME/sendq/$sid/.review-$ticket/dropped" 2>/dev/null)" uncertain "drop archives the original"
sid=unsynced
: > "$root/$sid.draft"; : > "$root/$sid.keys"
osrc_sendq_put "$sid" wait || exit 1
( _state_sync() { case "$1" in *.submitting.*) return 1 ;; esac; return 0; }; osrc_sendq_flush "$sid" ) 2>>"$root/reports"
check "$(grep -c enter "$root/$sid.keys")" 0 "failed phase sync prevents Enter"
sid=blind
: > "$root/$sid.draft"; : > "$root/$sid.keys"
osrc_sendq_put "$sid" hello || exit 1
( _pid_start_identity() { return 1; }; osrc_sendq_flush "$sid" ) 2>>"$root/reports"
check "$(grep -c enter "$root/$sid.keys")" 1 "a machine that hides start times still empties the queue"
sid=damaged
: > "$root/$sid.draft"; : > "$root/$sid.keys"
osrc_sendq_put "$sid" message || exit 1
( _managed_endpoint_live() {
    for claim in "$OSRC_HOME/sendq/$sid"/*.msg.sending.*; do printf truncated > "$claim"; done
    return 1
  }
  osrc_sendq_flush "$sid" ) 2>>"$root/reports"
osrc_sendq_flush "$sid" 2>>"$root/reports"
check "$(cat "$OSRC_HOME/sendq/$sid"/.review-*/damaged 2>/dev/null)" truncated "checksum mismatch during send keeps damaged bytes"
check "$(cat "$root/$sid.keys")" "" "damaged payload is never retried"
exit "$fail"
