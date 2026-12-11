#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# D21: text typed while an approval menu is open lands in a composer drawn UNDER the menu; the footer
# turns into "Send or clear your message to answer" and every answer key is appended to the text.
# Fixtures cc-menu-*.ansi are REAL captures (tmux capture-pane -e -p) from Claude Code 2.1.345 (Haiku),
# taken 2026-12-11 in a throwaway pane: the open menu, text typed into it, "1" pressed after it, a
# wrapped two-row draft, the draft after one C-u (first row left), and the menu after the clear.
# Paths scrubbed. Fake tmux below replays them; the screen changes only when a key is sent.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FX="$HERE/fixtures/screen"
TMP="$(mktemp -d "${TMPDIR%/}/.test-cmenu.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "PASS: $1"; }
bad(){ fail=$((fail+1)); echo "FAIL: $1"; }
export HOME="$TMP/fakehome" OSRC_HOME="$TMP/state"; mkdir -p "$HOME" "$OSRC_HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
type _osrc_composer_unblock_locked >/dev/null 2>&1 || { echo "FAIL: lib/composer_menu.sh not loaded"; exit 1; }
export OSRC_COMPOSER_CLEAR_SLEEP=0 OSRC_MENU_SETTLE_POLLS=0 OSRC_MENU_CLOSE_POLLS=2

st() { _osrc_screen_analyze_text cc < "$FX/$1.ansi"; printf '%s' "$OSRC_SCR_STATE"; }

# ---- 2. screen state: its own state, menu parsed, composer text kept --------------------------------
for f in cc-menu-composer-unsent cc-menu-composer-unsent-keyed cc-menu-composer-unsent-wrapped cc-menu-composer-partial-clear; do
  s="$(st "$f")"; _osrc_screen_analyze_text cc < "$FX/$f.ansi"
  [ "$s" = menu-unsent ] && [ "$OSRC_SCR_KIND" = shell ] && [ "$OSRC_SCR_CMD" = "curl -sI https://example.com | head -1" ] && [ -n "$OSRC_SCR_COMPOSER" ] \
    && case "$OSRC_SCR_EVIDENCE" in *"Send or clear your message to answer"*"clear the composer, then answer"*) true ;; *) false ;; esac \
    && ok "$f -> menu-unsent [shell] with the command and the unsent text" || bad "$f -> $s [$OSRC_SCR_KIND] cmd=$OSRC_SCR_CMD ev=$OSRC_SCR_EVIDENCE"
done
_osrc_screen_analyze_text cc < "$FX/cc-menu-composer-unsent-keyed.ansi"
[ "$OSRC_SCR_COMPOSER" = "please also report the date1" ] && ok "the appended answer key shows in the composer text (the live symptom)" || bad "keyed composer text: [$OSRC_SCR_COMPOSER]"
# the 2.1.345 footer is lower case: the open menu is read by the Claude reader (kind + command), not the generic fallback
for f in cc-menu-v2345 cc-menu-composer-cleared; do
  _osrc_screen_analyze_text cc < "$FX/$f.ansi"
  [ "$OSRC_SCR_STATE" = approval ] && [ "$OSRC_SCR_KIND" = shell ] && [ "$OSRC_SCR_SEL" = "1. Yes" ] && [ "$OSRC_SCR_GENERIC" = 0 ] \
    && ok "$f -> approval [shell], row 1 selected, Claude reader" || bad "$f -> $OSRC_SCR_STATE [$OSRC_SCR_KIND] sel=$OSRC_SCR_SEL generic=$OSRC_SCR_GENERIC"
done
# the same under LC_ALL=C
s="$(LC_ALL=C st cc-menu-composer-unsent)"; [ "$s" = menu-unsent ] && ok "LC_ALL=C -> menu-unsent" || bad "LC_ALL=C -> $s"
# an ordinary unsent composer (no menu) is still plain composer
[ "$(st cc-composer-typed-unsent)" = composer ] && ok "unsent text with no menu stays composer" || bad "cc-composer-typed-unsent changed state"
# legacy JSON face: waiting-approval, never idle
j="$(_pane_state_classify cc < "$FX/cc-menu-composer-unsent.ansi")"
case "$j" in *'"state":"waiting-approval"'*) ok "legacy classifier -> waiting-approval" ;; *) bad "legacy classifier: $j" ;; esac

