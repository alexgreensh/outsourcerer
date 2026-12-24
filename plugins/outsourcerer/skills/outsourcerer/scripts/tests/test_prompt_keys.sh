#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# No typed key, and above all no Enter, may reach an open approval menu: the retry Enter of a send,
# `session control exit`, `session model`, the watcher's wake and the reviewer message. A fake tmux
# replays real captures (fixtures/screen) and the screen changes only when a key is sent.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FX="$HERE/fixtures/screen"
TMP="$(mktemp -d "${TMPDIR%/}/.test-pkeys.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "PASS: $1"; }
bad(){ fail=$((fail+1)); echo "FAIL: $1"; }
export HOME="$TMP/fakehome" OSRC_HOME="$TMP/state"; mkdir -p "$HOME" "$OSRC_HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
export OSRC_COMPOSER_CLEAR_SLEEP=0 OSRC_CONTROL_VERIFY_POLLS=2 OSRC_CC_PICKER_WAIT=0 OSRC_CC_PICKER_NAV_WAIT=0 OSRC_CC_VERIFY_TRIES=1 OSRC_SEND_VERIFY_SECS=4 OSRC_REVIEW_SEND_PAUSE=0
KEYS="$TMP/keys"; CUR="$TMP/cur"
keys() { tr '\n' '|' < "$KEYS"; }
entered() { grep -q ' Enter$' "$KEYS"; }
show() { cp "$FX/$1.ansi" "$CUR"; }

# fake_pane <start> [on typed text] [on Enter]: fixture names; C-u clears the text under the menu
fake_pane() {
  show "$1"; ON_TEXT="${2:-}"; ON_ENTER="${3:-}"; : > "$KEYS"
  tmux() {
    case "$1" in
      capture-pane) cat "$CUR" ;;
      send-keys) printf '%s\n' "$*" >> "$KEYS"
        case "$*" in
          *" -l -- "*) [ -z "$ON_TEXT" ] || show "$ON_TEXT" ;;
          *" Enter") [ -z "$ON_ENTER" ] || show "$ON_ENTER" ;;
          *" C-u") cmp -s "$CUR" "$FX/cc-menu-composer-unsent.ansi" && show cc-menu-composer-cleared ;;
        esac; return 0 ;;
      *) return 0 ;;
    esac
  }
}
PROV=cc
_managed_endpoint_live() { return 0; }; _obligation_admit() { return 0; }; _obligation_append() { return 0; }
_obligation_guard_begin() { :; }; _obligation_guard_end() { :; }; _obligation_delivery_unknown() { :; }
_endpoint_mutation_lock() { LOCKED=1; }; _endpoint_mutation_unlock() { LOCKED=0; }
_osrc_screen_engine_of() { printf '%s' "$PROV"; }; _managed_provider() { printf '%s' "$PROV"; }
_state_jsonl_read() { :; }; sleep() { :; }
unset OSRC_EXTERNAL_RECEIPT_PROBE OSRC_EXTERNAL_COMPOSER_PROBE
LOCKED=0

echo "=== the retry Enter of a send ==="
# The first Enter is swallowed and a permission menu opens over the text.
fake_pane cc-idle-after-work cc-composer-typed-unsent cc-menu-composer-unsent
_managed_session_send lane-r "please also report the date"; rc=$?
[ "$rc" = 1 ] && [ "$(grep -c ' Enter$' "$KEYS")" = 1 ] && ok "a menu over the unsent text gets no second Enter" || bad "retry: rc=$rc keys=[$(keys)]"
[ "$OSRC_SEND_MODAL" = 1 ] && [ "$OSRC_SEND_QUEUED" = 1 ] && [ "$(osrc_sendq_count lane-r)" = 1 ] && cmp -s "$CUR" "$FX/cc-menu-composer-cleared.ansi" && [ "$LOCKED" = 0 ] \
  && ok "the text is cleared from under the menu and queued once, lock released" || bad "not cleared and queued: q=$(osrc_sendq_count lane-r) keys=[$(keys)] ev=$OSRC_SEND_EVIDENCE"
# Plain unsent text with no menu still gets its one retry.
fake_pane cc-composer-typed-unsent
_osrc_send_verify_screen p cc "whatever" idle 0 1; rc=$?
[ "$rc" = 1 ] && [ "$(grep -c ' Enter$' "$KEYS")" = 1 ] && ok "unsent text with no menu still gets one retry Enter" || bad "retry lost: rc=$rc keys=[$(keys)]"

