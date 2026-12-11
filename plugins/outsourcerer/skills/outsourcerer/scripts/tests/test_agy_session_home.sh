#!/usr/bin/env bash
# An interactive agy session keeps its staged HOME for as long as it runs.
#
# Why (2026-12-11, keychain lane): `session start --provider gemini` stages a private HOME for agy,
# then the starter's EXIT trap deleted it (AGY_STAGED_HOME was set for sessions too), and a second
# `session start` in the same folder wiped and rebuilt a LIVE session's HOME before refusing. agy
# kept running on a HOME with no Library/Keychains, so its next OAuth token save ran
# `security add-generic-password`, got errSecNoDefaultKeychain (-25307), and macOS showed the
# "Keychain Not Found" dialog (seen 04:10 and 09:17 that day, client /usr/bin/security under agy).
#
# Cases, all through the real CLI (so the EXIT trap runs):
#   1. a refused duplicate start leaves the live session's HOME, links and files in place
#   2. a successful start leaves the new session's HOME in place after the starter exits (real tmux)
#   3. session stop still removes it (real tmux)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-agy-session-home.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
# Short socket dir: a unix socket path is capped at 104 bytes on macOS.
SOCK="$(mktemp -d /tmp/.osrc-agyh.XXXXXX)" || { echo "FAIL: cannot create socket directory"; exit 1; }
trap 'TMUX_TMPDIR="$SOCK" tmux kill-server 2>/dev/null; rm -rf "$TMP" "$SOCK"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_CLOUD_ACK=1 OSRC_CLOUD_ACKED=1
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1 OSRC_CATALOG_VALIDATE=0
unset TMUX OSRC_SESSION_MCP OSRC_LEAN_LAUNCH OSRC_LEAN_MCP_CONFIG OSRC_AGY_USER_CONFIG
mkdir -p "$HOME/.gemini/antigravity-cli" "$HOME/Library/Keychains" "$OSRC_HOME/disk-policy" "$TMP/bin" "$TMP/fake" "$TMP/wt1" "$TMP/wt2"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
printf '[user]\n\tname = t\n\temail = t@t\n' > "$GIT_CONFIG_GLOBAL"
# Fake agy: answers --help, otherwise records the HOME it was given and stays up like the TUI.
cat > "$TMP/bin/agy" <<'A'
#!/bin/sh
[ "${1:-}" = --help ] && { echo "--model --settings"; exit 0; }
printf '%s\n' "$HOME" > "$AGY_HOME_OUT"
exec sleep 120
A
chmod +x "$TMP/bin/agy"
export PATH="$TMP/bin:$PATH"

fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fail=1; }

# 1. Duplicate start against a live session (fake tmux: has-session says it exists).
printf '#!/bin/sh\n[ "$1" = has-session ] && exit 0\nexit 0\n' > "$TMP/fake/tmux"; chmod +x "$TMP/fake/tmux"
live="$OSRC_HOME/sessions/agy-home-live1"
mkdir -p "$live/.gemini"; ln -s "$HOME/Library" "$live/Library"; printf 'state\n' > "$live/.gemini/agy-state"
out="$(cd "$TMP/wt1" && PATH="$TMP/fake:$PATH" OUTSOURCERER_TMUX=live1 bash "$SRC" session start --provider gemini --spend-ok 2>&1)"; rc=$?
[ "$rc" -eq 4 ] && grep -q 'already exists' <<<"$out" \
  && ok "duplicate start is refused (rc 4)" || bad "duplicate start: rc=$rc out=$(tail -1 <<<"$out")"
[ -L "$live/Library" ] && [ -f "$live/.gemini/agy-state" ] \
  && ok "refused duplicate start leaves the live session's HOME intact" \
  || bad "refused duplicate start removed the live session's HOME (Library link or agy state gone)"
[ ! -e "$HOME/.gemini/agy-state" ] \
  && ok "the live session's files were not moved into the real HOME" || bad "live session's agy state was moved into the real HOME"

# 2 + 3. Real start and stop on a private tmux server.
if command -v tmux >/dev/null 2>&1; then
  export TMUX_TMPDIR="$SOCK" AGY_HOME_OUT="$TMP/agy-home.txt"
  out="$(cd "$TMP/wt2" && OUTSOURCERER_TMUX=ok1 bash "$SRC" session start --provider gemini --spend-ok 2>&1)"; rc=$?
  h="$OSRC_HOME/sessions/agy-home-ok1"
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$AGY_HOME_OUT" ] && break; sleep 0.5; done
  seen="$(cat "$AGY_HOME_OUT" 2>/dev/null)"
  [ "$rc" -eq 0 ] && [ "$seen" = "$h" ] \
    && ok "session start launched agy on its staged HOME" || bad "session start: rc=$rc agy HOME='$seen' want '$h' ($(tail -1 <<<"$out"))"
  [ -d "$h" ] && [ -L "$h/Library" ] && [ -d "$h/Library/Keychains" ] \
    && ok "staged HOME (with Library/Keychains) survives the starter's exit" \
    || bad "staged HOME was deleted when session start exited, so the running agy has no keychain"
  (cd "$TMP/wt2" && OUTSOURCERER_TMUX=ok1 bash "$SRC" session stop >/dev/null 2>&1)
  [ ! -e "$h" ] && ok "session stop removes the staged HOME" || bad "session stop left the staged HOME behind ($h)"
else
  echo "SKIP real-tmux cases 2-3: tmux not installed (case 1 still ran)"
fi

[ "$fail" -eq 0 ] && echo "PASS test_agy_session_home" || echo "FAIL test_agy_session_home"
exit "$fail"
