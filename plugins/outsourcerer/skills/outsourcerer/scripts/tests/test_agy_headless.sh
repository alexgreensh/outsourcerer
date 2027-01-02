#!/usr/bin/env bash
# test_agy_headless.sh — Antigravity (agy / gmnative) headless trust, watchdog liveness, and lean MCP launch.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
/bin/bash -n "$SRC" || { echo "FAIL: bash 3.2 syntax check failed on outsourcerer.sh"; exit 1; }
/bin/bash -n "$SCRIPT_DIR/../lib/agy-launch.sh" || { echo "FAIL: bash 3.2 syntax check failed on lib/agy-launch.sh"; exit 1; }
/bin/bash -n "$SCRIPT_DIR/../lib/watchdog.sh" || { echo "FAIL: bash 3.2 syntax check failed on lib/watchdog.sh"; exit 1; }

TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMP"' EXIT

FAKE_HOME="$TMP/home"
export HOME="$FAKE_HOME"
export OSRC_HOME="$TMP/osrc"
export OSRC_POLL=1
export OSRC_HEARTBEAT_DISABLED=1
unset OSRC_SESSION_MCP OSRC_LEAN_LAUNCH OSRC_LEAN_MCP_CONFIG OSRC_AGY_USER_CONFIG OSRC_AGY_NO_TRUST

mkdir -p "$FAKE_HOME/.gemini/antigravity-cli" "$FAKE_HOME/.gemini/config" \
         "$OSRC_HOME/catalogs" "$OSRC_HOME/disk-policy" "$TMP/bin" "$TMP/real_wt"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
printf '["gemini-3.8-flash-high","gemini-3.8-flash-medium","gemini-3.8-flash-low"]\n' > "$OSRC_HOME/catalogs/gm.json"
printf 'fake-oauth-token\n' > "$FAKE_HOME/.gemini/antigravity-cli/antigravity-oauth-token"
printf '{"trustedWorkspaces":["/existing/trusted"],"colorScheme":"dark"}\n' > "$FAKE_HOME/.gemini/antigravity-cli/settings.json"
printf '[user]\n\tname = Fake\n' > "$FAKE_HOME/.gitconfig"
printf '{"mcpServers":{"alpha":{"command":"echo","args":["a"]},"beta":{"command":"echo","args":["b"]},"gamma":{"command":"echo","args":["g"]}}}\n' \
  > "$FAKE_HOME/.gemini/config/mcp_config.json"

ln -s "$TMP/real_wt" "$TMP/link_wt"

. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# =============================================================================
# 1. TRUST PROMPT: --settings trustedWorkspaces + real settings untouched
# =============================================================================
cat > "$TMP/bin/agy" <<'FAKE'
#!/bin/sh
settings=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --settings) settings="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'HOME=%s\n' "$HOME" > "${AGY_CAPTURE:?}"
printf 'SETTINGS=%s\n' "$settings" >> "$AGY_CAPTURE"
if [ -f "$HOME/.gemini/config/mcp_config.json" ]; then
  printf 'MCP=%s\n' "$(tr -d '\n' < "$HOME/.gemini/config/mcp_config.json")" >> "$AGY_CAPTURE"
else
  printf 'MCP=MISSING\n' >> "$AGY_CAPTURE"
fi
[ -f "$HOME/.gemini/antigravity-cli/antigravity-oauth-token" ] && printf 'AUTH=OK\n' >> "$AGY_CAPTURE" || printf 'AUTH=MISSING\n' >> "$AGY_CAPTURE"
[ -f "$HOME/.gitconfig" ] && printf 'GITCONFIG=OK\n' >> "$AGY_CAPTURE" || printf 'GITCONFIG=MISSING\n' >> "$AGY_CAPTURE"
printf 'OSRC::DONE ok\n'
FAKE
chmod +x "$TMP/bin/agy"
export PATH="$TMP/bin:$PATH"

SETTINGS_BEFORE="$(cat "$FAKE_HOME/.gemini/antigravity-cli/settings.json")"
MCP_BEFORE="$(cat "$FAKE_HOME/.gemini/config/mcp_config.json")"

