#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_watch_lane.sh: a finish, a question or a failed send must reach the orchestrator, and one
# session's supervise must never end or replace another session's waiter (0.18.2 "watch" lane).
# Panes agy-idle-after-turn and cx-unsent-wrapped are live captures from
# 2026-12-11 (paths rewritten). dv-limit-free-model is CONSTRUCTED: dv-working.ansi with its spinner
# row replaced by the banner Devin printed in the D3 incident ("Reached free model rate limit").
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FX="$HERE/fixtures/screen"; SFX="$HERE/fixtures/supervise"
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-watch-lane.XXXXXX")" || { echo "FAIL: scratch" >&2; exit 1; }
PIDS=""; trap 'for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# A fake tmux that knows scrollback (-S: <pane>.scroll), the pane folder and the session birth time.
mkdir -p "$TMP/bin" "$TMP/panes" "$TMP/home"
cat > "$TMP/bin/tmux" <<'SH'
#!/bin/bash
D="${FAKE_TMUX_DIR:?}"; cmd="$1"; shift; t=""; S=""; fmt=""
while [ "$#" -gt 0 ]; do case "$1" in -t) t="$2"; shift 2 ;; -S|-E) [ "$1" = -S ] && S="$2"; shift 2 ;; -*) shift ;; *) fmt="$1"; shift ;; esac; done
t="${t#=}"; t="${t%%:*}"
case "$cmd" in
  has-session) [ -f "$D/$t.screen" ] ;;
  capture-pane) [ -f "$D/$t.screen" ] || exit 1; if [ -n "$S" ]; then cat "$D/$t.scroll" 2>/dev/null; else cat "$D/$t.screen"; fi ;;
  display-message|display) case "$fmt" in *pane_current_path*) cat "$D/$t.cwd" 2>/dev/null ;; *session_created*) cat "$D/$t.born" 2>/dev/null ;; *) exit 1 ;; esac ;;
  send-keys) echo "send-keys $t" >> "$D/keys.log" ;;
  list-panes) exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$TMP/bin/tmux"
