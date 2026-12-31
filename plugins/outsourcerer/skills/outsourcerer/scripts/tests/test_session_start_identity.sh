#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# A session start on a machine whose shell is slow to read its startup files: the helper programs that shell runs
# are not the engine, and a healthy session is never torn down because one of them ended.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"
command -v tmux >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "SKIP: needs tmux and jq"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/osrc-startid.XXXXXX")"; SOCK="osrc-startid-$$"
unset TMUX TMUX_PANE
REAL_TMUX="$(command -v tmux)"; mkdir -p "$TMP/bin" "$TMP/z"
printf '#!/bin/sh\nexec "%s" -L %s -f /dev/null "$@"\n' "$REAL_TMUX" "$SOCK" > "$TMP/bin/tmux"; chmod +x "$TMP/bin/tmux"
export PATH="$TMP/bin:$PATH"
export HOME="$TMP/h"; mkdir -p "$HOME"
export OSRC_HOME="$TMP/home" OSRC_SOURCED=1 OSRC_FLEET_SUPERVISION=0; mkdir -p "$OSRC_HOME"
trap 'tmux kill-server 2>/dev/null; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
no() { echo "FAIL: $1"; fail=$((fail+1)); }
. "$SRC" >/dev/null 2>&1; set +e
tmux new-session -d -s probe 'sleep 1' 2>/dev/null || { echo "SKIP: tmux cannot start a server here"; exit 0; }

shell_pid() { tmux display-message -p -t "$1" '#{pane_pid}'; }
wait_child() { # <shell-pid> <pattern> -> the matching child's pid
  local i p
  for i in $(seq 1 60); do
    p="$(ps -axo pid=,ppid=,command= | awk -v s="$1" -v c="$2" '$2==s && index($0,c) {print $1; exit}')"
    [ -n "$p" ] && { echo "$p"; return 0; }; sleep 0.2
  done
  return 1
}

echo 'sleep 4' > "$TMP/rc"
tmux new-session -d -s slowbash "exec bash --rcfile $TMP/rc -i"
tmux send-keys -t slowbash 'env -u X sleep 41' Enter
sp="$(shell_pid slowbash)"
wait_child "$sp" 'sleep 4' >/dev/null || no "the startup helper never ran"
[ -z "$(_session_engine_pid slowbash "$sp")" ] && ok "a program the shell runs while starting up is not the engine" \
  || no "a startup helper was taken for the engine"
want="$(wait_child "$sp" 'sleep 41')"
[ -n "$want" ] && [ "$(_session_engine_pid slowbash "$sp")" = "$want" ] && ok "the launched program is the engine" \
  || no "the launched program was not found (wanted '$want')"

settle_case() { # <session>: record a helper that has since ended, then settle
  local s="$1" p gone want
  p="$(shell_pid "$s")"; want="$(wait_child "$p" 'sleep 42')"
  sleep 0 & gone=$!; wait "$gone"
  SESSION_NAME="$s" _session_registry_append start claude claude-opus-5-6 "" started launch "" 1 >/dev/null 2>&1
  jq -c --arg s "$s" --arg g "$gone" 'if .session_id==$s then .engine_pid=$g|.engine_pid_start=null else . end' \
    "$OSRC_SESSION_REGISTRY" > "$TMP/reg" && cat "$TMP/reg" > "$OSRC_SESSION_REGISTRY"
  _managed_endpoint_live "$s" "$s" && no "$s: the stale record was not stale"
  _session_endpoint_settle "$s" claude claude-opus-5-6 "" 1 2>/dev/null \
    && ok "$s: a start that recorded an ended helper recovers" || no "$s: a healthy session was given up"
  [ "$(jq -rs --arg s "$s" '[.[]|select(.session_id==$s)]|last|.engine_pid' "$OSRC_SESSION_REGISTRY")" = "$want" ] \
    && ok "$s: the record now names the running program" || no "$s: the record names the wrong program"
}
tmux send-keys -t slowbash C-c; sleep 0.5; tmux send-keys -t slowbash 'env -u X sleep 42' Enter
settle_case slowbash
if command -v zsh >/dev/null 2>&1; then
  echo 'sleep 2' > "$TMP/z/.zshrc"
  tmux new-session -d -s slowzsh "ZDOTDIR=$TMP/z exec zsh -i"; tmux send-keys -t slowzsh 'env -u X sleep 42' Enter
  settle_case slowzsh
