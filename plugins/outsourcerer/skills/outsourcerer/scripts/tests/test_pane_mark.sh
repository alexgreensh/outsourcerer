#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_pane_mark.sh — after a Devin picker switch, the verifier reads the pane for the model the
# session now shows. It must see the switch's own reply, and never a footer an earlier switch left.
# Panes run on a private tmux server and print exactly what a test writes to their feed file:
#   * a scrolling pane whose history is already full (history-limit reached),
#   * a pane that repaints its frame in place (cursor up + erase line), cursor parked below it,
#   * a pane whose old footer is still on screen and whose redraw has not come yet.
# The picker helpers the verifier calls (catalog, observer, session record, restore) are stubbed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/../lib/spend-paths.sh"
command -v tmux >/dev/null 2>&1 || { echo "SKIP: tmux not installed"; echo "RESULT: 0 passed, 0 failed"; exit 0; }
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

TMP="$(mktemp -d "${TMPDIR%/}/.test-pane-mark.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
HOME="$TMP/home"; export HOME; mkdir -p "$HOME"
# A unix socket path is capped at 104 bytes on macOS, and the gate's tmux shim adds a long socket
# name, so the socket directory lives under a short /tmp path rather than the scratch directory.
SOCK="$(mktemp -d /tmp/.osrc-pm.XXXXXX)" || { echo "FAIL: cannot create socket directory" >&2; exit 1; }
export TMUX_TMPDIR="$SOCK"; unset TMUX
trap 'tmux kill-server >/dev/null 2>&1; rm -rf "$TMP" "$SOCK"' EXIT
printf 'set -g history-limit 10\n' > "$TMP/tmux.conf"
tmux -f "$TMP/tmux.conf" new-session -d -s keep -x 80 -y 24 'exec sleep 600' || { echo "FAIL: tmux server"; exit 1; }

# Stubs for what the verifier calls besides tmux.
_catalog_load() { printf 'old-model\nnew-model\nother-model\n'; }
_session_model_observe() { :; }
_session_record() { printf 'sess\told-model\n'; }
_session_model_restore_devin() { echo "restore $2" >> "$TMP/restore.log"; }
SESSION_NAME=sess
. "$LIB" || { echo "FAIL: cannot source $LIB"; exit 1; }

# pane <name> -> a window whose pane prints everything appended to $TMP/<name>.feed
pane() {
  : > "$TMP/$1.feed"
  tmux new-window -d -t keep -n "$1" "exec tail -n +1 -f '$TMP/$1.feed'"
  sleep 0.3
}
feed() { printf "$2" >> "$TMP/$1.feed"; }
# shown <name> <text> -> wait (5 s at most) until the pane shows text on its last non-blank line
shown() {
  local i=0
  while [ $i -lt 50 ]; do
    tmux capture-pane -p -t "keep:$1" | grep -v '^[[:space:]]*$' | tail -1 | grep -F -- "$2" >/dev/null && return 0
    sleep 0.1; i=$((i+1))
  done
  return 1
}
verify() {  # verify <name> <want> <mark> -> rc of the verifier, its stderr in $TMP/err
  : > "$TMP/restore.log"
  _osrc_dv_model_verify "keep:$1" "$2" "$3" 2>"$TMP/err"
}

# 1. History full: the start row computed from history_size no longer follows the marked line.
pane full
i=0; while [ $i -lt 60 ]; do feed full "scroll line $i\n"; i=$((i+1)); done
feed full 'model: old-model\nDevin ready >\n'
shown full 'Devin ready >' || bad "full: pane never drew its prompt"
[ "$(tmux display-message -p -t keep:full '#{history_size}')" = 10 ] || bad "full: history did not reach its limit"
mark="$(_osrc_pane_mark keep:full)"
feed full 'pick\nmodel: new-model\nDevin ready >\n'
shown full 'Devin ready >' && sleep 0.3
if verify full new-model "$mark"; then ok "full history: the switch's own footer is read and confirmed"
else bad "full history: correct switch read as $(tr '\n' ' ' < "$TMP/err")"; fi
[ -s "$TMP/restore.log" ] && bad "full history: a confirmed switch was undone ($(cat "$TMP/restore.log"))"

# 2. In-place repaint: the frame is redrawn on the same rows, above the row the cursor was on.
pane inplace
feed inplace 'Devin ready >\nmodel: old-model\n\n'
shown inplace 'model: old-model' || bad "inplace: pane never drew its frame"
mark="$(_osrc_pane_mark keep:inplace)"
feed inplace '\033[3A\r\033[2KDevin ready >\n\033[2Kmodel: new-model\n\n'
i=0; while [ $i -lt 300 ]; do tmux capture-pane -p -t keep:inplace | grep -F 'model: new-model' >/dev/null && break; sleep 0.1; i=$((i+1)); done
if verify inplace new-model "$mark"; then ok "in-place repaint: the redrawn footer is read and confirmed"
else bad "in-place repaint: correct switch read as $(tr '\n' ' ' < "$TMP/err")"; fi
[ -s "$TMP/restore.log" ] && bad "in-place repaint: a confirmed switch was undone ($(cat "$TMP/restore.log"))"