export HOME="$TMP/home" PATH="$TMP/bin:$PATH" FAKE_TMUX_DIR="$TMP/panes" OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_STREAM=1
export OSRC_CLAUDE_PROJECTS_DIR="$TMP/projects" OSRC_CLAUDE_SESSIONS_DIR="$TMP/ccsessions"
export OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_CONFIRM=0 OSRC_SUPERVISE_SETTLE=0 OSRC_SUPERVISE_TICK_SECS=86400
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID
fresh() { export OSRC_HOME="$TMP/h$1"; mkdir -p "$OSRC_HOME/jobs" "$OSRC_HOME/sessions" "$OSRC_HOME/supervise/S"
  date +%s > "$OSRC_HOME/supervise/S/tick.time"; rm -f "$TMP/panes"/*; }
own() { mkdir -p "$OSRC_HOME/owners/$1"; : > "$OSRC_HOME/owners/$1/$2"; }
sup() { perl -e 'alarm shift; exec @ARGV' "${T:-60}" "$SRC" supervise "$@" 2>>"$TMP/err"; }
lib() { ( a=("$@"); OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1; "${a[@]}" ); }
scr() { ( e="$1" f="$2"; OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1; _osrc_screen_analyze_text "$e" < "$f"; printf '%s|%s|%s' "$OSRC_SCR_STATE" "$OSRC_SCR_EVIDENCE" "${OSRC_SCR_COMPOSER:-}" ); }

echo "=== screens that used to read as unknown or as never started ==="
for e in codex ""; do
  r="$(scr "$e" "$FX/cx-unsent-wrapped.ansi")"
  case "$r" in "composer|composer holds unsent text: Thanks. New goal (30 min)"*"|Thanks. New goal"*"identical), report gold"*"in parallel.") ok "codex wrapped unsent text is read whole [hint '${e:-guess}']" ;; *) bad "codex wrapped composer [${e:-guess}]: $r" ;; esac
done
r="$(scr devin "$FX/dv-limit-free-model.ansi")"
case "$r" in "limit|"*"Reached free model rate limit"*) ok "Devin free-model rate limit is a limit, not working" ;; *) bad "Devin free rate limit: $r" ;; esac
r="$(scr devin "$FX/dv-working.ansi")"; case "$r" in working\|*) ok "Devin working hint alone is still working" ;; *) bad "dv-working: $r" ;; esac

echo "=== a send into a usage limit is not delivered (D2) ==="
vfy() { ( fx="$1"; OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1; export OSRC_SEND_VERIFY_SECS=2
  _osrc_screen_capture() { cat "$FX/$fx.ansi"; }; sleep() { :; }
  _osrc_send_verify_screen p devin "hello there" composer 0 1; printf '%s|%s' "$?" "$OSRC_SEND_EVIDENCE" ); }
r="$(vfy dv-limit-free-model)"
case "$r" in "1|the engine is at a usage limit"*) ok "send into a rate-limited Devin fails with the banner" ;; *) bad "limit send verify: $r" ;; esac
r="$(vfy dv-working)"; case "$r" in 0\|*) ok "send that starts work is still verified" ;; *) bad "working send verify: $r" ;; esac

echo "=== a finished agy lane whose prompt scrolled off reports idle ==="
fresh 1; own S a1; cp "$FX/agy-idle-after-turn.ansi" "$TMP/panes/a1.screen"
printf '> Phase 2: export the 10M chats and write PHASE2-REPORT.md\n▸ Thought for 4s\n' > "$TMP/panes/a1.scroll"
# Waits on the condition, not a window: supervise exits the moment it delivers an event, so the
# 300s cap is only a deadline (a fixed 6s window failed at load 430: two observations did not fit).
out="$(T=330 OSRC_SUPERVISE_MAX_SECS=300 sup --session S)"
grep -q '^EVENT idle a1 ' <<<"$out" && ok "finished agy lane delivers idle" || bad "no idle for finished agy lane: [$out]"
fresh 2; own S a2; cp "$FX/agy-idle.ansi" "$TMP/panes/a2.screen"
# The negative must reach a verdict (done all, or the cap's stalled line): an empty run proves nothing.
out="$(T=150 OSRC_SUPERVISE_MAX_SECS=120 sup --session S)"
if grep -q '^EVENT idle a2 ' <<<"$out"; then bad "fresh agy pane with no turn reported idle: [$out]"
elif grep -q '^EVENT ' <<<"$out"; then ok "agy pane that never took a turn stays quiet ($(head -1 <<<"$out" | cut -d' ' -f2-3))"
else bad "supervise gave no verdict on the fresh agy pane: [$out]"; fi

echo "=== another session never ends or replaces this session's waiter ==="
fresh 6; own S w1; cp "$SFX/cc-working-turn.txt" "$TMP/panes/w1.screen"
( T=400 OSRC_SUPERVISE_MAX_SECS=360 sup --session S > "$TMP/a.out" ) & A=$!; PIDS="$PIDS $A"
i=0; until ls "$OSRC_HOME/supervise/S"/armseq.[0-9]* >/dev/null 2>&1; do i=$((i+1)); [ "$i" -lt 100 ] || break; perl -e 'select(undef,undef,undef,0.2)'; done
apid="$(ls "$OSRC_HOME/supervise/S"/armed.* 2>/dev/null | head -1)"; apid="${apid##*.}"; PIDS="$PIDS $apid"
alive() { [ -n "$apid" ] && kill -0 "$apid" 2>/dev/null && ! grep -q superseded "$TMP/a.out"; }
alive && ok "waiter A armed (pid $apid)" || bad "waiter A never armed"
CLAUDE_CODE_SESSION_ID=OTHER OSRC_SUPERVISE_MAX_SECS=3 sup --session S >/dev/null; perl -e 'select(undef,undef,undef,2.5)'
alive && ok "a supervise --session S from another session does not supersede A" || bad "another session's supervise superseded A: $(cat "$TMP/a.out")"
CLAUDE_CODE_SESSION_ID=OTHER sup --stop --session S >/dev/null; perl -e 'select(undef,undef,undef,1.5)'
alive && ok "supervise --stop from another session leaves A running" || bad "another session's --stop ended A"
sup --session S --once >/dev/null; perl -e 'select(undef,undef,undef,2.5)'
alive && ok "a supervise --once does not supersede A" || bad "--once superseded A: $(cat "$TMP/a.out")"
OSRC_SUPERVISE_MAX_SECS=3 sup --session S >/dev/null & B=$!; PIDS="$PIDS $B"; wait "$B"
i=0; while alive && [ "$i" -lt 25 ]; do perl -e 'select(undef,undef,undef,0.2)'; i=$((i+1)); done
grep -q 'superseded by a newer supervise' "$TMP/a.out" && ok "the same session's newer waiter still supersedes A" || bad "own newer waiter did not supersede A: $(cat "$TMP/a.out")"

echo "=== a send killed while verifying says so (D10) ==="
( OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1
  _managed_menu_detect() { echo "MENU none"; }; _session_send_effort_guard() { return 0; }
  _managed_session_send() { : > "$TMP/send.started"; sleep 2; }; SESSION_NAME=lane-x
  _osrc_session_send_report "hello" ) > "$TMP/send.out" 2>&1 & S1=$!; PIDS="$PIDS $S1"
i=0; until [ -f "$TMP/send.started" ] || [ "$i" -ge 300 ]; do perl -e 'select(undef,undef,undef,0.2)'; i=$((i+1)); done; kill -TERM "$S1"; wait "$S1"; rc=$?
grep -q '^EVENT failed lane-x [0-9]* send interrupted by a signal' "$TMP/send.out" && ok "interrupted send prints EVENT failed (rc $rc)" || bad "interrupted send was silent: [$(cat "$TMP/send.out")]"
grep -q '^NEXT .*session state' "$TMP/send.out" && ok "and tells how to check the pane" || bad "no NEXT line: [$(cat "$TMP/send.out")]"


echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
