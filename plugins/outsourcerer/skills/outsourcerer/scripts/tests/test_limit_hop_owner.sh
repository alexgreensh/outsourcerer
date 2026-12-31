#!/usr/bin/env bash
# test_limit_hop_owner.sh -- one stopped session, one owner of its follow-up (torture H4, H5):
#   H4: auto mode launches at most ONE fresh session per stop. The park of a banner with no stated reset
#       is a short self-healing window; when it lapses and the same banner re-parks on the next tick, the
#       hop claim must survive (it was rmdir'd, so each TTL launched another agent: 3 from 8 ticks).
#   H5: the limit hop (a fresh agent in the session's cwd) and the watcher's auto `continue` (the stopped
#       agent itself) never both drive one worktree. Whichever acts first owns the stop; the other stands
#       down, checked at both entry points (_osrc_limit_hop and _ws_limits).
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"
FX="$SCRIPT_DIR/fixtures/screen"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_SOURCED=1 OSRC_WATCH_RESUME_JITTER=0 OSRC_WATCH_NOTIFY=0
mkdir -p "$HOME" "$OSRC_HOME"
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID OSRC_WATCH_LIMIT_AUTO
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
set --; . "$SRC" >/dev/null 2>&1
type _osrc_limit_session >/dev/null 2>&1 && type _ws_limits >/dev/null 2>&1 || { echo "FAIL: libs not loaded"; exit 1; }

FB="$TMP/fakebin"; mkdir -p "$FB"; ln -sf "$(command -v jq)" "$FB/jq"
export PATH="$FB:/usr/bin:/bin:/usr/sbin:/sbin"; hash -r
tmux() { return 1; }   # no live tmux: the handoff falls back to the capture
# hop target: Claude Code on a plan (subscription, no spend consent needed), as in test_limit_park
printf '#!/usr/bin/env bash\nif [ "$1" = auth ]; then printf "%%s\\n" "{\\"loggedIn\\":true,\\"authMethod\\":\\"claude.ai\\",\\"apiProvider\\":\\"firstParty\\",\\"subscriptionType\\":\\"max\\",\\"storedClaudeAiLogin\\":true,\\"planTier\\":\\"max\\"}"; else echo ok; fi\n' > "$FB/claude"
chmod +x "$FB/claude"; hash -r
WT="$TMP/wt"; mkdir -p "$WT"; CX="$FX/cx-limit-usage.ansi"
# one spy stands in for the script: `session start` = a hop launch, `session send continue` = the watcher
SPY="$TMP/spy.sh"; SCRIPT_PATH="$SPY"; LOGF="$TMP/spy.log"
printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "${OUTSOURCERER_TMUX:-hop}" "$*" >> %q\n' "$LOGF" > "$SPY"; chmod +x "$SPY"
launches() { grep -c ' session start ' "$LOGF" 2>/dev/null | tr -d ' '; }
continues() { grep -c '^s-cx session send continue$' "$LOGF" 2>/dev/null | tr -d ' '; }
wait_launch() { local i=0; while [ "$i" -lt 120 ]; do [ "$(launches)" -ge "$1" ] && return 0; sleep 0.25; i=$((i+1)); done; return 1; }
fresh() {
  rm -rf "$OSRC_POSTURE_DIR" "$OSRC_HOME/lanes" "$OSRC_HOME/watchsvc" "$OSRC_HOME/owners"; : > "$LOGF"
  mkdir -p "$OSRC_HOME/lanes/state" "$OSRC_SESSIONS"; rm -f "$OSRC_SESSION_REGISTRY"
  jq -cn --arg c "$WT" '{schema_version:"1",event:"start",session_id:"s-cx",provider:"codex",model:"gpt-5.6",cwd:$c,state:"started"}' >> "$OSRC_SESSION_REGISTRY"
}
expire() { printf '%s\n' "$(( $(date +%s) - 5 ))" > "$OSRC_POSTURE_DIR/cx.down"; }   # the park window lapsed
tick() { SV_D=""; SV_NX=""; _osrc_limit_session s-cx codex "$(cat "$CX")" owner-1; }
watcher() { # the installed watcher sees s-cx parked on a limit whose reset has passed
  mkdir -p "$OSRC_HOME/watchsvc" "$OSRC_HOME/owners/owner-1"; echo fallback > "$OSRC_HOME/watchsvc/installed"
  : > "$OSRC_HOME/owners/owner-1/s-cx"
  _sv_state_read s-cx; SVS_LK='limit:111'; _sv_state_write s-cx
  _sv_append limit s-cx "plan limit hit: usage limit (epoch $(( $(date +%s) - 10 )))" next test owner-1
  _ws_continue_ok() { return 0; }   # billing + screen re-read have their own tests (test_watchsvc)
  OSRC_STREAM=1 _ws_limits
}

echo "=== H4: a lapsed park re-parked by the same banner does not hop again ==="
printf 'auto\n' > "$OSRC_MODE_FILE"; export OSRC_LIMIT_HOP_AUTO=1
fresh; tick; wait_launch 1
[ "$(launches)" = 1 ] && ok "first sighting: one fresh session" || no "first sighting launches=$(launches)"
for _ in 1 2 3 4 5 6 7; do expire; tick; done; sleep 2
[ "$(launches)" = 1 ] && ok "7 lapsed parks of the same stop: still one fresh session" || no "same stop launched $(launches) sessions"
case "$SV_D" in *"handoff held"*) ok "re-park keeps the handoff" ;; *) no "re-park SV_D: $SV_D" ;; esac
down_ok() { _lane_down_active "$(_osrc_limit_tok cx)"; }
down_ok && ok "the lane is still parked after each lapse" || no "lane not re-parked"

echo "=== H5a: hop first -> the watcher never types continue into the stopped agent ==="
watcher
[ "$(continues)" = 0 ] && ok "the hop owns the stop: no continue into the old session" || no "watcher continued a stop the hop already moved ($(continues))"
watcher
[ "$(continues)" = 0 ] && ok "and not on a later tick either" || no "later tick continued"

echo "=== H5b: watcher first -> a later re-park in auto mode launches no second agent ==="
printf 'manual\n' > "$OSRC_MODE_FILE"; fresh; tick; sleep 1
[ "$(launches)" = 0 ] && ok "manual mode: offered, nothing launched" || no "manual launched"
watcher
[ "$(continues)" = 1 ] && ok "watcher sends its one continue after the reset" || no "watcher continues=$(continues) [$(cat "$LOGF")]"
printf 'auto\n' > "$OSRC_MODE_FILE"; expire; tick; sleep 2
[ "$(launches)" = 0 ] && ok "auto re-park after the continue: no fresh session in the same worktree" || no "hop launched $(launches) beside the continued agent"
case "$SV_D" in *"watcher"*) ok "the detail names the watcher as the owner" ;; *) no "SV_D: $SV_D" ;; esac
watcher
[ "$(continues)" = 2 ] && ok "the watcher still owns it: a later reset gets its continue" || no "owner watcher locked out of its own stop ($(continues))"

echo "=== a different banner does not prove the replacement exited ==="
printf 'auto\n' > "$OSRC_MODE_FILE"; fresh; tick; wait_launch 1
SV_D=""; _osrc_limit_session s-cx devin "$(cat "$FX/dv-limit-plan.ansi")" owner-1   # another banner, its own key
[ "$(launches)" = 1 ] && [ "$LP_ACT" = none ] && ok "unknown launch stays closed" || no "new stop launches=$(launches) SV_D=$SV_D"

echo "---"; echo "limit-hop-owner: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