# Headless dispatch from symlinked worktree: both logical and physical paths trusted, existing kept.
CAPTURE="$TMP/cap-default.txt"
(
  cd "$TMP/link_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
)
rc=$?
settings_json="$(sed -n 's/^SETTINGS=//p' "$CAPTURE" 2>/dev/null)"
phys_wt="$(cd "$TMP/link_wt" && pwd -P)"
log_wt="$(cd "$TMP/link_wt" && pwd -L)"
if [ "$rc" -eq 0 ] && jq -e --arg a "$log_wt" --arg b "$phys_wt" \
     '(.trustedWorkspaces | index($a) != null) and (.trustedWorkspaces | index($b) != null) and (.trustedWorkspaces | index("/existing/trusted") == null)' \
     <<<"$settings_json" >/dev/null 2>&1; then
  ok "headless agy passes --settings trustedWorkspaces with only this folder (logical + physical), not the saved list"
else
  bad "headless trust settings wrong (rc=$rc settings=$settings_json)"
fi

if [ "$(cat "$FAKE_HOME/.gemini/antigravity-cli/settings.json")" = "$SETTINGS_BEFORE" ]; then
  ok "real settings.json is never modified by headless trust"
else
  bad "real settings.json was mutated"
fi

# =============================================================================
# 2. LEAN LAUNCH: headless default, --with mcp=, missing server, full, custom file
# =============================================================================
mcp_default="$(sed -n 's/^MCP=//p' "$CAPTURE" 2>/dev/null)"
staged_default="$(sed -n 's/^HOME=//p' "$CAPTURE" 2>/dev/null)"
if jq -e '.mcpServers == {}' <<<"$mcp_default" >/dev/null 2>&1 \
   && grep -q '^AUTH=OK$' "$CAPTURE" && grep -q '^GITCONFIG=OK$' "$CAPTURE"; then
  ok "headless lean default isolates MCP to {} while preserving auth and home tools"
else
  bad "headless lean default failed (mcp=$mcp_default cap=$(cat "$CAPTURE"))"
fi

if [ -n "$staged_default" ] && [ "$staged_default" != "$FAKE_HOME" ] && [ ! -e "$staged_default" ]; then
  ok "headless staged HOME is cleaned up after agy exits"
else
  bad "headless staged HOME leaked ($staged_default)"
fi

if [ "$(cat "$FAKE_HOME/.gemini/config/mcp_config.json")" = "$MCP_BEFORE" ]; then
  ok "real mcp_config.json is never modified"
else
  bad "real mcp_config.json was mutated"
fi

# --with mcp=beta selects only beta
CAPTURE_WITH="$TMP/cap-with.txt"
(
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_WITH"
  WITH_SPEC=" mcp=beta"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
)
rc=$?
mcp_with="$(sed -n 's/^MCP=//p' "$CAPTURE_WITH" 2>/dev/null)"
if [ "$rc" -eq 0 ] && jq -e '(.mcpServers | keys) == ["beta"]' <<<"$mcp_with" >/dev/null 2>&1; then
  ok "headless --with mcp=beta loads only beta from user mcp_config.json"
else
  bad "headless --with mcp=beta failed (rc=$rc mcp=$mcp_with)"
fi

# --with mcp=missing fails closed before launch
CAPTURE_MISS="$TMP/cap-miss.txt"
if (
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_MISS"
  WITH_SPEC=" mcp=nonexistent"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
); then
  bad "headless --with mcp=nonexistent should have failed closed"
elif [ ! -e "$CAPTURE_MISS" ]; then
  ok "headless --with mcp=nonexistent fails closed without launching agy"
else
  bad "headless --with mcp=nonexistent launched agy before failing"
fi

# OSRC_SESSION_MCP=full uses real HOME with all 3 servers
CAPTURE_FULL="$TMP/cap-full.txt"
(
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_FULL" OSRC_SESSION_MCP=full
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
)
rc=$?
mcp_full="$(sed -n 's/^MCP=//p' "$CAPTURE_FULL" 2>/dev/null)"
home_full="$(sed -n 's/^HOME=//p' "$CAPTURE_FULL" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$home_full" = "$FAKE_HOME" ] \
   && jq -e '(.mcpServers | keys | sort) == ["alpha","beta","gamma"]' <<<"$mcp_full" >/dev/null 2>&1; then
  ok "OSRC_SESSION_MCP=full opts in to the full user MCP set"
