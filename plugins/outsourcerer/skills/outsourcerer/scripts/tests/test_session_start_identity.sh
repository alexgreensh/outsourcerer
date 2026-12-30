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

out="$(SESSION_NAME=s1; _session_unsent_text "Read the brief" 2>&1)"
grep -q 'NOT SENT.*Read the brief' <<<"$out" && grep -q 'OUTSOURCERER_TMUX=s1 .*session send' <<<"$out" && [ -z "$(_session_unsent_text 2>&1)" ] \
  && ok "a task given to session start is reported as not sent" || no "unsent text: [$out]"
[ "$(grep -c '; _session_unsent_text \${REST' "$SRC")" = 2 ] && ok "both kinds of session start say it" || no "a session start drops text silently"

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
