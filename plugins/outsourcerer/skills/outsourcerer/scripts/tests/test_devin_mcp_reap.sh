#!/usr/bin/env bash
# test_devin_mcp_reap.sh: Devin jobs start only the MCP servers they declare (D8, lib/devin-mcp.sh).
# A stub devin records the HOME and MCP config it saw. Driven through the real delegate(): the job
# gets a lean MCP set, auth and config survive, the overlay is cleaned up. (Reaping leftover
# children is not in this slice.)
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
LIB="$HERE/../lib/devin-mcp.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
for b in bash /bin/bash; do "$b" -n "$LIB" || { echo "FAIL: $b -n lib/devin-mcp.sh"; exit 1; }; done

TMP="$(mktemp -d "${TMPDIR%/}/test-dvmcp.XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
export HOME="$TMP/home" OSRC_HOME="$TMP/state"
mkdir -p "$HOME/.config/devin/skills" "$HOME/.codeium/windsurf" "$HOME/.claude/agents" "$HOME/.local/share/devin" \
         "$OSRC_HOME/disk-policy" "$TMP/bin" "$TMP/cap"
trap 'rm -rf "$TMP"' EXIT
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
export OSRC_FLEET_SUPERVISION=0 OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_DISK_PAUSE_GB=0
unset OSRC_SESSION_MCP OSRC_DEVIN_MCP_SOURCES OSRC_JOB_DIR CLAUDE_CODE_SESSION_ID OSRC_TASK_SHAPE OSRC_TASK_CHECK_PERM

# The real HOME's MCP sources, as devin 3000.x reads them.
printf '{"mcpServers":{"whatsapp":{"command":"wa"},"tavily":{"command":"tv"}}}\n' > "$HOME/.config/devin/mcp_config.json"
printf '{"org_id":"o1","mcpServers":{"incfg":{"command":"c"}}}\n' > "$HOME/.config/devin/config.json"
printf '{"mcpServers":{"brightdata":{"command":"bd"}}}\n' > "$HOME/.codeium/windsurf/mcp_config.json"
printf '{"numStartups":3,"mcpServers":{"cj":{"command":"x"}},"projects":{"/p":{"mcpServers":{"pj":{"command":"y"}},"k":1}}}\n' > "$HOME/.claude.json"
printf '{"theme":"dark"}\n' > "$HOME/.claude/settings.json"
printf 'cred\n' > "$HOME/.local/share/devin/credentials.toml"
printf '[user]\n\tname = t\n' > "$HOME/.gitconfig"
cp "$HOME/.config/devin/mcp_config.json" "$TMP/mcp.orig"; cp "$HOME/.claude.json" "$TMP/cj.orig"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# Stub devin: records what it saw and writes a new file into ~/.claude (a real write the overlay
# must hand back), then exits.
cat > "$TMP/bin/devin" <<'EOF'
#!/bin/sh
[ "${1:-}" = auth ] && { echo "Logged in"; exit 0; }
case " $* " in *" -p "*) ;; *) exit 0 ;; esac
C="$DV_CAP"
printf '%s\n' "$HOME" > "$C/home"
cat "$HOME/.config/devin/mcp_config.json" > "$C/mcp" 2>/dev/null || echo MISSING > "$C/mcp"
for f in .config/devin/config.json .codeium/windsurf/mcp_config.json .claude.json .claude/settings.json; do
  if [ -f "$HOME/$f" ]; then jq -c '[.mcpServers, .projects["/p"].mcpServers]' "$HOME/$f"; else echo none; fi
done > "$C/others"
[ -f "$HOME/.local/share/devin/credentials.toml" ] && echo AUTH=OK > "$C/auth" || echo AUTH=MISSING > "$C/auth"
[ -f "$HOME/.gitconfig" ] && echo GIT=OK >> "$C/auth"
jq -r .org_id "$HOME/.config/devin/config.json" >> "$C/auth" 2>/dev/null
echo new > "$HOME/.claude/agents/made-by-job.md"
[ -n "${DV_EXIT:-}" ] && exit "$DV_EXIT"
echo done
EOF
chmod +x "$TMP/bin/devin"
export PATH="$TMP/bin:$PATH" DV_CAP="$TMP/cap"