else
  bad "OSRC_SESSION_MCP=full failed (rc=$rc home=$home_full mcp=$mcp_full)"
fi

# OSRC_LEAN_MCP_CONFIG custom file + invalid file fail-closed
CUSTOM_MCP="$TMP/custom-mcp.json"
printf '{"mcpServers":{"custom":{"command":"echo"}}}\n' > "$CUSTOM_MCP"
CAPTURE_CUST="$TMP/cap-cust.txt"
(
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_CUST" OSRC_LEAN_MCP_CONFIG="$CUSTOM_MCP"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
)
rc=$?
mcp_cust="$(sed -n 's/^MCP=//p' "$CAPTURE_CUST" 2>/dev/null)"
if [ "$rc" -eq 0 ] && jq -e '(.mcpServers | keys) == ["custom"]' <<<"$mcp_cust" >/dev/null 2>&1; then
  ok "OSRC_LEAN_MCP_CONFIG loads only the custom config file"
else
  bad "OSRC_LEAN_MCP_CONFIG failed (rc=$rc mcp=$mcp_cust)"
fi

BAD_MCP="$TMP/bad-mcp.json"
printf '{}\n' > "$BAD_MCP"
if (
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$TMP/cap-bad.txt" OSRC_LEAN_MCP_CONFIG="$BAD_MCP"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
); then
  bad "invalid OSRC_LEAN_MCP_CONFIG should have failed closed"
else
  ok "invalid OSRC_LEAN_MCP_CONFIG fails closed"
fi

# Interactive _session_launch_gm: lean default + trust + cleanup on _session_registry_end
CAPTURE_SESS="$TMP/cap-sess.txt"
(
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_SESS"
  MODEL_EXPLICIT=0; MODEL=""; SESSION_NAME="agysess1"
  _session_launch_gm >/dev/null 2>&1 && "${SESSION_LAUNCH[@]}" >/dev/null 2>&1
)
rc=$?
sess_home="$(sed -n 's/^HOME=//p' "$CAPTURE_SESS" 2>/dev/null)"
sess_mcp="$(sed -n 's/^MCP=//p' "$CAPTURE_SESS" 2>/dev/null)"
sess_settings="$(sed -n 's/^SETTINGS=//p' "$CAPTURE_SESS" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ -d "$sess_home" ] && jq -e '.mcpServers == {}' <<<"$sess_mcp" >/dev/null 2>&1 \
   && jq -e '.trustedWorkspaces | length >= 1' <<<"$sess_settings" >/dev/null 2>&1; then
  ok "interactive _session_launch_gm stages lean HOME and passes --settings trustedWorkspaces"
else
  bad "interactive _session_launch_gm failed (rc=$rc home=$sess_home mcp=$sess_mcp settings=$sess_settings)"
fi
SESSION_NAME="agysess1" _session_registry_end stop >/dev/null 2>&1 || true
if [ ! -e "$sess_home" ]; then
  ok "_session_registry_end removes interactive agy staged HOME"
else
  bad "interactive agy staged HOME survived _session_registry_end ($sess_home)"
fi

# A1. Staged HOME must not leak when a supervised headless agy job is killed (no-init / timeout / cancel)
cat > "$TMP/bin/agy" <<'FAKEHANG'
#!/bin/sh
[ "$*" != --help ] || exit 0
printf 'HOME=%s\n' "$HOME" > "${AGY_CAPTURE:?}"
sleep 30
FAKEHANG
chmod +x "$TMP/bin/agy"
CAPTURE_KILL="$TMP/cap-kill.txt"
mkdir -p "$TMP/jobs/gm-kill-home" "$TMP/wt-kill-home"
printf '{"verb":"edit","lane":"gm","cwd":"%s"}\n' "$TMP/wt-kill-home" > "$TMP/jobs/gm-kill-home/meta.json"
OSRC_NOINIT_SECS=3 _supervise "$TMP/jobs/gm-kill-home" 20 30 25 -- /bin/bash -c '
  _s="$1"; _w="$2"; _c="$3"; set --
  . "$_s" >/dev/null 2>&1
  cd "$_w" || exit 1
  export AGY_CAPTURE="$_c"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto
