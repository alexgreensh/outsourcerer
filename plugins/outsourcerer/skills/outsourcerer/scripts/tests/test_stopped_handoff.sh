#!/usr/bin/env bash
# Exercise the claim with real, disposable processes and no provider or tmux traffic.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
root="$(mktemp -d)" || exit 1
export HOME="$root" OSRC_HOME="$root/osrc" OSRC_SOURCED=1 OSRC_HEARTBEAT_DISABLED=1
unset TMUX TMUX_PANE
set --
. ./outsourcerer.sh >/dev/null || exit 1
tmux() { return 1; }
osrc_notify_event() { :; }
sleep 180 & old=$!
sleep 180 & new=$!
trap 'rm -rf "$root"' EXIT
mkdir -p "$OSRC_SESSIONS" "$OSRC_HOME/lanes/state"
register() {
  jq -cn --arg id "$1" --arg pid "$2" --arg start "$(_pid_start_identity "$2")" \
    '{event:"start",session_id:$id,harness_pid:$pid,pid_start:$start}' >> "$OSRC_SESSION_REGISTRY"
}
register lost "$old"
register unsure "$old"
register paired "$old"
register fresh "$new"
fail=0
check() {
  local title="$1"; shift
  if "$@"; then echo "PASS $title"; else echo "FAIL $title"; fail=$((fail+1)); fi
}
refuses() { type "$1" >/dev/null 2>&1 && ! "$@" >/dev/null 2>&1; }
crash() {
  local pid id="$1"
  bash -c 'id="$1"; set --; . ./outsourcerer.sh >/dev/null; _osrc_limit_claim "$id" hop || exit 1
    if [ "$id" = unsure ]; then _osrc_limit_starting "$id" fresh || exit 1; fi
    echo ready > "$HOME/$id"; exec sleep 180' bash "$id" &
  pid=$!
  for ((i=0;i<200;i++)); do [ ! -f "$root/$id" ] || break; kill -0 "$pid" 2>/dev/null || return 1; sleep 0.05; done
  [ -f "$root/$id" ] || return 1
  refuses _osrc_limit_claim "$id" hop || return 1
  kill -9 "$pid" || return 1
  wait "$pid" 2>/dev/null || :
  [ "$id" = unsure ] || _osrc_limit_claim lost hop
}
check 'live claim held, killed owner before intent reclaimable' crash lost
check 'watcher cannot race a hop' refuses _osrc_limit_claim lost watcher
unreadable() (
  _osrc_limit_claim damaged hop || return 1
  _osrc_disk_ident() { return 1; }
  refuses _osrc_limit_claim damaged watcher && refuses _osrc_limit_starting damaged replacement
)
check 'unreadable owner blocks takeover and launch' unreadable
unknown() {
  crash unsure || return 1
  refuses _osrc_limit_claim unsure watcher && refuses _osrc_limit_claim unsure hop || return 1
  # Kill the notifier between the event append and its local marker.
  bash -c '. ./outsourcerer.sh >/dev/null
    osrc_notify_event() { local me="${BASHPID:-$(exec sh -c '\''echo "$PPID"'\'')}"; kill -9 "$me"; }
    _osrc_limit_warn unsure' 2>/dev/null
  [ "$?" = 137 ] && [ ! -e "$OSRC_HOME/lanes/state/unsure.limithop.d/reported" ] || return 1
  _osrc_limit_sweep; _osrc_limit_sweep
  [ "$(grep -c 'session recover unsure' "$OSRC_HOME/lanes/events.jsonl")" = 1 ] && refuses _osrc_limit_recover unsure
}
check 'unknown launch warns once and stays closed' unknown
paired() {
  _osrc_limit_claim paired hop && _osrc_limit_starting paired fresh &&
    _osrc_limit_started paired fresh && refuses _osrc_limit_recover paired &&
    jq -e --arg p "$old" --arg q "$new" '.old.pid==$p and .replacement.pid==$q and
       .old.start!="" and .replacement.start!=""' "$OSRC_HOME/lanes/state/paired.limithop.d/claim" >/dev/null
}
check 'live sessions prevent manual release' paired
launch() (
  local _hop_from="" SESSION_NAME=linked OSRC_MOVE_FROM=manual
  register manual "$old"
  tmux() { echo "$new"; }
  _session_engine_pid() { echo "$new"; }
  _osrc_limit_manual start && _session_registry_append start codex test "" started launch test &&
    jq -e --arg p "$new" '.step=="started" and .replacement.pid==$p and .replacement.engine==$p' \
      "$OSRC_HOME/lanes/state/manual.limithop.d/claim" >/dev/null && refuses _osrc_limit_claim manual watcher
)
check 'manual command and startup record share the same claim' launch
missing_original() {
  _osrc_limit_claim absent hop && _osrc_limit_starting absent fresh && _osrc_limit_started absent fresh
}
missing_original_ok=0
missing_original && missing_original_ok=1
kill -9 "$old"; wait "$old" 2>/dev/null || :
check 'replacement alone still blocks release' refuses _osrc_limit_recover paired
kill -9 "$new"; wait "$new" 2>/dev/null || :
check 'missing replacement identity still blocks release' refuses _osrc_limit_recover unsure
missing_stays_closed() { [ "$missing_original_ok" = 1 ] && refuses _osrc_limit_recover absent; }
check 'missing original identity still blocks release' missing_stays_closed
recover() ( session recover paired )
check 'both gone allow explicit recovery' recover
check 'recovered stop can be claimed' _osrc_limit_claim paired watcher
# A failed launch has a way out: a person checks, and a running replacement still refuses.
running() ( tmux() { [ "$1" = has-session ]; }; have() { return 0; }; refuses _osrc_limit_recover unsure --checked )
check 'a running replacement refuses --checked' running
checked() ( session recover unsure --checked ) >/dev/null
check 'a checked failed launch is released' checked
check 'and its session can be claimed again' _osrc_limit_claim unsure hop
# A new stop frees a claim only when nobody else can be in the checkout.
sleep 180 & alive=$!
register alive "$alive"; register stop "$alive"; register stop2 "$alive"
state="$OSRC_HOME/lanes/state"
stop_free() { _osrc_limit_new_stop "$1" && [ ! -d "$state/$1.limithop.d" ]; }
stop_held() { _osrc_limit_new_stop "$1" && [ -d "$state/$1.limithop.d" ]; }
watched() { _osrc_limit_claim stop watcher "$$" && _osrc_limit_locked stop _osrc_limit_continue "$$" && refuses _osrc_limit_claim stop hop && stop_free stop; }
check 'a session the watcher continued can move at its next stop' watched
moved() { _osrc_limit_claim stop2 hop && _osrc_limit_starting stop2 alive && stop_held stop2 && _osrc_limit_started stop2 alive && stop_held stop2; }
check 'an unknown or live replacement keeps the claim at the next stop' moved
kill -9 "$alive"; wait "$alive" 2>/dev/null || :
check 'a finished replacement frees it at the next stop' stop_free stop2
older() {
  mkdir -p "$state/o1.limithop.d" "$state/o2.limithop.d" && echo watcher > "$state/o1.limithop.d/owner" && echo hop > "$state/o2.limithop.d/owner" || return 1
  _osrc_limit_claim o1 watcher && refuses _osrc_limit_claim o1 hop && refuses _osrc_limit_claim o2 watcher && stop_free o1 && stop_free o2
}
check 'claims from an older release still work and still end' older
blind() ( _osrc_disk_ident() { return 1; }; _osrc_limit_claim blind hop && refuses _osrc_limit_claim blind watcher && _osrc_limit_starting blind next )
check 'no readable start time: one owner, and the move still runs' blind
exit "$fail"
