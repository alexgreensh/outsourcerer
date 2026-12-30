#!/usr/bin/env bash
# Exercise the claim with real, disposable processes and no provider or tmux traffic.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
root="$(mktemp -d "${TMPDIR:-$PWD}/handoff.XXXXXXXX")" || exit 1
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
refuses() { ! "$@" >/dev/null 2>&1; }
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
  _osrc_limit_sweep; _osrc_limit_sweep
  [ "$(grep -c 'session recover unsure' "$OSRC_HOME/lanes/events.jsonl")" = 1 ] && refuses _osrc_limit_recover unsure
}
check 'unknown launch warns once and stays closed' unknown
paired() {
  _osrc_limit_claim paired hop && _osrc_limit_starting paired fresh &&
    _osrc_limit_started paired fresh && refuses _osrc_limit_recover paired
}
check 'live sessions prevent manual release' paired
kill -9 "$old"; wait "$old" 2>/dev/null || :
check 'replacement alone still blocks release' refuses _osrc_limit_recover paired
kill -9 "$new"; wait "$new" 2>/dev/null || :
check 'missing replacement identity still blocks release' refuses _osrc_limit_recover unsure
check 'both gone allow explicit recovery' session recover paired
check 'recovered stop can be claimed' _osrc_limit_claim paired watcher
exit "$fail"