' _ "$SRC" "$TMP/wt-kill-home" "$CAPTURE_KILL" >/dev/null 2>&1
rc_kill=$?
staged_kill="$(sed -n 's/^HOME=//p' "$CAPTURE_KILL" 2>/dev/null)"
leaked_homes="$(find "$OSRC_HOME" -maxdepth 1 -type d -name 'agy-home.*' 2>/dev/null)"
if [ "$rc_kill" -eq 125 ] && [ -n "$staged_kill" ] && [ "$staged_kill" != "$FAKE_HOME" ] \
   && [ ! -e "$staged_kill" ] && [ -z "$leaked_homes" ]; then
  ok "A1: killed supervised headless agy job cleans up staged HOME (rc=$rc_kill)"
else
  bad "A1: staged HOME leaked after kill (rc=$rc_kill staged=$staged_kill leaked=$leaked_homes)"
fi

# A2. A refused tool ends the run with exit 0 and no answer. The job says which tool it was.
for log in yes no; do
  cat > "$TMP/bin/agy" <<'FAKEREFUSE'
#!/bin/sh
case "$*" in --help) [ "$AGY_LOG" = no ] || echo '  --log-file   Override CLI log file path'; exit 0 ;; esac
log=""
while [ "$#" -gt 0 ]; do case "$1" in --log-file) log="$2"; shift ;; esac; shift; done
printf '%s\n' "$log" > "${AGY_CAPTURE:?}"
[ -z "$log" ] || printf 'bad byte \377\n' >> "$log"
[ -z "$log" ] || echo 'I0102 06:55:30.165566 706 tool_confirmation_manager.go:285] Print mode: soft-denying tool confirmation "ReadFile" at step 10' >> "$log"
echo 'OSRC::PROGRESS#1 Reading the brief'
FAKEREFUSE
  chmod +x "$TMP/bin/agy"
  jd="$OSRC_HOME/jobs/gm-refused-$log"; mkdir -p "$jd" "$TMP/wt-refused"
  printf '{"verb":"run","lane":"gm","cwd":"%s"}\n' "$TMP/wt-refused" > "$jd/meta.json"
  AGY_LOG="$log" OSRC_NOINIT_SECS=8 _supervise "$jd" 20 30 25 -- /bin/bash -c '
    _s="$1"; _w="$2"; _c="$3"; set --
    . "$_s" >/dev/null 2>&1
    cd "$_w" || exit 1
    export AGY_CAPTURE="$_c"
    RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
    record_ledger() { :; }
    delegate_gmnative auto
  ' _ "$SRC" "$TMP/wt-refused" "$TMP/cap-refused" >/dev/null 2>&1
  said="$(_job_error "$jd")"; got="$(cat "$jd/status") $(cat "$jd/reason") $(cat "$TMP/cap-refused")"
  if [ "$log" = yes ]; then
    [ "$got" = "failed empty-output $jd/agy.log" ] && [[ "$said" == "Gemini asked to use ReadFile, was refused"* ]] \
      && ok "A2: an empty Gemini run names the tool it was refused" || bad "A2: refused tool: got='$got' said='$said'"
    said="$(cmd_result "gm-refused-$log" 2>&1)"; [[ "$said" == *"asked to use ReadFile"* ]] && ok "A2: result says it too" || bad "A2: result hides the refused tool"
  else
    [ "$got" = "failed empty-output " ] && [ -z "$said" ] \
      && ok "A2: an older agy without --log-file still runs" || bad "A2: older agy: got='$got' said='$said'"
  fi
done