# 3. In-place repaint that lands on another model: the new footer is read, not the old one.
pane inother
feed inother 'Devin ready >\nmodel: old-model\n\n'
shown inother 'model: old-model' || bad "inother: pane never drew its frame"
mark="$(_osrc_pane_mark keep:inother)"
feed inother '\033[3A\r\033[2KDevin ready >\n\033[2Kmodel: other-model\n\n'
i=0; while [ $i -lt 300 ]; do tmux capture-pane -p -t keep:inother | grep -F 'model: other-model' >/dev/null && break; sleep 0.1; i=$((i+1)); done
if verify inother new-model "$mark"; then bad "in-place other pick: confirmed a model the picker did not select"
else grep -q 'selected other-model, not new-model' "$TMP/err" && ok "in-place other pick: the selected model is named and undone" \
  || bad "in-place other pick: $(tr '\n' ' ' < "$TMP/err")"; fi

# 4. No redraw yet (both pane shapes): the earlier footer is never taken for this switch's pick.
for shape in scroll full2; do
  pane "$shape"
  if [ "$shape" = full2 ]; then i=0; while [ $i -lt 60 ]; do feed "$shape" "scroll line $i\n"; i=$((i+1)); done; fi
  feed "$shape" 'model: new-model\nDevin ready >\n'
  shown "$shape" 'Devin ready >' || bad "$shape: pane never drew its prompt"
  mark="$(_osrc_pane_mark "keep:$shape")"
  feed "$shape" 'typed text\n'
  shown "$shape" 'typed text' && sleep 0.3
  if verify "$shape" new-model "$mark"; then bad "$shape stale: an earlier footer was taken for this switch's pick"
  else grep -q 'UNVERIFIED and was undone (back to old-model)' "$TMP/err" && ok "$shape stale: no redraw yet reads as unverified and is undone" \
    || bad "$shape stale: $(tr '\n' ' ' < "$TMP/err")"; fi
done

# must_undo <name> <label> -> the verifier must read the pane as unverified and restore old-model
must_undo() {
  if verify "$1" new-model "$mark"; then bad "$2: a footer the switch did not draw confirmed the pick"
  elif grep -q 'UNVERIFIED and was undone (back to old-model)' "$TMP/err" && grep -qx 'restore old-model' "$TMP/restore.log"; then
    ok "$2: reads as unverified and is undone"
  else bad "$2: $(tr '\n' ' ' < "$TMP/err")"; fi
}
# until_shown <name> <text> -> wait (5 s at most) until the text is anywhere on the pane
until_shown() {
  local i=0
  while [ $i -lt 300 ]; do tmux capture-pane -p -t "keep:$1" | grep -F -- "$2" >/dev/null && return 0; sleep 0.1; i=$((i+1)); done
  return 1
}

# 6. In-place repaint of a footer already on screen, only its counter changed: not the switch's pick.
pane ctxa
feed ctxa 'Devin ready >\nmodel: new-model  ctx 12%%\n\n'
until_shown ctxa 'ctx 12%' || bad "ctxa: pane never drew its frame"
mark="$(_osrc_pane_mark keep:ctxa)"
feed ctxa '\033[3A\r\033[2KDevin ready >\n\033[2Kmodel: new-model  ctx 13%%\n\n'
until_shown ctxa 'ctx 13%' || bad "ctxa: repaint never landed"
must_undo ctxa "in-place counter repaint"

# 7. Full history, the same footer printed again with a changed counter: not the switch's pick.
pane ctxb
i=0; while [ $i -lt 60 ]; do feed ctxb "scroll line $i\n"; i=$((i+1)); done
feed ctxb 'Devin ready >\nmodel: new-model  ctx 12%%\n'
shown ctxb 'ctx 12%' || bad "ctxb: pane never drew its footer"
mark="$(_osrc_pane_mark keep:ctxb)"
feed ctxb 'model: new-model  ctx 13%%\n'
shown ctxb 'ctx 13%' && sleep 0.3
must_undo ctxb "full-history counter reprint"

# 8. The typed filter (the gated id) echoed in the prompt, footer still on the old model.
pane echoc
feed echoc 'Devin ready >\nmodel: old-model\n\n'
until_shown echoc 'model: old-model' || bad "echoc: pane never drew its frame"
mark="$(_osrc_pane_mark keep:echoc)"
feed echoc '\033[3A\r\033[2KDevin ready > new-model\n\033[2Kmodel: old-model\n\n'
until_shown echoc 'ready > new-model' || bad "echoc: echo never landed"
must_undo echoc "typed filter echo above the footer"

# 9. The same echo on a prompt drawn below the footer (the echo is the last id on the pane).
pane echod
feed echod 'model: old-model\nDevin ready >\n\n'
until_shown echod 'Devin ready >' || bad "echod: pane never drew its frame"
mark="$(_osrc_pane_mark keep:echod)"
feed echod '\033[3A\r\033[2Kmodel: old-model\n\033[2KDevin ready > new-model\n\n'
until_shown echod 'ready > new-model' || bad "echod: echo never landed"
must_undo echod "typed filter echo below the footer"

# 5. No mark (alternate screen, old tmux): the whole visible pane is read, as before.
pane nomark
feed nomark 'Devin ready >\nmodel: new-model\n'
shown nomark 'model: new-model'
if verify nomark new-model ""; then ok "no mark: the visible pane is read"; else bad "no mark: $(tr '\n' ' ' < "$TMP/err")"; fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