else
  echo "SKIP: no zsh here"
fi

tmux new-session -d -s idle "exec bash --norc --noprofile -i"; sleep 0.5
SESSION_NAME=idle _session_registry_append start claude claude-opus-5-6 "" started launch "" 1 >/dev/null 2>&1
_session_endpoint_settle idle claude claude-opus-5-6 "" 1 2>/dev/null \
  && no "a pane with nothing running was called live" || ok "a pane with nothing running is still refused"

# A task given to `session start` goes through `session send` once the prompt box is ready.
printf '#!/usr/bin/env bash\nprintf "%%s|" "$OUTSOURCERER_TMUX" "$@" > "%s/sent"\n[ ! -e "%s/refuse" ] || { echo "ERROR: menu open"; exit 1; }\necho "sent (verified: test)"\n' "$TMP" "$TMP" > "$TMP/send.sh"
start_task() ( # <screen states, one per look> <task words>
  local states="$1"; shift; printf '%s\n' $states > "$TMP/states"; SESSION_NAME=s1; SCRIPT_PATH="$TMP/send.sh"; sleep() { :; }
  osrc_screen_state() { head -1 "$TMP/states"; [ "$(wc -l < "$TMP/states")" -le 1 ] || { tail -n +2 "$TMP/states" > "$TMP/st2"; mv "$TMP/st2" "$TMP/states"; }; }
  OSRC_SESSION_READY_TRIES=5; _session_start_task "$@" 2>&1 )
rm -f "$TMP/sent"; out="$(start_task "unknown working composer" 'Read "the" brief')"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$TMP/sent")" = 's1|session|send|Read "the" brief|' ] && grep -q '^Task sent (verified' <<<"$out" \
  && ok "a task given to session start is sent when the prompt box is ready" || no "start task: rc=$rc [$out] [$(cat "$TMP/sent" 2>/dev/null)]"
rm -f "$TMP/sent"; out="$(start_task approval 'Read the brief')"; rc=$?
[ "$rc" = 1 ] && [ ! -e "$TMP/sent" ] && grep -q 'start-up question is open' <<<"$out" && grep -q 'NOT SENT.*Read the brief' <<<"$out" && grep -q 'OUTSOURCERER_TMUX=s1 .*session send' <<<"$out" \
  && ok "a start-up question keeps the task out, and the command says so" || no "start task at a question: rc=$rc [$out]"
out="$(start_task unknown 'Read the brief')"; rc=$?; [ "$rc" = 1 ] && [ ! -e "$TMP/sent" ] && ok "a session that never gets ready is reported" || no "never ready: rc=$rc [$out]"
touch "$TMP/refuse"; out="$(start_task composer 'Read the brief')"; rc=$?
[ "$rc" = 1 ] && grep -q 'NOT SENT' <<<"$out" && grep -q 'menu open' <<<"$out" && ok "a refused send is reported with its reason" || no "refused send: rc=$rc [$out]"
refusal() { printf '#!/usr/bin/env bash\necho "%s"; exit %s\n' "$1" "$2" > "$TMP/send.sh"; }
cp "$TMP/send.sh" "$TMP/send.ok"
refusal "ERROR: Nothing was typed (menu open, message queued (delivered after the menu closes))" 1
out="$(start_task composer 'Read the brief')"; rc=$?
[ "$rc" = 0 ] && grep -q '^QUEUED' <<<"$out" && ! grep -q 'NOT SENT' <<<"$out" && ok "a queued task is never offered for sending again" || no "queued task: rc=$rc [$out]"
refusal "EVENT failed send interrupted; the text may or may not have landed" 2
out="$(start_task composer 'Read the brief')"; rc=$?
[ "$rc" = 1 ] && grep -q '^UNSURE' <<<"$out" && ! grep -q 'NOT SENT' <<<"$out" && ok "an interrupted send asks to look first" || no "interrupted send: rc=$rc [$out]"
refusal "ERROR: Nothing was typed (not queued)" 1
out="$(start_task composer 'Read the brief')"; rc=$?
[ "$rc" = 1 ] && grep -q 'NOT SENT' <<<"$out" && ok "a task that could not be queued is reported as not sent" || no "unqueued task: rc=$rc [$out]"
mv "$TMP/send.ok" "$TMP/send.sh"; chmod +x "$TMP/send.sh"
rm -f "$TMP/sent"; out="$(start_task composer)"; rc=$?; [ "$rc" = 0 ] && [ -z "$out" ] && [ ! -e "$TMP/sent" ] && ok "a start without a task sends nothing" || no "bare start: rc=$rc [$out]"
[ "$(grep -c '_session_start_task \${REST\|_session_unsent_text \${REST' "$SRC")" = 2 ] && ok "both kinds of session start handle the task" || no "a session start drops its task silently"

