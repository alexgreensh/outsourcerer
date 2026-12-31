#!/usr/bin/env bash
# test_limit_park.sh -- a live session that hits its plan limit parks its lane and moves the work
# (lib/limit-park.sh, wired into supervise's `limit` branch). Every banner here is a committed
# capture from tests/fixtures (no banner text is written by this test):
#   1. per harness, the engine's own banner parks the RIGHT lane until the reset it states
#      (cc 5-hour, codex usage, devin plan, antigravity quota); a second tick does not slide the park
#   2. screens supervise's loose grep calls `limit` but the strict reader does not (a tool's 429
#      output, a limit already recovered from) never park anything
#   3. the hop: manual mode offers the exact command + a handoff file and launches nothing; auto mode
#      launches it once, in the session's cwd, owned by the same orchestrator; a short backoff waits
#   4. paid-lane consent: when only a cash lane could take the work, nothing is picked or launched
#   5. through _sv_observe: the event carries the park and the move command
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"
FX="$SCRIPT_DIR/fixtures/screen"; SFX="$SCRIPT_DIR/fixtures/supervise"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_SOURCED=1
mkdir -p "$HOME" "$OSRC_HOME"
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
set --; . "$SRC" >/dev/null 2>&1
type _osrc_limit_session >/dev/null 2>&1 || { echo "FAIL: lib/limit-park.sh not loaded"; exit 1; }

# PATH isolation (same shape as test_failover_pick): only the fakes below are "installed".
FB="$TMP/fakebin"; mkdir -p "$FB"
_jq="$(command -v jq)"; ln -sf "$_jq" "$FB/jq"
export PATH="$FB:/usr/bin:/bin:/usr/sbin:/sbin"; hash -r
tmux() { return 1; }   # no live tmux: the handoff falls back to the capture supervise already read

reg() { # <id> <provider> <model> <cwd>
  mkdir -p "$OSRC_SESSIONS"
  jq -cn --arg id "$1" --arg p "$2" --arg m "$3" --arg c "$4" \
    '{schema_version:"1",event:"start",session_id:$id,provider:$p,model:$m,cwd:$c,state:"started"}' >> "$OSRC_SESSION_REGISTRY"
}
reset_state() { rm -rf "$OSRC_POSTURE_DIR" "$OSRC_HOME/lanes"; mkdir -p "$OSRC_HOME/lanes/state"; }
# the marker's own key (cc.down for Claude Code, never or.down); the lane-down API takes the vehicle token
parked_until() { _posture_get "$1" down 2>/dev/null; }
down() { _lane_down_active "$(_osrc_limit_tok "$1")"; }

echo "=== 1. per harness: the banner parks its own lane until the stated reset ==="
OSRC_LIMIT_HOP_AUTO=0; export OSRC_LIMIT_HOP_AUTO
for spec in "cc $FX/cc-limit-5hour.ansi cc" "codex $FX/cx-limit-usage.ansi cx" "devin $FX/dv-limit-plan.ansi dv" "agy $SFX/agy-quota-reached.txt gm"; do
  set -- $spec; eng="$1"; f="$2"; lane="$3"
  reset_state; SV_D=""; SV_NX=""
  # the window is checked as epochs on both sides of the call: an overloaded host can take many
  # seconds per step, so "now + secs" is only stable when read before (lo) and after (hi)
  _osrc_screen_analyze_text "$eng" < "$f"; t0="$(date +%s)"; want="$(_osrc_limit_reset_secs "$OSRC_SCR_LIMIT_DETAIL" "$t0")"
  _osrc_limit_session "s-$eng" "$eng" "$(cat "$f")" ""
  t1="$(date +%s)"; got="$(parked_until "$lane")"
  lo=$(( t0 + want )); hi=$(( t1 + want + 60 ))   # never before the stated reset, at most 60s slack after it
  if [ -n "$want" ] && down "$lane" && [ -n "$got" ] && [ "$got" -ge "$lo" ] && [ "$got" -le "$hi" ]; then ok "$eng: $lane parked until $(( got - t1 ))s from now (stated reset ${want}s, +60s slack at most)"
  else no "$eng: lane $lane park-until=${got:-none}, want [$lo,$hi]"; fi
  case "$(_lane_down_reason "$(_osrc_limit_tok "$lane")")" in *"stated reset"*) ok "$eng: reason names the stated reset" ;; *) no "$eng: reason: $(_lane_down_reason "$(_osrc_limit_tok "$lane")")" ;; esac
  case "$SV_D" in "plan limit hit: "*"$lane parked until its stated reset"*) ok "$eng: event detail names the park" ;; *) no "$eng: SV_D=$SV_D" ;; esac
  for other in cc cx dv gm or; do [ "$other" = "$lane" ] && continue; [ -n "$(parked_until "$other")" ] && no "$eng: also parked $other"; done