# A1b. Stale agy-home.* directories from dead PIDs are swept on next launch
mkdir -p "$OSRC_HOME/agy-home.STALE1/.gemini/config"
printf '{"mcpServers":{"leaked":{"env":{"TOKEN":"secret"}}}}\n' > "$OSRC_HOME/agy-home.STALE1/.gemini/config/mcp_config.json"
printf '999999\n' > "$OSRC_HOME/agy-home.STALE1.pid"

# A2. Writes made under the overlay (new file in HOME, atomic replace in ~/.gemini, new subdir in ~/.gemini) survive cleanup
printf 'old-token\n' > "$FAKE_HOME/.gemini/oauth_creds.json"
cat > "$TMP/bin/agy" <<'FAKEWRITE'
#!/bin/sh
printf 'HOME=%s\n' "$HOME" > "${AGY_CAPTURE:?}"
printf 'keep\n' > "$HOME/.newtool-rc"
printf 'new-token\n' > "$HOME/.gemini/oauth_creds.json.tmp"
mv -f "$HOME/.gemini/oauth_creds.json.tmp" "$HOME/.gemini/oauth_creds.json"
mkdir -p "$HOME/.gemini/newdir"
printf 'nested-val\n' > "$HOME/.gemini/newdir/file.txt"
printf 'OSRC::DONE writes-ok\n'
FAKEWRITE
chmod +x "$TMP/bin/agy"
CAPTURE_WR="$TMP/cap-write.txt"
(
  cd "$TMP/real_wt" || exit 1
  export AGY_CAPTURE="$CAPTURE_WR"
  RESOLVED_ID="gemini-3.8-flash-medium"; TTIER="mid"; EFFORT="medium"; REST=(probe)
  record_ledger() { :; }
  delegate_gmnative auto >/dev/null 2>&1
)
rc_wr=$?
staged_wr="$(sed -n 's/^HOME=//p' "$CAPTURE_WR" 2>/dev/null)"
if [ ! -e "$OSRC_HOME/agy-home.STALE1" ]; then
  ok "A1b: stale agy-home.* from dead PID is swept on next launch"
else
  bad "A1b: stale agy-home.STALE1 was not swept"
fi
if [ "$rc_wr" -eq 0 ] \
   && [ "$(cat "$FAKE_HOME/.newtool-rc" 2>/dev/null)" = "keep" ] \
   && [ "$(cat "$FAKE_HOME/.gemini/oauth_creds.json" 2>/dev/null)" = "new-token" ] \
   && [ "$(cat "$FAKE_HOME/.gemini/newdir/file.txt" 2>/dev/null)" = "nested-val" ] \
   && [ "$(cat "$FAKE_HOME/.gemini/config/mcp_config.json" 2>/dev/null)" = "$MCP_BEFORE" ] \
   && [ -n "$staged_wr" ] && [ ! -e "$staged_wr" ]; then
  ok "A2: writes and atomic replaces under overlay are preserved in real HOME while real mcp_config.json stays untouched"
else
  bad "A2: writes under overlay lost (rc=$rc_wr rc_file=$(cat "$FAKE_HOME/.newtool-rc" 2>/dev/null) oauth=$(cat "$FAKE_HOME/.gemini/oauth_creds.json" 2>/dev/null) nested=$(cat "$FAKE_HOME/.gemini/newdir/file.txt" 2>/dev/null) staged_exists=$([ -e "$staged_wr" ] && echo yes || echo no))"
fi

# A2b. Refusal: cleanup never deletes a non-symlink entry that cannot be moved back (type conflict)
mkdir -p "$FAKE_HOME/conflict-target"
REFUSE_DIR="$OSRC_HOME/agy-home.REFUSE1"
mkdir -p "$REFUSE_DIR/.gemini/config"
printf '{"mcpServers":{}}\n' > "$REFUSE_DIR/.gemini/config/mcp_config.json"
printf 'precious-data\n' > "$REFUSE_DIR/conflict-target"
_agy_lean_home_cleanup "$REFUSE_DIR" >/dev/null 2>&1 || true
if [ -f "$REFUSE_DIR/conflict-target" ] && [ "$(cat "$REFUSE_DIR/conflict-target")" = "precious-data" ] \
   && [ ! -e "$REFUSE_DIR/.gemini/config/mcp_config.json" ]; then
  ok "A2b: cleanup deletes staged mcp_config.json but refuses to delete unmovable non-symlink entry"
