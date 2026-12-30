#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_plan_meters.sh -- 0.18.1 plan meters: devin/droid parsers, overlay, TUI reader, hub limits.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ENG="$S/outsourcerer.sh"
P="$S/lib/plan_probe.py"
OV="$S/lib/plan-overlay.jq"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

TEST_PID="$$"
TMUX_PREFIX="osrc-test-PM-${TEST_PID}"
TMUX_SOCK="${TMUX_PREFIX}-devin-${TEST_PID}"

T="$(mktemp -d "${TMPDIR%/}/.plan-meters.XXXXXX")" || { echo "FAIL: no scratch dir"; exit 1; }
TX="$(mktemp -d /tmp/osrc-test-PM.XXXXXX)" || { rm -rf "$T"; echo "FAIL: no tmux dir"; exit 1; }
cleanup() {
  if command -v tmux >/dev/null 2>&1; then
    TMUX='' TMUX_TMPDIR="$TX" tmux -L "$TMUX_SOCK" kill-server 2>/dev/null || true
  fi
  rm -rf "$T" "$TX"
}
[ -n "${KEEP:-}" ] && echo "T=$T TX=$TX" || trap cleanup EXIT

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

H="$T/home"
B="$T/bin"
FX="$T/fixtures"
mkdir -p "$H" "$B" "$FX" "$T/osrc"
export HOME="$H"
for t in jq python3 tmux; do
  p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -s "$p" "$B/$t"
done

NOW="$(date +%s)"

# ---- A. plan_probe.py devin-parse with optional 4th argument (/usage screen) -------------------
cat > "$FX/devin-models.txt" <<'EOF'
Available models (1 family)

SWE-2 (swe-2)
  swe-2-high   SWE-2 High  [262K context, Free]
EOF
cat > "$FX/devin-auth-noplan.txt" <<'EOF'
Logged in (via Devin).
EOF
cat > "$FX/devin-usage-full.txt" <<'EOF'
  Pro · 97% remaining (resets in 21h 3m)
  Daily   ■■■■  3% used · resets in 21h 3m
  Weekly  ■■■■  1% used · resets in 6d 21h
EOF
cat > "$FX/devin-usage-banner.txt" <<'EOF'
  Pro · 97% remaining (resets in 21h 3m)
EOF
: > "$FX/devin-usage-empty.txt"

OUT="$(python3 -I "$P" devin-parse "$FX/devin-models.txt" "$FX/devin-auth-noplan.txt" "$FX/devin-usage-full.txt" 2>&1)"
jq -e --argjson now "$NOW" \
  '.ok == true and .windows.devinday.used == 3 and .windows.devinwk.used == 1
   and (.windows.devinday.renews_at | type) == "number" and .windows.devinday.renews_at > $now
   and (.windows.devinwk.renews_at | type) == "number" and .windows.devinwk.renews_at > $now' \
  >/dev/null 2>&1 <<<"$OUT" \
  && ok "devin-parse: Daily/Weekly usage lines -> devinday=3, devinwk=1 with future renews_at" \
  || bad "devin-parse full usage: $OUT"

OUT="$(python3 -I "$P" devin-parse "$FX/devin-models.txt" "$FX/devin-auth-noplan.txt" "$FX/devin-usage-banner.txt" 2>&1)"
jq -e '.ok == true and .plan == "Pro" and .windows.devinday.used == 3' >/dev/null 2>&1 <<<"$OUT" \
  && ok "devin-parse: banner-only screen -> plan Pro and devinday used 3" \
  || bad "devin-parse banner-only: $OUT"

OUT="$(python3 -I "$P" devin-parse "$FX/devin-models.txt" "$FX/devin-auth-noplan.txt" "$FX/devin-usage-empty.txt" 2>&1)"
RC=$?
[ "$RC" -eq 0 ] && jq -e '.ok == true and (.windows | type) == "object" and (.windows | length) == 0' >/dev/null 2>&1 <<<"$OUT" \
  && ok "devin-parse: empty screen -> no windows, exits 0" \
  || bad "devin-parse empty (rc=$RC): $OUT"