done
# devin states a RELATIVE reset; a second tick 120s later must not slide the park forward
reset_state; cap="$(cat "$FX/dv-limit-plan.ansi")"
_osrc_limit_session s-dv devin "$cap" ""; first="$(_posture_get dv down)"
printf '%s\n' "$(( first - 120 ))" > "$OSRC_POSTURE_DIR/dv.down"
_osrc_limit_session s-dv devin "$cap" ""; second="$(_posture_get dv down)"
[ "$second" = "$(( first - 120 ))" ] && ok "same banner on the next tick keeps the park (no slide)" || no "park moved: $first -> $second"
# a later stop after the park expired parks again
printf '%s\n' "$(( $(date +%s) - 5 ))" > "$OSRC_POSTURE_DIR/dv.down"
_osrc_limit_session s-dv devin "$cap" ""
down dv && ok "same banner after the park expired parks again" || no "expired park not renewed"

echo "=== 2. loose-grep 'limit' screens the strict reader rejects never park ==="
for spec in "cc $FX/cc-tool-multiline-429.txt cc" "devin $FX/dv-limit-then-continue.ansi dv" "codex $FX/cx-limit-recovered.txt cx"; do
  set -- $spec; reset_state; SV_D=""
  _osrc_limit_session "s-neg" "$1" "$(cat "$2")" ""
  if down "$3"; then no "$(basename "$2"): parked $3 on a non-banner"; else ok "$(basename "$2"): no park"; fi
  [ -z "$SV_D" ] && ok "$(basename "$2"): event left as supervise wrote it" || no "$(basename "$2"): SV_D=$SV_D"
done

echo "=== 3. the hop ==="
# target: Claude Code with plan proof (subscription, so no spend consent needed); same fake as test_failover_pick
cat > "$FB/claude" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
  printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","storedClaudeAiLogin":true,"planTier":"max"}\n'
else echo ok; fi
EOF2
chmod +x "$FB/claude"; hash -r
WT="$TMP/wt"; mkdir -p "$WT"; CX="$FX/cx-limit-usage.ansi"
reset_state; rm -f "$OSRC_SESSION_REGISTRY"; reg s-cx codex gpt-5.6 "$WT"
SPY="$TMP/spy.sh"; SCRIPT_PATH="$SPY"; : > "$TMP/spy.log"
printf '#!/usr/bin/env bash\n{ printf "cwd=%%s\\n" "$PWD"; printf "owner=%%s\\n" "${CLAUDE_CODE_SESSION_ID:-}"; for a in "$@"; do printf "arg=%%s\\n" "$a"; done; } >> %q\n' "$TMP/spy.log" > "$SPY"; chmod +x "$SPY"
printf 'manual\n' > "$OSRC_MODE_FILE"; export OSRC_LIMIT_HOP_AUTO=1; SV_D=""; SV_NX=""
_osrc_limit_session s-cx codex "$(cat "$CX")" owner-1
case "$SV_NX" in "cd "*"&& "*"--provider "*" session start"*"handoff"*"handoff/s-cx.txt"*) ok "manual: NEXT is the exact move command" ;; *) no "manual NEXT: $SV_NX" ;; esac
case "$SV_D" in *"ready to move to cc"*"driving mode manual"*) ok "manual: detail offers the move to Claude Code" ;; *) no "manual SV_D: $SV_D" ;; esac
hf="$OSRC_HOME/lanes/handoff/s-cx.txt"
grep -q "hit your usage limit" "$hf" 2>/dev/null && ok "handoff file holds the stopped pane's history" || no "handoff file missing/empty"
[ "$(stat -c %a "$hf" 2>/dev/null || stat -f %Lp "$hf" 2>/dev/null)" = 600 ] && ok "handoff file is private (600)" || no "handoff perms"
sleep 1; [ -s "$TMP/spy.log" ] && no "manual mode launched something" || ok "manual: nothing launched"
SV_NX=""; _osrc_limit_session s-cx codex "$(cat "$CX")" owner-1
case "$SV_NX" in *"session start"*) ok "later tick keeps the move command as NEXT" ;; *) no "reminder NEXT: $SV_NX" ;; esac