else
  bad "A2b: cleanup deleted unmovable non-symlink entry or leaked mcp_config.json"
fi
rm -rf "$REFUSE_DIR" "$FAKE_HOME/conflict-target"

# A1c. A live overlay survives a stale-home sweep run by a second, concurrent launch
LIVE_OUT="$TMP/live-overlay.txt"
(
  cd "$TMP/real_wt" || exit 1
  unset OSRC_JOB_DIR
  _agy_launch_prepare headless >/dev/null 2>&1 || exit 1
  me="$(exec sh -c 'echo $PPID')"
  rec="$(tr -d '[:space:]' < "${AGY_STAGED_HOME}.pid" 2>/dev/null)"
  ( _agy_sweep_stale_homes ) >/dev/null 2>&1
  if [ -d "$AGY_STAGED_HOME" ] && [ -L "$AGY_STAGED_HOME/.gemini/antigravity-cli" ] \
     && [ -f "$AGY_STAGED_HOME/.gemini/config/mcp_config.json" ]; then st=kept; else st=gone; fi
  printf 'me=%s rec=%s overlay=%s\n' "$me" "$rec" "$st" > "$LIVE_OUT"
  _agy_lean_home_cleanup "$AGY_STAGED_HOME" >/dev/null 2>&1 || true
)
live="$(cat "$LIVE_OUT" 2>/dev/null)"
case "$live" in
  *overlay=kept*)
    me_pid="${live#me=}"; me_pid="${me_pid%% *}"; rec_pid="${live#*rec=}"; rec_pid="${rec_pid%% *}"
    if [ -n "$me_pid" ] && [ "$me_pid" = "$rec_pid" ]; then
      ok "A1c: overlay of a running launch survives a sweep from another process and records the live owner pid"
    else
      bad "A1c: overlay pid file does not name the launching shell ($live)"
    fi ;;
  *) bad "A1c: sweep from a second launch removed a live overlay ($live)" ;;
esac

# =============================================================================
# 3. WATCHDOG LIVENESS: CPU activity, worktree/job-dir writes, truly dead, trust prompt
# =============================================================================
cat > "$TMP/bin/fake-agy-watch" <<'WATCHBIN'
#!/usr/bin/env bash
mode="$1"
target="${2:-}"
case "$mode" in
  cpu)
    # Silent for ~12s while actively burning CPU, then emit final answer at exit.
    perl -e 'my $end = time() + 12; my $x = 0; while (time() < $end) { $x += 1; }'
    printf 'OSRC::DONE cpu-work-complete\n'
    exit 0
    ;;
  fs)
    # Silent for ~12s with minimal CPU, writing files into the worktree or job dir each second.
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      sleep 1
      printf 'tick %s\n' "$i" > "$target/step-$i.txt"
    done
    printf 'OSRC::DONE fs-work-complete\n'
    exit 0
    ;;
  dead)
    # Emits only launcher-style banner, no CPU work, no file writes, hangs.
    printf '>>> [antigravity-agy (keyless)] gemini-3.8-flash\n'
    sleep 30
    exit 0
    ;;
  stuck)
    printf 'OSRC::PROGRESS started\n'
    sleep 40
    ;;
  trustprompt)
    printf 'Trust this folder? (/tmp/example)\n'
    sleep 30
    exit 0
    ;;
  tick)
    # Speaks once, then stays silent while a keepalive-style timer burns about 0.4s CPU per second:
    # never enough in one poll to count as work, but enough to pile up across the stall window.
    printf 'OSRC::PROGRESS connecting\n'
    perl -MTime::HiRes=time,sleep -e 'my $stop = time() + 22;
      while (time() < $stop) { my $e = time() + 0.4; 1 while time() < $e; sleep 0.6; }'
    printf 'OSRC::DONE tick-finished\n'
    exit 0
    ;;
  trustmention)
    printf 'OSRC::PROGRESS reading docs\n'
    printf 'The hang happens because agy shows "Trust this folder?" on fresh clones.\n'
    sleep 4
    printf 'OSRC::DONE trust-mention-ok\n'
    exit 0
    ;;