# fake pane: CAP is the current screen; each C-u moves along the real sequence
fake_pane() { # <start fixture>
  CAP="$FX/$1.ansi"; : > "$TMP/keys"
  tmux() {
    case "$1" in
      capture-pane) cat "$CAP" ;;
      has-session|display-message|display) return 0 ;;
      send-keys) printf '%s\n' "$*" >> "$TMP/keys"
        case "$*" in
          *" C-u") case "$CAP" in *unsent-wrapped*) CAP="$FX/cc-menu-composer-partial-clear.ansi" ;; *unsent*|*partial-clear*) CAP="$FX/cc-menu-composer-cleared.ansi" ;; esac ;;
          *" Enter"|*" -l -- 1") case "$CAP" in *cleared*|*v2345*) CAP="$FX/cc-idle-after-work.ansi" ;; esac ;;
        esac ;;
      *) return 0 ;;
    esac
  }
}
stub_gates() {
  _managed_endpoint_live() { return 0; }; _obligation_admit() { return 0; }; _obligation_append() { return 0; }
  _obligation_guard_begin() { :; }; _obligation_guard_end() { :; }; _obligation_delivery_unknown() { :; }
  _endpoint_mutation_lock() { return 0; }; _endpoint_mutation_unlock() { return 0; }
  _osrc_screen_engine_of() { printf cc; }; _managed_provider() { printf cc; }; _state_jsonl_read() { :; }
  unset OSRC_EXTERNAL_RECEIPT_PROBE OSRC_EXTERNAL_COMPOSER_PROBE
}

