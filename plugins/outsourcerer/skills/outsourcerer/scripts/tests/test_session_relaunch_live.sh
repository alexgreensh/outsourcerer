#!/usr/bin/env bash
# Starts and relaunches sessions through the real command on a private tmux server, with a stand-in
# engine that records how it was started. Command strings that look right can still fail in tmux or env.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -u
unset CDPATH
HERE="$(cd "$(dirname "$0")" && pwd -P)"; OSRC="$HERE/../outsourcerer.sh"
TMUX_BIN="$(command -v tmux)" || { echo "SKIP: tmux not installed"; exit 0; }
command -v jq >/dev/null || { echo "SKIP: jq not installed"; exit 0; }
SOCK="osrc-test-relaunch-$$"; CASES="plain effort safe"
TMP="$(mktemp -d "${TMPDIR%/}/osrc-relive.XXXXXX")" || exit 1
export HOME="$TMP"
cleanup() {
  local c
  for c in $CASES; do env -u TMUX "$TMUX_BIN" -L "$SOCK-$c" kill-server 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT

cat > "$TMP/claude" <<'SH'
#!/bin/bash
case "$*" in
  *--help*) echo "--model <m> --effort <l> --settings --allowedTools --strict-mcp-config --mcp-config --resume --continue"; exit 0 ;;
  *--version*) echo "2.1.345 (Claude Code)"; exit 0 ;;
  "auth status"*) echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max"}'; exit 0 ;;
esac
{ printf 'think=%s nested=%s args=' "${MAX_THINKING_TOKENS:-none}" "${CLAUDECODE:-no}"; printf '%s ' "$@" | tr '\n' ' '; echo; } >> "$HOME/launches"
echo "stand-in up"; exec sleep 300
SH
chmod +x "$TMP/claude"

ok() { echo "  ok: $C: $1"; }
bad() { echo "  BAD: $C: $1"; }
osrc() {
  env -u TMUX -u CLAUDE_CONFIG_DIR HOME="$H" OSRC_HOME="$H/.outsourcerer" PATH="$H/.local/bin:$PATH" \
    OSRC_CLOUD_ACK=1 OUTSOURCERER_TMUX="$C" CLAUDECODE=1 bash "$OSRC" "$@" </dev/null
}
launched() { # <n>: the engine has started at least n times
  local i=0
  while [ "$i" -lt 100 ]; do
    [ -f "$H/launches" ] && [ "$(wc -l < "$H/launches")" -ge "$1" ] && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}
# One case = one home, one folder and one tmux server, because a server hands its first client's
# environment to every later session.
run_case() { # <name> <start args...>
  C="$1"; H="$TMP/$1/home"; shift
  mkdir -p "$H/.local/bin" "$TMP/$C/work"; cp "$TMP/claude" "$H/.local/bin/claude"
  printf '#!/bin/bash\nexec env -u TMUX "%s" -L "%s" -f /dev/null "$@"\n' "$TMUX_BIN" "$SOCK-$C" > "$H/.local/bin/tmux"
  chmod +x "$H/.local/bin/tmux"
  cd "$TMP/$C/work" && git init -q . || { bad "no work folder"; return; }
  if osrc --provider claude session start "$@" > "$H/out" 2>&1 && launched 1; then ok "the session starts"
  else bad "the session did not start: $(tail -1 "$H/out" | cut -c1-200)"; return; fi
  if osrc session control relaunch > "$H/out" 2>&1 && launched 2; then ok "a relaunch starts the engine again"
  else bad "the relaunch did not start the engine: $(tail -1 "$H/out" | cut -c1-200)"; return; fi
  local last; last="$(tail -1 "$H/launches")"
  case "$last" in *" nested=no "*) ok "the relaunch hides the parent session" ;; *) bad "the parent session leaked" ;; esac
  case "$C:$last" in
    plain:*--effort*) bad "an effort appeared from nowhere" ;;
    plain:"think=none "*"--model claude-haiku-5-5"*) ok "same model, still no effort setting" ;;
    effort:"think=24000 "*"--effort high"*) ok "the effort comes back" ;;
    safe:*--allowedTools*'"ask"'*) ok "the permission list comes back" ;;
    *) bad "the settings changed: $(printf '%s' "$last" | cut -c1-200)" ;;
  esac
  [ -z "$(find "$H/.outsourcerer/sessions" -name 'launch.??????' 2>/dev/null)" ] && ok "no launch file is left" || bad "a launch file is left"
}
run_case plain -m claude-haiku-5-5 > "$TMP/plain.res" 2>&1 &
run_case effort -m claude-opus-5-6 --effort high > "$TMP/effort.res" 2>&1 &
run_case safe -m claude-haiku-5-5 --perm safe > "$TMP/safe.res" 2>&1 &
wait
cat "$TMP/plain.res" "$TMP/effort.res" "$TMP/safe.res" > "$TMP/all"; cat "$TMP/all"
pass="$(grep -c '^  ok: ' "$TMP/all")"; fail="$(grep -c '^  BAD: ' "$TMP/all")"
[ "$pass" -eq 15 ] || fail=$((fail > 0 ? fail : 1))   # a case that ended early is a failure too
echo "test_session_relaunch_live: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