# ---- B. plan_probe.py droid-parse with optional banner and settings.json -----------------------
DROID_DOC='{"generatedAt":"2026-11-16T08:07:16.830Z","ok":true,"results":[{"id":"auth.credentials","category":"auth","label":"Credential storage read","status":"pass","detail":"stored login session loaded"},{"id":"auth.tokenExpiry","category":"auth","label":"Access token expiry","status":"pass","detail":"access token valid until 2026-12-01T00:00:00.000Z"}]}'
printf 'Factory Droid\n  No plan yet — subscribe with /billing\n' > "$FX/droid-banner-noplan.txt"
: > "$FX/droid-banner-empty.txt"
printf '{}\n' > "$FX/droid-settings-empty.json"
printf '{"customModels":[{"model":"x"}]}\n' > "$FX/droid-settings-one.json"

OUT="$(python3 -I "$P" droid-parse "$FX/droid-banner-noplan.txt" "$FX/droid-settings-empty.json" <<<"$DROID_DOC" 2>&1)"
jq -e '.ok == true and .plan == "none" and .own_models == 0' >/dev/null 2>&1 <<<"$OUT" \
  && ok "droid-parse: No plan yet + empty settings -> plan none, own_models 0" \
  || bad "droid-parse noplan/0: $OUT"

OUT="$(python3 -I "$P" droid-parse "$FX/droid-banner-noplan.txt" "$FX/droid-settings-one.json" <<<"$DROID_DOC" 2>&1)"
jq -e '.ok == true and .plan == "none" and .own_models == 1' >/dev/null 2>&1 <<<"$OUT" \
  && ok "droid-parse: No plan yet + 1 customModel -> plan none, own_models 1" \
  || bad "droid-parse noplan/1: $OUT"

OUT="$(python3 -I "$P" droid-parse "$FX/droid-banner-empty.txt" "$FX/droid-settings-empty.json" <<<"$DROID_DOC" 2>&1)"
jq -e '.ok == true and .plan == ""' >/dev/null 2>&1 <<<"$OUT" \
  && ok "droid-parse: empty banner -> plan empty string" \
  || bad "droid-parse empty banner: $OUT"

# ---- C. Overlay (lib/plan-overlay.jq) ----------------------------------------------------------
_overlay() {
  jq -c --argjson p "$1" --argjson now "$NOW" --argjson lt 90 --argjson ct 50 --argjson stale 7200 --argjson ll 10 -f "$OV" <<<"$2"
}

DAY_RENEW=$(( NOW + 7200 ))
WK_RENEW=$(( NOW + 500000 ))
P_DEVIN="$(jq -cn --argjson now "$NOW" --argjson dr "$DAY_RENEW" --argjson wr "$WK_RENEW" \
  '{devin:{ok:true,plan:"Pro",checked:$now,windows:{devinday:{used:3,renews_at:$dr},devinwk:{used:1,renews_at:$wr}}}}')"
OUT="$(_overlay "$P_DEVIN" '[{"id":"devin","name":"Devin","state":"unknown","left":"not checked yet"}]')"
jq -e '.[0].id == "devin"
   and .[0].windows.devinday.label == "Today" and .[0].windows.devinday.left == 97
   and .[0].windows.devinwk.label == "Week" and .[0].windows.devinwk.left == 99' >/dev/null 2>&1 <<<"$OUT" \
  && ok "overlay: devin probe -> Today/Week labels with left = 100 - used" \
  || bad "overlay devin: $OUT"

P_DROID0="$(jq -cn --argjson now "$NOW" '{droid:{ok:true,plan:"none",own_models:0,checked:$now}}')"
OUT="$(_overlay "$P_DROID0" '[{"id":"droid","name":"Droid","state":"unknown","left":"not checked yet"}]')"
jq -e '.[0].state == "out" and .[0].left == "No plan" and ((.[0].short // "") | length) > 0' >/dev/null 2>&1 <<<"$OUT" \
  && ok "overlay: droid plan none + own_models 0 -> state out, left No plan, non-empty short" \
  || bad "overlay droid 0: $OUT"

P_DROID2="$(jq -cn --argjson now "$NOW" '{droid:{ok:true,plan:"none",own_models:2,checked:$now}}')"
OUT="$(_overlay "$P_DROID2" '[{"id":"droid","name":"Droid","state":"unknown","left":"not checked yet"}]')"
jq -e '.[0].state == "ok" and .[0].left == "Your own key" and .[0].billing == "metered"' >/dev/null 2>&1 <<<"$OUT" \
  && ok "overlay: droid plan none + own_models 2 -> state ok, Your own key, billing metered" \
  || bad "overlay droid 2: $OUT"