# ---- 1. send refuses to type while the menu is blocked: zero keys, message queued ---------------------
for f in cc-menu-composer-unsent cc-menu-v2345; do
  rm -rf "$OSRC_HOME/sendq"
  ( SESSION_NAME="lane-a"; stub_gates; fake_pane "$f"
    session send "please run the tests next" ) > "$TMP/out" 2>&1; rc=$?
  if [ "$rc" != 0 ] && [ ! -s "$TMP/keys" ] && grep -q 'menu open, message queued' "$TMP/out" && grep -q 'NEXT OUTSOURCERER_TMUX=lane-a .* session answer' "$TMP/out" \
     && [ "$(osrc_sendq_count lane-a)" = 1 ] && grep -qx 'please run the tests next' "$OSRC_HOME"/sendq/lane-a/*.msg; then
    ok "$f: session send typed nothing, said 'menu open, message queued', kept the message"
  else bad "$f: send rc=$rc keys=[$(tr '\n' '|' < "$TMP/keys")] q=$(osrc_sendq_count lane-a) out=$(tail -3 "$TMP/out" | tr '\n' '|')"; fi
done
# a menu that opens WHILE typing: the text sits under it; Enter is never pressed (it would approve)
rm -rf "$OSRC_HOME/sendq"
( stub_gates; _managed_composer_state() { printf empty; }; _tmux_reset_input() { :; }
  CAP="$FX/cc-idle-after-work.ansi"; : > "$TMP/keys"
  tmux() { case "$1" in capture-pane) cat "$CAP" ;;
    send-keys) printf '%s\n' "$*" >> "$TMP/keys"
      case "$*" in *" -l -- "*) CAP="$FX/cc-menu-composer-unsent.ansi" ;; *" C-u") CAP="$FX/cc-menu-composer-cleared.ansi" ;; esac ;;
    *) return 0 ;; esac; }
  _managed_session_send lane-b "please also report the date"; rc=$?
  [ "$rc" = 1 ] && [ "$OSRC_SEND_MODAL" = 1 ] && [ "$OSRC_SEND_QUEUED" = 1 ] && ! grep -q ' Enter$' "$TMP/keys" && grep -q ' C-u$' "$TMP/keys" \
    && case "$OSRC_SEND_EVIDENCE" in *"Enter NOT pressed"*"message queued"*) true ;; *) false ;; esac ) \
  && [ "$(osrc_sendq_count lane-b)" = 1 ] && ok "menu opened while typing: no Enter, composer cleared, message queued" \
  || bad "menu opened while typing: keys=[$(tr '\n' '|' < "$TMP/keys")] q=$(osrc_sendq_count lane-b)"
# the queue is delivered once the menu has closed, oldest first, and emptied
rm -rf "$OSRC_HOME/sendq"; osrc_sendq_put lane-c "first queued"; sleep 1; osrc_sendq_put lane-c "second queued"
( stub_gates; _managed_session_send() { printf '%s\n' "$2" >> "$TMP/delivered"; return 0; }; : > "$TMP/delivered"
  osrc_sendq_flush lane-c ) 2>/dev/null
[ "$(tr '\n' '|' < "$TMP/delivered")" = "first queued|second queued|" ] && [ "$(osrc_sendq_count lane-c)" = 0 ] && ok "queued messages delivered in order after the menu closes" || bad "flush order/emptying: $(tr '\n' '|' < "$TMP/delivered") left=$(osrc_sendq_count lane-c)"
# still blocked: nothing is dropped, order kept
osrc_sendq_put lane-d "keep me"
( stub_gates; _managed_session_send() { OSRC_SEND_EVIDENCE="modal open"; return 1; }; osrc_sendq_flush lane-d ) 2>/dev/null; rc=$?
[ "$rc" != 0 ] && [ "$(osrc_sendq_count lane-d)" = 1 ] && ok "a flush into a still-open menu keeps the message queued (rc!=0)" || bad "flush into a menu: rc=$rc left=$(osrc_sendq_count lane-d)"

# ---- 3. answering clears the composer first, then verifies the menu closed ---------------------------
rm -rf "$OSRC_HOME/sendq"
( stub_gates; fake_pane cc-menu-composer-unsent-wrapped; osrc_keys_sent() { :; }; osrc_keys_landed() { :; }
  _managed_menu_answer lane-e 1 ) > "$TMP/out" 2>&1; rc=$?
nc="$(grep -c ' C-u$' "$TMP/keys")"
first_answer="$(grep -n -v ' C-u$' "$TMP/keys" | head -1 | cut -d: -f1)"; last_cu="$(grep -n ' C-u$' "$TMP/keys" | tail -1 | cut -d: -f1)"
if [ "$rc" = 0 ] && [ "$nc" = 2 ] && [ "${first_answer:-0}" -gt "${last_cu:-99}" ] && [ "$(osrc_sendq_count lane-e)" = 1 ]; then
  ok "session answer on a blocked menu: 2x C-u (wrapped draft) BEFORE the answer key, draft queued, menu verified closed"
else bad "blocked answer: rc=$rc keys=[$(tr '\n' '|' < "$TMP/keys")] q=$(osrc_sendq_count lane-e) out=$(tr '\n' '|' < "$TMP/out")"; fi
# a composer that will not clear: nothing answered, rc != 0, says so, no duplicate left queued
rm -rf "$OSRC_HOME/sendq"
( stub_gates; CAP="$FX/cc-menu-composer-unsent.ansi"; : > "$TMP/keys"
  tmux() { case "$1" in capture-pane) cat "$CAP" ;; send-keys) printf '%s\n' "$*" >> "$TMP/keys" ;; *) return 0 ;; esac; }
  OSRC_COMPOSER_CLEAR_TRIES=3 _managed_menu_answer lane-f 1 ) > "$TMP/out" 2>&1; rc=$?
if [ "$rc" != 0 ] && [ "$(grep -c ' C-u$' "$TMP/keys")" = 3 ] && ! grep -qv ' C-u$' "$TMP/keys" && grep -q 'would not clear' "$TMP/out" && [ "$(osrc_sendq_count lane-f)" = 0 ]; then
  ok "composer that will not clear: no answer key, rc!=0, reason printed, no duplicate queued"
else bad "stuck composer: rc=$rc keys=[$(tr '\n' '|' < "$TMP/keys")] q=$(osrc_sendq_count lane-f) out=$(tr '\n' '|' < "$TMP/out")"; fi
# answer pressed but the menu stays (keys appended again): rc != 0, never silent success
( stub_gates; CAP="$FX/cc-menu-v2345.ansi"; : > "$TMP/keys"; osrc_keys_sent() { :; }; osrc_keys_landed() { :; }; osrc_not_landed_emit() { :; }
  tmux() { case "$1" in capture-pane) cat "$CAP" ;; send-keys) printf '%s\n' "$*" >> "$TMP/keys"; case "$*" in *" Enter") CAP="$FX/cc-menu-composer-unsent-keyed.ansi" ;; esac ;; *) return 0 ;; esac; }
  _managed_menu_answer lane-g 1 ) > "$TMP/out" 2>&1; rc=$?
[ "$rc" != 0 ] && ok "an answer after which the menu is still blocked returns rc!=0" || bad "menu still blocked after answer reported success: keys=[$(tr '\n' '|' < "$TMP/keys")]"
# `session answer` with no selector: clears, then lists the real options
rm -rf "$OSRC_HOME/sendq"
r="$( stub_gates; fake_pane cc-menu-composer-unsent; _osrc_menu_detect_for_answer lane-h 2>/dev/null )"
case "$r" in "MENU select"*"SEL 1 Yes"*"OPT 4 No"*) ok "session answer (no selector) clears the composer and lists the menu" ;; *) bad "detect-for-answer: $(printf '%s' "$r" | tr '\n' '|')" ;; esac
# the detector never says "none" for a blocked menu (send must not type into it)
blocked_head() { _managed_provider() { printf cc; }; fake_pane cc-menu-composer-unsent; _managed_menu_detect p | head -1; }
r="$(blocked_head)"
[ "$r" = "MENU blocked" ] && ok "menu detect on a blocked menu -> MENU blocked" || bad "menu detect -> $r"

# ---- approver (policy safe) clears first and then decides; supervise names the state ------------------
grep -q 'menu-unsent' "$HERE/../lib/approver.sh" && grep -q '_osrc_composer_unblock_locked' "$HERE/../lib/approver.sh" && ok "approver unblocks a menu-unsent pane before deciding" || bad "approver does not handle menu-unsent"
( stub_gates; fake_pane cc-menu-composer-unsent; _osrc_approver_policy_get() { printf safe; }
  _osrc_approver_root() { printf '%s' "$TMP"; }; _osrc_approver_classify() { printf 'hold test-rule'; }; _osrc_approver_log() { return 0; }
  osrc_approver_tick lane-i lane-i ) > "$TMP/out" 2>&1; rc=$?
[ "$rc" = 2 ] && grep -q ' C-u$' "$TMP/keys" && grep -q '^EVENT approval lane-i' "$TMP/out" && ok "approver: cleared the composer, then held the (now answerable) prompt" || bad "approver tick: rc=$rc keys=[$(tr '\n' '|' < "$TMP/keys")] out=$(tr '\n' '|' < "$TMP/out")"
out="$( _osrc_screen_capture() { cat "$FX/cc-menu-composer-unsent.ansi"; }; _osrc_screen_engine_of() { printf cc; }; _sv_target_screen lane-j )"
[ "${out%%$'\n'*}" = menu-unsent ] && ok "supervise screen -> menu-unsent (not idle, not 'approval still held')" || bad "supervise screen: $out"
# the real observe + emit path logs the event with its reason and the exact NEXT
( have() { command -v "$1" >/dev/null 2>&1 || [ "$1" = tmux ]; }; tmux() { return 0; }
  _osrc_screen_capture() { cat "$FX/cc-menu-composer-unsent.ansi"; }; _osrc_screen_engine_of() { printf cc; }
  _sv_observe lane-j "$(date +%s)" supervise S; _sv_emit lane-j "$(date +%s)" supervise S ) >/dev/null 2>&1
row="$(jq -c 'select(.target=="lane-j")' "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null | tail -1)"
row_detail="$(printf '%s' "$row" | jq -r .detail)"; row_next="$(printf '%s' "$row" | jq -r .next)"
if [ "$(printf '%s' "$row" | jq -r .kind)" = composer-blocked ] \
   && grep -q 'Send or clear your message to answer.*clear the composer, then answer' <<<"$row_detail" \
   && grep -q '^OUTSOURCERER_TMUX=lane-j .* session answer .*clears the composer first' <<<"$row_next"; then
  ok "supervise logs EVENT composer-blocked: reason + NEXT (clear the composer, then answer)"
else bad "supervise event row: ${row:-none}"; fi

echo "----"; echo "composer-menu: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
