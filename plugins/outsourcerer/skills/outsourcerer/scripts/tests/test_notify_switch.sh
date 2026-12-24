#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_notify_switch.sh: desktop notifications are off until `outsourcerer notify on`. The switch is a
# file read on every send by lib/notify.sh and lib/watchsvc.sh, so a process that is already running
# follows a flip. Events are logged either way and OSRC_NOTIFY_CMD does not depend on the switch.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; L="$HERE/../lib"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-notify-switch.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
P=""; trap '[ -z "$P" ] || kill "$P" 2>/dev/null; rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OUT="$TMP/out" OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0
mkdir -p "$HOME" "$TMP/bin"
unset OSRC_NOTIFY_CMD OSRC_NOTIFY_QUIET OSRC_NOTIFY_MAX OSRC_NOTIFY_WINDOW OSRC_WATCH_NOTIFY OSRC_JOB_DIR CLAUDE_CODE_SESSION_ID
export OSRC_NOTIFY=1   # the environment allows notifications: only the switch decides here
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
fresh() { export OSRC_HOME="$TMP/h$1"; mkdir -p "$OSRC_HOME"; : > "$OUT"; }
# Stubs for both desktops: nothing here can reach a real one.
printf '#!/bin/sh\necho Darwin\n' > "$TMP/bin/uname"
for b in osascript notify-send; do printf '#!/bin/sh\necho "%s $*" >> "$OUT"\n' "$b" > "$TMP/bin/$b"; done
chmod +x "$TMP/bin/"*
libs() { PATH="$TMP/bin:$PATH"; OSRC_PLATFORM=mac; . "$L/supervise.sh"; . "$L/atomic-claim.sh"; . "$L/watchsvc.sh"; . "$L/notify.sh"; }
ev() { ( libs; _sv_append "$1" "$2" detail next test ); }
ws() { ( libs; _ws_notify "watch title" "$1"; wait ); }
got() { grep -c "$1" "$OUT"; }
rows() { grep -c . "$OSRC_HOME/lanes/events.jsonl"; }
sw() { "$SRC" notify "$@"; }

echo "=== default: off ==="
fresh 1; ev approval A1; ev done A2; ws W1
[ ! -s "$OUT" ] && ok "default: neither lane events nor the watcher reach the desktop" || no "default sent: $(cat "$OUT")"
[ "$(rows)" = 2 ] && ok "both events are still logged" || no "event rows: $(rows)"
( OSRC_WATCH_NOTIFY=1; libs; _ws_notify t W1; wait ); [ ! -s "$OUT" ] && ok "OSRC_NOTIFY=1 and OSRC_WATCH_NOTIFY=1 do not turn it on" || no "env turned it on"
OSRC_NOTIFY_CMD='echo "cmd $2" >> "$OUT"' ev approval A3
[ "$(cat "$OUT")" = "cmd A3: approval held" ] && ok "OSRC_NOTIFY_CMD works while the desktop is off" || no "cmd: $(cat "$OUT")"

echo "=== the command ==="
fresh 2
out="$(sw status 2>&1)"; grep -q '^desktop notifications: off' <<<"$out" && ok "status: off by default" || no "status: $out"
out="$(sw on 2>&1)" && grep -q '^desktop notifications: on$' <<<"$out" && ok "notify on" || no "on: $out"
grep -q '^desktop notifications: on$' <<<"$(sw 2>&1)" && ok "it persists, and no argument means status" || no "not persisted"
ev approval B1; ws W2
[ "$(got '^osascript .*B1: approval held')" = 1 ] && [ "$(got '^osascript .*watch title W2')" = 1 ] && ok "on: lane events and the watcher use osascript" || no "on: $(cat "$OUT")"
OSRC_NOTIFY=0 ev approval B2; [ "$(got B2)" = 0 ] && ok "OSRC_NOTIFY=0 still silences lane events" || no "OSRC_NOTIFY=0 ignored"
sw off >/dev/null 2>&1; : > "$OUT"; ev approval B3; ws W3
[ ! -s "$OUT" ] && ok "off again: nothing" || no "off: $(cat "$OUT")"
sw maybe >/dev/null 2>&1; rc=$?; [ "$rc" = 2 ] && grep -q ': off' <<<"$(sw status 2>&1)" && ok "an unknown word is refused and changes nothing" || no "unknown word rc $rc"
sw on extra >/dev/null 2>&1; rc=$?; [ "$rc" = 2 ] && grep -q ': off' <<<"$(sw status 2>&1)" && ok "an extra argument is refused and changes nothing" || no "extra argument rc $rc"
fresh 2b; : > "$OSRC_HOME/notify"
( . "$L/notify.sh"; cmd_notify on ) >/dev/null 2>&1; rc=$?; [ "$rc" = 1 ] && ok "a switch that cannot be written is an error, not a silent on" || no "unwritable rc $rc"

echo "=== a running process follows a flip ==="
fresh 3
( libs; n=0
  while [ "$n" -lt 3 ]; do
    [ -f "$TMP/go$((n + 1))" ] || { sleep 0.1; continue; }
    n=$((n + 1)); _sv_append approval "R$n" detail next test; _ws_notify "watch title" "V$n"; sleep 0.3; : > "$TMP/did$n"
  done ) & P=$!
round() { : > "$TMP/go$1"; local i=0; while [ ! -f "$TMP/did$1" ] && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i+1)); done; [ -f "$TMP/did$1" ] || no "round $1 never ran"; }
round 1; [ ! -s "$OUT" ] && ok "running, never switched: nothing" || no "round 1: $(cat "$OUT")"
sw on >/dev/null 2>&1; round 2
[ "$(got 'R2: approval held')" = 1 ] && [ "$(got V2)" = 1 ] && ok "switched on while it runs: both senders notify" || no "round 2: $(cat "$OUT")"
sw off >/dev/null 2>&1; round 3
[ "$(got R3)" = 0 ] && [ "$(got V3)" = 0 ] && ok "switched off while it runs: both stop" || no "round 3: $(cat "$OUT")"
[ "$(rows)" = 3 ] && ok "all three events are logged" || no "event rows: $(rows)"

echo "=== $pass passed, $fail failed ==="
[ "$fail" -eq 0 ]