esac
WATCHBIN
chmod +x "$TMP/bin/fake-agy-watch"

_make_gm_job() {
  local name="$1" cwd="$2"
  mkdir -p "$TMP/jobs/$name" "$cwd"
  printf '{"verb":"edit","lane":"gm","cwd":"%s"}\n' "$cwd" > "$TMP/jobs/$name/meta.json"
}

# 3a. Live by CPU activity (silent > OSRC_NOINIT_SECS=8, finishes at ~12s)
_make_gm_job "gm-cpu" "$TMP/wt-cpu"
OSRC_NOINIT_SECS=8 _supervise "$TMP/jobs/gm-cpu" 20 30 30 -- "$TMP/bin/fake-agy-watch" cpu >/dev/null 2>&1
rc=$?; st="$(cat "$TMP/jobs/gm-cpu/status" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$st" = "done" ]; then
  ok "watchdog keeps silent headless agy alive via CPU activity past no-init"
else
  bad "watchdog killed CPU-active agy (rc=$rc status=$st reason=$(cat "$TMP/jobs/gm-cpu/reason" 2>/dev/null))"
fi

# 3b. Live by worktree file writes (silent > OSRC_NOINIT_SECS=8, finishes at ~12s)
_make_gm_job "gm-fs-wt" "$TMP/wt-fs"
OSRC_NOINIT_SECS=8 OSRC_CPU_LIVENESS=0 _supervise "$TMP/jobs/gm-fs-wt" 20 30 30 -- "$TMP/bin/fake-agy-watch" fs "$TMP/wt-fs" >/dev/null 2>&1
rc=$?; st="$(cat "$TMP/jobs/gm-fs-wt/status" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$st" = "done" ]; then
  ok "watchdog keeps silent headless agy alive via worktree file writes past no-init"
else
  bad "watchdog killed worktree-writing agy (rc=$rc status=$st reason=$(cat "$TMP/jobs/gm-fs-wt/reason" 2>/dev/null))"
fi

# 3c. Live by job-dir file writes (silent > OSRC_NOINIT_SECS=8, finishes at ~12s)
_make_gm_job "gm-fs-jd" "$TMP/wt-jd"
OSRC_NOINIT_SECS=8 OSRC_CPU_LIVENESS=0 _supervise "$TMP/jobs/gm-fs-jd" 20 30 30 -- "$TMP/bin/fake-agy-watch" fs "$TMP/jobs/gm-fs-jd" >/dev/null 2>&1
rc=$?; st="$(cat "$TMP/jobs/gm-fs-jd/status" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$st" = "done" ]; then
  ok "watchdog keeps silent headless agy alive via job-dir file writes past no-init"
else
  bad "watchdog killed job-dir-writing agy (rc=$rc status=$st reason=$(cat "$TMP/jobs/gm-fs-jd/reason" 2>/dev/null))"
fi

# From here the recorded reason proves which limit fired; elapsed time is only printed, since a busy
# computer stretches it.
# 3d. Truly dead agy job is caught at no-init
_make_gm_job "gm-dead" "$TMP/wt-dead"
t0=$(date +%s)
OSRC_NOINIT_SECS=3 _supervise "$TMP/jobs/gm-dead" 20 30 25 -- "$TMP/bin/fake-agy-watch" dead >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 )); st="$(cat "$TMP/jobs/gm-dead/status" 2>/dev/null)"; rsn="$(cat "$TMP/jobs/gm-dead/reason" 2>/dev/null)"
if [ "$rc" -eq 125 ] && [ "$st" = "wedged" ] && grep -q '^no-init:' <<<"$rsn"; then
  ok "watchdog still catches a truly dead headless agy job (${elapsed}s)"
else
  bad "watchdog missed truly dead agy (rc=$rc elapsed=$elapsed status=$st reason=$rsn)"
fi