echo "=== session control exit ==="
for spec in cc:cc-permission-bash-rm cc:cc-menu-v2345 cc:cc-menu-composer-unsent cc:cc-askuserquestion devin:dv-approval codex:cx-approval; do
  PROV="${spec%%:*}"; fake_pane "${spec#*:}"
  _session_control_exit p "$PROV" > "$TMP/out" 2>&1; rc=$?
  [ "$rc" != 0 ] && [ ! -s "$KEYS" ] && [ "$LOCKED" = 0 ] && grep -q 'session answer' "$TMP/out" && ok "exit into $spec: no key at all, says to answer first" || bad "exit into $spec: rc=$rc keys=[$(keys)]"
done
PROV=cc; fake_pane cc-idle-after-work cc-menu-composer-unsent
_session_control_exit p cc > "$TMP/out" 2>&1; rc=$?
[ "$rc" != 0 ] && ! entered && cmp -s "$CUR" "$FX/cc-menu-composer-cleared.ansi" && [ "$LOCKED" = 0 ] && ok "a menu that opens over /exit: no Enter, text cleared" || bad "exit race: rc=$rc keys=[$(keys)]"
fake_pane cc-prose-question; _session_control_exit p cc >/dev/null 2>&1
grep -q -- '-l -- /exit' "$KEYS" && entered && ok "a question in prose does not block exit" || bad "prose question blocked exit: [$(keys)]"
( tmux() { case "$1" in capture-pane) return 1 ;; send-keys) printf '%s\n' "$*" >> "$KEYS" ;; esac; }; : > "$KEYS"; _session_control_exit p cc >/dev/null 2>&1 ); rc=$?
[ "$rc" != 0 ] && [ ! -s "$KEYS" ] && ok "an unreadable pane gets no keys" || bad "unreadable pane: rc=$rc keys=[$(keys)]"

echo "=== session model ==="
for spec in cc:cc-permission-bash-rm cc:cc-menu-composer-unsent devin:dv-approval devin:dv-approval-modal; do
  PROV="${spec%%:*}"; PROVIDER="$PROV"; fake_pane "${spec#*:}"
  _managed_session_model p opus > "$TMP/out" 2>&1; rc=$?
  [ "$rc" != 0 ] && [ ! -s "$KEYS" ] && [ "$LOCKED" = 0 ] && ok "model into $spec: no key at all" || bad "model into $spec: rc=$rc keys=[$(keys)]"
done
PROV=cc; PROVIDER=cc; fake_pane cc-idle-after-work cc-menu-composer-unsent
_managed_session_model p opus > "$TMP/out" 2>&1; rc=$?
[ "$rc" != 0 ] && ! entered && [ "$LOCKED" = 0 ] && ok "a menu that opens over /model: no Enter" || bad "model race: rc=$rc keys=[$(keys)]"
fake_pane cc-idle-after-work "" cc-permission-bash-rm
_managed_session_model p opus > "$TMP/out" 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(tail -1 "$KEYS")" = "send-keys -t p Enter" ] && ok "a permission prompt instead of the picker gets nothing more" || bad "prompt after /model: rc=$rc keys=[$(keys)]"
PROV=devin; PROVIDER=devin
for f in dv-approval dv-approval-modal; do
  fake_pane dv-idle "$f"; _managed_session_model p glm > "$TMP/out" 2>&1; rc=$?
  [ "$rc" != 0 ] && ! entered && ok "devin: $f opening while the filter is typed gets no Enter" || bad "devin $f race: rc=$rc keys=[$(keys)]"
  fake_pane dv-idle "$f"; _session_model_restore_devin p glm > "$TMP/out" 2>&1; rc=$?
  [ "$rc" != 0 ] && ! entered && ok "devin restore: $f opening mid-way gets no Enter" || bad "devin restore $f: rc=$rc keys=[$(keys)]"
done
fake_pane dv-idle; ( _osrc_dv_model_verify() { return 0; }; _managed_session_model p glm ) >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && entered && ok "devin: an idle session still switches" || bad "devin idle switch: rc=$rc keys=[$(keys)]"