# ---- D. TUI reader _osrc_probe_tui_screen (lib/plan-probe-tui.sh) ------------------------------
if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not installed, _osrc_probe_tui_screen checks skipped"
else
  # Source plan-probe.sh (for _osrc_probe_dir) and plan-probe-tui.sh in this shell.
  export OSRC_HOME="$T/osrc"
  export TMUX_TMPDIR="$TX"
  export OSRC_PROBE_TMUX_PREFIX="$TMUX_PREFIX"
  . "$S/lib/atomic-claim.sh"; . "$S/lib/plan-probe.sh"
  die() { echo "$*" >&2; exit 1; }
  . "$S/lib/keycard.sh"; . "$S/lib/plan-probe-tui.sh"

  TUI_BIN_OK="$T/tui-ok"
  TUI_BIN_TO="$T/tui-to"
  mkdir -p "$TUI_BIN_OK" "$TUI_BIN_TO"

  cat > "$TUI_BIN_OK/devin" <<'EOF'
#!/bin/sh
printf 'Ask Devin anything...\n'
IFS= read -r line
line="${line%$(printf '\r')}"
if [ "$line" = "/usage" ]; then
  printf '  Daily   ■■■■  3%% used · resets in 21h 3m\n'
  printf '  Weekly  ■■■■  1%% used · resets in 6d 21h\n'
fi
sleep 30
EOF
  chmod +x "$TUI_BIN_OK/devin"

  cat > "$TUI_BIN_TO/devin" <<'EOF'
#!/bin/sh
printf 'Ask Devin anything...\n'
sleep 30
EOF
  chmod +x "$TUI_BIN_TO/devin"

  SCR="$(PATH="$TUI_BIN_OK:$B:/usr/bin:/bin" OSRC_PROBE_TUI_SECS=10 _osrc_probe_tui_screen devin 'Ask Devin' '/usage' 'Weekly[^%]*% used' devin)"
  RC=$?
  if [ "$RC" -eq 0 ] && grep -q '1% used' <<<"$SCR"; then
    ok "tui reader: captured screen contains '1% used' and returned 0"
  else
    bad "tui reader happy path (rc=$RC): $SCR"
  fi

  TO_SECS=3
  T0="$(date +%s)"
  SCR_TO="$(PATH="$TUI_BIN_TO:$B:/usr/bin:/bin" OSRC_PROBE_TUI_SECS="$TO_SECS" _osrc_probe_tui_screen devin 'Ask Devin' '/usage' 'Weekly[^%]*% used' devin)"
  RC_TO=$?
  T1="$(date +%s)"
  ELAPSED=$(( T1 - T0 ))
  if [ "$RC_TO" -eq 1 ] && [ "$ELAPSED" -le $(( TO_SECS + 5 )) ]; then
    ok "tui reader: timeout returned 1 in ${ELAPSED}s (<= $(( TO_SECS + 5 ))s)"
  else
    bad "tui reader timeout (rc=$RC_TO, elapsed=${ELAPSED}s, max=$(( TO_SECS + 5 ))s)"
  fi

  if TMUX='' TMUX_TMPDIR="$TX" tmux -L "$TMUX_SOCK" ls >/dev/null 2>&1; then
    bad "tui reader: tmux server $TMUX_SOCK still alive after tests"
  else
    ok "tui reader: no tmux server left behind ($TMUX_SOCK)"
  fi
fi

# ---- E. outsourcerer.sh hub limits with fresh OSRC_HOME ----------------------------------------
HUB_HOME="$(mktemp -d "${TMPDIR%/}/.plan-meters-hub.XXXXXX")" || { bad "hub limits: no temp dir"; HUB_HOME=""; }
if [ -n "$HUB_HOME" ]; then
  HUB_OUT="$(env -i HOME="$H" PATH="$B:/usr/bin:/bin" OSRC_HOME="$HUB_HOME" OSRC_PROBE=0 TERM=dumb bash "$ENG" hub limits 2>&1)"
  HUB_RC=$?
  rm -rf "$HUB_HOME"
  if [ "$HUB_RC" -eq 0 ] && jq -e 'type == "object" and (.generated_at | type) == "number" and (.limits | type) == "array"' >/dev/null 2>&1 <<<"$HUB_OUT"; then
    ok "hub limits: exits 0 and prints JSON object with numeric generated_at and array limits"
  else
    bad "hub limits (rc=$HUB_RC): $HUB_OUT"
  fi
fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