# The recorded helper ends after the launch was accepted: the next check finds the engine instead of closing the session.
printf '#!/usr/bin/env bash\nwhile :; do sleep 1; done\n' > "$TMP/bin/claude"; chmod +x "$TMP/bin/claude"
renew_case() { # <session> <program> -> the session's last event after the check
  local p; tmux new-session -d -s "$1" "exec bash --norc --noprofile -i"; tmux send-keys -t "$1" "$2" Enter
  p="$(shell_pid "$1")"; wait_child "$p" "${2##*/}" >/dev/null; sleep 0 & gone=$!; wait "$gone"
  SESSION_NAME="$1" _session_registry_append start claude claude-opus-5-6 "" started launch "" 1 >/dev/null 2>&1
  jq -c --arg s "$1" --arg g "$gone" 'if .session_id==$s then .engine_pid=$g|.engine_pid_start=null else . end' "$OSRC_SESSION_REGISTRY" > "$TMP/reg" && cat "$TMP/reg" > "$OSRC_SESSION_REGISTRY"
  _session_registry_reap_dead; _session_registry_last_event "$1" | jq -r .event
}
[ "$(renew_case late "$TMP/bin/claude")" = start ] && _managed_endpoint_live late late && ok "an engine that started late is put on record" || no "a healthy session was closed after its launch"
registry_edit() { jq -c --arg s "$1" "if .session_id==\$s then $2 else . end" "$OSRC_SESSION_REGISTRY" > "$TMP/reg" && cat "$TMP/reg" > "$OSRC_SESSION_REGISTRY"; }
renew() { _session_engine_renew "$1" "tmux:$1" "$(shell_pid "$1")" "$(_pid_start_identity "$(shell_pid "$1")")"; }
renew late && ok "the running engine can be put on record again" || no "a valid renewal was refused"
SESSION_NAME=late _session_registry_end stop >/dev/null 2>&1
! renew late && [ "$(_session_registry_last_event late | jq -r .event)" = end ] && ok "a stopped session is not brought back" || no "a renewal revived a stopped session"
: > "$TMP/claude.log"; [ "$(renew_case reader "tail -f $TMP/claude.log")" = end ] && ok "a program that only names the CLI in its arguments is not the engine" || no "tail was taken for claude"
tmux new-session -d -s old "exec bash --norc --noprofile -i"; tmux send-keys -t old "$TMP/bin/claude" Enter; wait_child "$(shell_pid old)" claude >/dev/null
SESSION_NAME=old _session_registry_append start claude claude-opus-5-6 "" started launch "" 1 >/dev/null 2>&1
registry_edit old '.ts=(now-660|todateiso8601)'; SESSION_NAME=old _session_registry_append effort claude claude-opus-5-6 high advisory advisory "" 1 >/dev/null 2>&1
! renew old && ok "later events do not extend the ten minutes" || no "an effort change reopened the window"
[ "$(renew_case other 'sleep 43')" = end ] && ok "another program in the pane is not the engine" || no "an unrelated program kept the session open"

PROVIDER=claude; PERM_PROFILE=safe; SESSION_NAME=toolong
launch="$(head -c 40000 /dev/zero | tr '\0' x)"; pane_command="$launch"
_session_create_pane() { tmux new-session -d -s "$SESSION_NAME" -e "X=$launch" 'sleep 5'; }
out="$(_session_create_pane_or_explain 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'too long' <<<"$out" && ! grep -q 'concurrently' <<<"$out" \
  && ok "a pane tmux refuses reports tmux's own reason" || no "a refused pane was misreported: $out"
launch=x; SESSION_NAME=idle; out="$(_session_create_pane_or_explain 2>&1)"
grep -q 'concurrently' <<<"$out" && ok "a taken name still says so" || no "a taken name was misreported: $out"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