DLIB="$TMP/delegate.sh"
ln -s "$HERE/../lib" "$TMP/lib"   # the copy looks for lib/ beside itself
sed '/^[[:space:]]*main "\$@"[[:space:]]*$/d' "$SRC" > "$TMP/osrc-src.sh"
cat > "$DLIB" <<EOF
OUTSOURCERER_DEPTH=0; source "$TMP/osrc-src.sh" >/dev/null 2>&1
for m in "$HERE"/../lib/*.sh; do [ -r "\$m" ] && . "\$m"; done
PROVIDER=devin
EOF
run_dv() {   # <env assignments...> -> runs one Devin job through delegate(), rc in $TMP/rc
  rm -f "$TMP/cap"/*
  env "$@" bash -c ". '$DLIB'; OSRC_SPEND_OK=1 OSRC_DEVIN_EDIT_NOTE=0 delegate accept-edits '' -m swe 'fix it'" > "$TMP/dv.out" 2>&1
  echo $? > "$TMP/rc"
}

# --- 1. default: lean home, no MCP servers ---------------------------------------------------------
run_dv
[ "$(cat "$TMP/rc")" = 0 ] && ok "delegate ran the stub devin (rc 0)" || { bad "delegate rc=$(cat "$TMP/rc")"; tail -20 "$TMP/dv.out"; }
case "$(cat "$TMP/cap/home" 2>/dev/null)" in "$OSRC_HOME"/dv-jobs/home.*) ok "devin ran with a private HOME overlay" ;; *) bad "devin HOME was $(cat "$TMP/cap/home" 2>/dev/null)" ;; esac
[ "$(jq -c .mcpServers "$TMP/cap/mcp" 2>/dev/null)" = '{}' ] && ok "default job sees no MCP servers in its devin config" || bad "default MCP config: $(cat "$TMP/cap/mcp")"
[ "$(tr -d '\n' < "$TMP/cap/others")" = '[null,null][null,null][null,null][null,null]' ] \
  && ok "every other MCP source devin reads (config.json, windsurf, .claude.json incl. projects, claude settings) is stripped" \
  || bad "other sources leaked servers: $(cat "$TMP/cap/others")"
[ "$(tr '\n' ' ' < "$TMP/cap/auth")" = 'AUTH=OK GIT=OK o1 ' ] && ok "auth, git config and non-MCP devin settings still reach the job" || bad "overlay lost config: $(cat "$TMP/cap/auth")"
[ -z "$(ls "$OSRC_HOME/dv-jobs" 2>/dev/null)" ] && ok "overlay home and its pid file removed after the job" || bad "left in dv-jobs: $(ls "$OSRC_HOME/dv-jobs")"
[ -f "$HOME/.claude/agents/made-by-job.md" ] && ok "a file the job wrote under ~/.claude was moved back to the real HOME" || bad "job's write was lost"
cmp -s "$HOME/.config/devin/mcp_config.json" "$TMP/mcp.orig" && cmp -s "$HOME/.claude.json" "$TMP/cj.orig" \
  && ok "the real MCP config files are unchanged" || bad "real MCP config was modified"

# --- 2. failing job keeps its status and still cleans up ----------------------------------------------
run_dv DV_EXIT=3
[ "$(cat "$TMP/rc")" = 3 ] && ok "a failing devin keeps its exit status (3)" || bad "failing devin rc=$(cat "$TMP/rc")"
[ -z "$(ls "$OSRC_HOME/dv-jobs" 2>/dev/null)" ] && ok "a failing job's overlay is removed too" || bad "failing job left: $(ls "$OSRC_HOME/dv-jobs")"

# --- 3. --with mcp=a,b declares exactly those servers -------------------------------------------------
rm -f "$TMP/cap"/*
env bash -c ". '$DLIB'; OSRC_SPEND_OK=1 OSRC_DEVIN_EDIT_NOTE=0 delegate accept-edits '' -m swe --with mcp=whatsapp,brightdata 'fix it'" > "$TMP/dv.out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(jq -c '.mcpServers|keys' "$TMP/cap/mcp" 2>/dev/null)" = '["brightdata","whatsapp"]' ] \
  && ok "--with mcp=whatsapp,brightdata gives the job exactly those servers (resolved across devin + windsurf)" \
  || { bad "declared MCP set wrong (rc=$rc): $(cat "$TMP/cap/mcp" 2>/dev/null)"; tail -5 "$TMP/dv.out"; }
rm -f "$TMP/cap"/*
env bash -c ". '$DLIB'; OSRC_SPEND_OK=1 delegate accept-edits '' -m swe --with mcp=nosuch 'fix it'" > "$TMP/dv.out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && [ ! -f "$TMP/cap/home" ] && grep -q 'nosuch' "$TMP/dv.out" \
  && ok "an unknown --with mcp= server fails the dispatch before devin starts" || bad "unknown server dispatched (rc=$rc)"

# --- 4. OSRC_SESSION_MCP=full keeps today's behaviour; a bad value refuses -------------------------------
run_dv OSRC_SESSION_MCP=full
[ "$(cat "$TMP/cap/home" 2>/dev/null)" = "$HOME" ] && [ "$(jq -c '.mcpServers|keys' "$TMP/cap/mcp")" = '["tavily","whatsapp"]' ] \
  && ok "OSRC_SESSION_MCP=full runs devin on the real HOME with the full MCP set" || bad "full mode: home=$(cat "$TMP/cap/home" 2>/dev/null)"
run_dv OSRC_SESSION_MCP=bogus
[ "$(cat "$TMP/rc")" != 0 ] && [ ! -f "$TMP/cap/home" ] && ok "an unknown OSRC_SESSION_MCP value refuses to launch" || bad "bogus mode launched"

# --- 5. an overlay left by a killed job is swept at the next launch; a live one is kept ----------------
mkdir -p "$OSRC_HOME/dv-jobs/home.dead1/.config" "$OSRC_HOME/dv-jobs/home.live1"
ln -s "$HOME/.gitconfig" "$OSRC_HOME/dv-jobs/home.dead1/.gitconfig"
sh -c 'exit 0' & deadpid=$!; wait "$deadpid"
echo "$deadpid" > "$OSRC_HOME/dv-jobs/home.dead1.pid"; echo "$$" > "$OSRC_HOME/dv-jobs/home.live1.pid"
run_dv
[ ! -e "$OSRC_HOME/dv-jobs/home.dead1" ] && [ ! -e "$OSRC_HOME/dv-jobs/home.dead1.pid" ] && ok "a dead job's overlay is swept" || bad "dead overlay kept"
[ -d "$OSRC_HOME/dv-jobs/home.live1" ] && ok "a live job's overlay is left alone" || bad "sweep removed a live overlay"
[ -f "$HOME/.gitconfig" ] && ok "sweeping never touches the real HOME" || bad "real .gitconfig gone"

# --- 5b. a parallel launch's sweep never takes an overlay that is still being built (torture CRC1) ---
rm -rf "$OSRC_HOME/dv-jobs"
( . "$DLIB"; _dv_lean_home_build 2>/dev/null; echo "$DV_STAGED_HOME" > "$TMP/building"
  ( _dv_sweep_dead_homes )
  [ -d "$DV_STAGED_HOME" ] && [ -f "$DV_STAGED_HOME/.claude.json" ] && echo kept > "$TMP/building.r" || echo gone > "$TMP/building.r"
  _dv_lean_home_cleanup "$DV_STAGED_HOME"; rm -f "$DV_STAGED_HOME.pid" ) >/dev/null 2>&1
[ "$(cat "$TMP/building.r" 2>/dev/null)" = kept ] && ok "a sibling launch's sweep leaves an overlay that is mid-build alone" || bad "sibling sweep removed a mid-build overlay"
mkdir -p "$OSRC_HOME/dv-jobs/home.nopid1"
( . "$DLIB"; _dv_sweep_dead_homes ) >/dev/null 2>&1
[ -d "$OSRC_HOME/dv-jobs/home.nopid1" ] && ok "a fresh overlay with no pid file yet is not swept" || bad "fresh pid-less overlay swept"
rm -rf "$OSRC_HOME/dv-jobs"

# A second sweep may already have returned a whole directory and removed the root.
S="$OSRC_HOME/dv-jobs/home.raced"
mkdir -p "$S/work"; echo saved > "$S/work/note"
( . "$DLIB"
  _agy_move_back() { mv "$1" "$2" && rmdir "$S"; return 1; }
  _dv_lean_home_cleanup "$S" ) 2>"$TMP/raced.err" &&
  [ ! -s "$TMP/raced.err" ] && [ "$(cat "$HOME/work/note")" = saved ] &&
  ok "a completed sibling sweep is quiet" || bad "warning after directory returned: $(cat "$TMP/raced.err")"

# --- 6. wiring ----------------------------------------------------------------------------------------
grep -q '_osrc_dv_job "$_dverr"' "$SRC" && ok "delegate runs devin through _osrc_dv_job" || bad "delegate does not use _osrc_dv_job"

echo "test_devin_mcp_reap: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
