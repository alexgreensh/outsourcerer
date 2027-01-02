#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# The D21 send queue (lib/composer_menu.sh) under concurrency. Torture-room findings:
#   puts in the same second shared one name and one .tmp, so messages vanished;
#   supervise and `session send` both flushed the same file, so it was typed twice;
#   a flush whose send met a menu re-queued the message on top of the copy it kept.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FX="$HERE/fixtures/screen"
TMP="$(mktemp -d "${TMPDIR%/}/.test-sendq.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "PASS: $1"; }
bad(){ fail=$((fail+1)); echo "FAIL: $1"; }
export HOME="$TMP/fakehome" OSRC_HOME="$TMP/state"; mkdir -p "$HOME" "$OSRC_HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
type osrc_sendq_put >/dev/null 2>&1 || { echo "FAIL: lib/composer_menu.sh not loaded"; exit 1; }
export OSRC_COMPOSER_CLEAR_SLEEP=0 OSRC_MENU_SETTLE_POLLS=0 OSRC_MENU_CLOSE_POLLS=2

# Stop the old infinite loop on its second attempt.
( ln() { [ ! -e "$TMP/link-failed" ] || exit 77; : > "$TMP/link-failed"; return 1; }
  osrc_sendq_put unavailable message ); rc=$?
[ "$rc" = 1 ] && [ -f "$TMP/link-failed" ] && [ -z "$(ls -A "$OSRC_HOME/sendq/unavailable")" ] \
  && ok "a failed link returns without a message" || bad "queue retried a permanent link failure: $rc"

# ---- 1. parallel puts: every message is kept ------------------------------------------------------
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do osrc_sendq_put lane-p "msg $i" 2>/dev/null & done; wait
n="$(osrc_sendq_count lane-p)"; got="$(cat "$OSRC_HOME"/sendq/lane-p/*.msg 2>/dev/null | tr -d '\n' | grep -o 'msg [0-9]*' | sort -u | wc -l | tr -d ' ')"
[ "$n" = 12 ] && [ "$got" = 12 ] && ok "12 parallel puts keep 12 distinct messages" || bad "parallel puts: $n files, $got distinct messages"
[ -z "$(ls -A "$OSRC_HOME/sendq/lane-p" | grep -v '\.msg$')" ] && ok "no temp files left behind by puts" || bad "leftovers: $(ls -A "$OSRC_HOME/sendq/lane-p" | grep -v '\.msg$' | tr '\n' ' ')"

# ---- 2. two flushers at once: each message is typed exactly once --------------------------------
rm -rf "$OSRC_HOME/sendq"; osrc_sendq_put lane-q "only once A"; osrc_sendq_put lane-q "only once B"; : > "$TMP/typed"
flusher() { _managed_session_send() { sleep 0.3; printf '%s\n' "$2" >> "$TMP/typed"; return 0; }; osrc_sendq_flush lane-q 2>/dev/null; }
( flusher ) & ( flusher ) & wait
a="$(grep -c 'only once A' "$TMP/typed")"; b="$(grep -c 'only once B' "$TMP/typed")"
[ "$a" = 1 ] && [ "$b" = 1 ] && [ "$(osrc_sendq_count lane-q)" = 0 ] && ok "two concurrent flushes type each queued message once" || bad "concurrent flush typed A x$a, B x$b"

# ---- 3. a flush that meets a menu again keeps ONE copy, in its place --------------------------------
rm -rf "$OSRC_HOME/sendq"; osrc_sendq_put lane-r "please rebase"
( _managed_endpoint_live() { return 0; }; _obligation_admit() { return 0; }; _obligation_append() { return 0; }
  _obligation_guard_begin() { :; }; _obligation_guard_end() { :; }; _obligation_delivery_unknown() { :; }
  _endpoint_mutation_lock() { return 0; }; _endpoint_mutation_unlock() { return 0; }
  _osrc_screen_engine_of() { printf cc; }; _managed_provider() { printf cc; }; _state_jsonl_read() { :; }
  _managed_composer_state() { printf empty; }; _tmux_reset_input() { :; }
  CAP="$FX/cc-idle-after-work.ansi"
  tmux() { case "$1" in capture-pane) cat "$CAP" ;;
    send-keys) case "$*" in *" -l -- "*) CAP="$FX/cc-menu-composer-unsent.ansi" ;; *" C-u") CAP="$FX/cc-menu-composer-cleared.ansi" ;; esac ;;
    *) return 0 ;; esac; }
  osrc_sendq_flush lane-r ) >/dev/null 2>&1; rc=$?
n="$(osrc_sendq_count lane-r)"
[ "$rc" != 0 ] && [ "$n" = 1 ] && [ "$(cat "$OSRC_HOME"/sendq/lane-r/*.msg)" = "please rebase" ] \
  && ok "flush interrupted by a menu leaves exactly one queued copy" || bad "flush into a new menu: rc=$rc queued=$n"

# A legacy claim has no Enter boundary. Its payload needs a decision.
rm -rf "$OSRC_HOME/sendq"; osrc_sendq_put lane-s "survive a crash"
f="$(ls "$OSRC_HOME"/sendq/lane-s/*.msg)"; sleep 60 & dead=$!
mv "$f" "$f.sending.$dead"
kill -9 "$dead" || exit 1
wait "$dead" 2>/dev/null
( _osrc_screen_capture() { echo screen; }
  _osrc_screen_analyze_text() { OSRC_SCR_STATE="$menu"; OSRC_SCR_COMPOSER="survive a crash"; }
  tmux() { menu=approval; }
  menu=menu-unsent
  _osrc_composer_unblock_locked lane-s cc ) && ! ls "$OSRC_HOME/sendq/lane-s/"*.msg >/dev/null 2>&1 \
  && ok "answering a menu preserves the claimed draft without adding a copy" || bad "answer duplicated the interrupted send"
( _managed_session_send() { printf '%s\n' "$2" > "$TMP/typed4"; return 0; }; osrc_sendq_flush lane-s ) 2>/dev/null
[ ! -e "$TMP/typed4" ] && [ "$(cat "$OSRC_HOME"/sendq/lane-s/.review-*/uncertain)" = "survive a crash" ] \
  && ok "legacy claim preserved without replay" || bad "legacy claim replayed or lost"

echo "----"; echo "sendq-races: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