printf 'auto\n' > "$OSRC_MODE_FILE"; reset_state; SV_D=""
_osrc_limit_session s-cx codex "$(cat "$CX")" owner-1
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do grep -q '^arg=' "$TMP/spy.log" 2>/dev/null && break; sleep 0.5; done
case "$SV_D" in *"auto mode launched a request to move to cc"*"awaiting confirmation"*) ok "auto: launch awaits verification" ;; *) no "auto SV_D: $SV_D" ;; esac
grep -qx "cwd=$WT" "$TMP/spy.log" 2>/dev/null && ok "auto: launched in the session's cwd" || no "auto cwd: $(cat "$TMP/spy.log" 2>/dev/null)"
grep -qx "owner=owner-1" "$TMP/spy.log" 2>/dev/null && ok "auto: the new session is owned by the same orchestrator" || no "auto owner"
grep -q '^arg=session$' "$TMP/spy.log" && grep -q '^arg=start$' "$TMP/spy.log" && grep -q "^arg=\[handoff\].*$hf" "$TMP/spy.log" \
  && ok "auto: session start with the handoff note pointing at the saved screen" || no "auto args: $(cat "$TMP/spy.log")"
: > "$TMP/spy.log"; _osrc_limit_session s-cx codex "$(cat "$CX")" owner-1; sleep 2
[ -s "$TMP/spy.log" ] && no "same stop launched twice" || ok "auto: one launch per stop"
# agy's own backoff is a short timer: park, but wait rather than move
reset_state; : > "$TMP/spy.log"; SV_D=""
_osrc_limit_session s-agy agy "$(cat "$SFX/agy-retry-backoff.txt")" owner-1; sleep 1
case "$SV_D" in *"sooner than a move"*) ok "short backoff waits instead of moving" ;; *) no "backoff SV_D: $SV_D" ;; esac
[ -s "$TMP/spy.log" ] && no "backoff launched a move" || ok "backoff: nothing launched"

echo "=== 4. paid-lane consent ==="
# Claude Code stops; the only other installed lane is Codex, whose billing this home cannot prove
rm -f "$FB/claude"; printf '#!/usr/bin/env bash\necho ok\n' > "$FB/codex"; chmod +x "$FB/codex"; hash -r
reset_state; : > "$TMP/spy.log"; SV_D=""; SV_NX=""; reg s-cc cc claude-opus-5-5 "$WT"
unset OSRC_FAILOVER_CASH_OK OSRC_SPEND_OK
# Exercise the consent gate even when the fixture's 3pm reset is minutes away.
OSRC_LIMIT_HOP_MIN=1 _osrc_limit_session s-cc cc "$(cat "$FX/cc-limit-5hour.ansi")" owner-1; sleep 1
case "$SV_D" in *"no other ready lane has headroom"*"cx would take it but need spend consent"*) ok "only an unproven-billing lane left: nothing picked, consent named" ;; *) no "consent SV_D: $SV_D" ;; esac
[ -s "$TMP/spy.log" ] && no "launched onto a paid lane without consent" || ok "auto mode launched nothing without consent"
down cc && ok "the Claude Code lane is parked (key cc)" || no "cc not parked"
[ -z "$(parked_until or)" ] && ok "OpenRouter is not parked by a Claude Code stop" || no "a Claude stop parked or"

echo "=== 5. through supervise ==="
reset_state; printf 'manual\n' > "$OSRC_MODE_FILE"; rm -f "$FB/codex"
printf '#!/usr/bin/env bash\nif [ "$1" = auth ]; then printf "%%s\\n" "{\\"loggedIn\\":true,\\"authMethod\\":\\"claude.ai\\",\\"apiProvider\\":\\"firstParty\\",\\"subscriptionType\\":\\"max\\",\\"storedClaudeAiLogin\\":true,\\"planTier\\":\\"max\\"}"; else echo ok; fi\n' > "$FB/claude"; chmod +x "$FB/claude"; hash -r
have() { case "$1" in tmux) return 0 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
tmux() { case "$1" in has-session) return 0 ;; *) return 1 ;; esac; }
_osrc_screen_capture() { cat "$CX"; }
osrc_approver_tick() { return 1; }
_sv_observe s-cx "$(date +%s)" supervise owner-1
[ "$SV_K" = limit ] && ok "supervise kind stays limit" || no "SV_K=$SV_K"
case "$SV_D" in *"cx parked until its stated reset"*) ok "supervise detail carries the park" ;; *) no "supervise SV_D: $SV_D" ;; esac
case "$SV_NX" in *"session start"*) ok "supervise NEXT is the move command" ;; *) no "supervise NEXT: $SV_NX" ;; esac
down cx && ok "supervise tick parked cx" || no "supervise did not park"

echo "---"; echo "limit-park: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