# Once initialized, the watchdog's own poll must never count as filesystem progress.
_make_gm_job gm-stuck "$TMP/wt-stuck"
( OSRC_HOME="$TMP"; OSRC_CPU_LIVENESS=0 OSRC_FS_PROGRESS=1 _supervise "$TMP/jobs/gm-stuck" 1 4 20 -- "$TMP/bin/fake-agy-watch" stuck ) >/dev/null 2>&1
rc=$?
if [ "$rc" = 125 ] && grep -qx stall-kill "$TMP/jobs/gm-stuck/reason" && [ ! -e "$TMP/jobs/gm-stuck/quiet.json" ]; then
  ok "silent initialized Gemini job reaches the stall kill"
else
  bad "Gemini stall kill missed (rc=$rc reason=$(cat "$TMP/jobs/gm-stuck/reason"))"
fi

# 3e. Trust prompt fallback detector aborts fast instead of hanging
_make_gm_job "gm-trust" "$TMP/wt-trust"
t0=$(date +%s)
OSRC_NOINIT_SECS=20 _supervise "$TMP/jobs/gm-trust" 20 30 25 -- "$TMP/bin/fake-agy-watch" trustprompt >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 )); st="$(cat "$TMP/jobs/gm-trust/status" 2>/dev/null)"; rsn="$(cat "$TMP/jobs/gm-trust/reason" 2>/dev/null)"
if [ "$rc" -eq 3 ] && [ "$st" = "permission-blocked" ] && [ "$rsn" = "permission-blocked:agy-trust-prompt" ]; then
  ok "watchdog fast-fails if agy emits a workspace trust prompt (${elapsed}s)"
else
  bad "watchdog did not fast-fail on trust prompt (rc=$rc elapsed=$elapsed status=$st reason=$rsn)"
fi

# 3f. A3 negative case: a healthy job that mentions the trust-prompt phrase after OSRC::PROGRESS survives
_make_gm_job "gm-trust-mention" "$TMP/wt-trust-mention"
OSRC_NOINIT_SECS=20 _supervise "$TMP/jobs/gm-trust-mention" 20 30 25 -- "$TMP/bin/fake-agy-watch" trustmention >/dev/null 2>&1
rc=$?; st="$(cat "$TMP/jobs/gm-trust-mention/status" 2>/dev/null)"; rsn="$(cat "$TMP/jobs/gm-trust-mention/reason" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$st" = "done" ]; then
  ok "A3: healthy agy job mentioning trust-prompt phrase after OSRC::PROGRESS survives"
else
  bad "A3: healthy agy job mentioning trust-prompt phrase was killed (rc=$rc status=$st reason=$rsn)"
fi

# 3g. Non-agy lane: a slow CPU trickle spread across polls does not hold off the stall kill
mkdir -p "$TMP/jobs/cc-tick" "$TMP/wt-cc-tick"
printf '{"verb":"edit","lane":"cc","cwd":"%s"}\n' "$TMP/wt-cc-tick" > "$TMP/jobs/cc-tick/meta.json"
t0=$(date +%s)
unset _last_cpu
OSRC_CPU_LIVENESS_MIN=150 _supervise "$TMP/jobs/cc-tick" 2 8 40 -- "$TMP/bin/fake-agy-watch" tick >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 )); rsn="$(cat "$TMP/jobs/cc-tick/reason" 2>/dev/null)"
if [ "$rc" -eq 125 ] && [ "$rsn" = "stall-kill" ]; then
  ok "non-agy delegate with a sub-threshold CPU trickle is stall-killed on time (${elapsed}s)"
else
  bad "non-agy CPU trickle held off the stall kill (rc=$rc elapsed=$elapsed reason=$rsn)"
fi

waits="$(unset OSRC_AGY_PRINT_TIMEOUT OSRC_JOB_DIR; _agy_print_wait; OSRC_JOB_DIR=x _agy_print_wait; OSRC_JOB_DIR=x OSRC_AGY_PRINT_TIMEOUT=7m _agy_print_wait)"
[ "$waits" = $'5m\n30m\n7m' ] && ok "a supervised job gives agy thirty minutes, a terminal five, a setting wins" || bad "agy wait: $waits"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