echo "=== the watcher's wake ==="
PROV=cc; W="$TMP/w"; mkdir -p "$W"; echo '%7' > "$W/pane"; echo '[outsourcerer] watcher: 1 event(s)' > "$W/msg"; echo '{}' > "$W/wake"
fake_pane cc-idle-after-work cc-menu-composer-unsent
_ws_send tmux s1 "$W" "$W/wake"; rc=$?
[ "$rc" != 0 ] && ! entered && cmp -s "$CUR" "$FX/cc-menu-composer-cleared.ansi" && [ "$LOCKED" = 0 ] && ok "a menu that opens over the wake: no Enter, text cleared" || bad "wake race: rc=$rc keys=[$(keys)]"
fake_pane cc-idle-after-work cc-composer-typed-unsent cc-menu-composer-unsent
_ws_send tmux s1 "$W" "$W/wake"; rc=$?
[ "$rc" != 0 ] && [ "$(grep -c ' Enter$' "$KEYS")" = 1 ] && cmp -s "$CUR" "$FX/cc-menu-composer-cleared.ansi" && ok "a menu after the first Enter: no retry, text cleared" || bad "wake retry: rc=$rc keys=[$(keys)]"
# A greyed-out suggestion in the composer is not the user's typing. tmux gives colours only with -e.
rule="$(printf '%0.s─' $(seq 1 60))"; esc="$(printf '\033')"
printf '⏺ All done.\n%s\n❯ %s[2mrun the tests again%s[0m\n%s\n  Haiku | hi\n' "$rule" "$esc" "$esc" "$rule" > "$TMP/dim"
placeholder_pane() {
  : > "$KEYS"
  tmux() { case "$1" in
    capture-pane) case " $* " in *" -e "*) cat "$TMP/dim" ;; *) _managed_strip_ansi < "$TMP/dim" ;; esac ;;
    send-keys) printf '%s\n' "$*" >> "$KEYS" ;; esac; }
}
placeholder_pane; _ws_send tmux s1 "$W" "$W/wake" >/dev/null 2>&1
grep -q -- '-l -- \[outsourcerer\]' "$KEYS" && ok "a greyed-out placeholder does not block the wake" || bad "placeholder blocked the wake: [$(keys)]"
fake_pane cc-composer-typed-unsent; _ws_send tmux s1 "$W" "$W/wake" >/dev/null 2>&1
[ ! -s "$KEYS" ] && ok "the user's own unsent text still blocks the wake" || bad "typed over the user: [$(keys)]"

echo "=== the reviewer message to a plain pane ==="
_managed_endpoint_live() { return 1; }
fake_pane cc-permission-bash-rm; _osrc_review_send rv "look again"; rc=$?
[ "$rc" != 0 ] && [ ! -s "$KEYS" ] && ok "review message into a menu: no key at all" || bad "review into menu: rc=$rc keys=[$(keys)]"
fake_pane cc-idle-after-work cc-menu-composer-unsent; _osrc_review_send rv "look again"; rc=$?
[ "$rc" != 0 ] && ! entered && ok "review message: a menu that opens while typing gets no Enter" || bad "review race: rc=$rc keys=[$(keys)]"

echo "=== a reply to a claimed external session ==="
_external_send_enabled() { return 0; }; _external_claim_read() { printf '{"endpoint":"tmux:ex","pid":"1","pid_start":"s","generation":"1"}'; }
_external_claim_authorized() { return 0; }; _session_send_effort_guard() { return 0; }; _obligation_latest_state() { :; }
_external_composer_state() { echo empty; }; _claimed_endpoint_live() { return 0; }; _external_receipt_verify() { echo r; }; _external_receipt_valid() { return 0; }
fake_pane cc-idle-after-work cc-menu-composer-unsent; _external_reply ex "go on" >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && grep -q -- '-l -- go on' "$KEYS" && ! entered && [ "$LOCKED" = 0 ] && ok "external reply: a menu that opens while typing gets no Enter" || bad "external race: rc=$rc keys=[$(keys)]"
fake_pane cc-idle-after-work; _external_reply ex "go on" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && entered && ok "external reply: no menu, delivered" || bad "external reply: rc=$rc keys=[$(keys)]"

echo "----"
echo "prompt-keys: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
