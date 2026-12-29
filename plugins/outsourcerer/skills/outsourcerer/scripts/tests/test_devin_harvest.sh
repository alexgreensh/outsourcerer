#!/usr/bin/env bash
# test_devin_harvest.sh: the Devin lean-HOME overlay hands a job's writes back to the real HOME
# without losing data (torture H12, lib/devin-mcp.sh _dv_overlay_harvest). A job rewrites files the
# way real tools do (tmp + rename over the overlay's symlink) while the user keeps editing their HOME.
# Harvest must never replace a dotfile symlink with a plain file, never overwrite a file the user
# changed after the job started, and must keep Devin's own config.json writes (token refresh) with
# the user's MCP servers intact.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/test-dvharv.XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state"
unset OSRC_SESSION_MCP OSRC_DEVIN_MCP_SOURCES
have() { command -v "$1" >/dev/null 2>&1; }; die() { echo "DIE $*"; exit 9; }
. "$HERE/../lib/agy-launch.sh"; . "$HERE/../lib/devin-mcp.sh"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

mkdir -p "$HOME/dotfiles" "$HOME/.config/devin"
printf '[user]\n\tname = Real\n' > "$HOME/dotfiles/gitconfig"
ln -s dotfiles/gitconfig "$HOME/.gitconfig"
printf 'orig-npmrc\n' > "$HOME/.npmrc"            # user edits this during the job
printf 'orig-yarnrc\n' > "$HOME/.yarnrc"          # nobody but the job touches this
printf 'orig-zshrc\n' > "$HOME/dotfiles/zshrc"; ln -s dotfiles/zshrc "$HOME/.zshrc"   # user edits through the link
printf '{"mcpServers":{"x":{"command":"wa"}},"token":"T1"}\n' > "$HOME/.config/devin/config.json"
printf '{"numStartups":1,"mcpServers":{"cj":{}}}\n' > "$HOME/.claude.json"
cp "$HOME/.claude.json" "$TMP/cj.orig"

_dv_lean_home_build 2>/dev/null || { echo "FAIL: overlay build"; exit 1; }
S="$DV_STAGED_HOME"
# --- the job (tmp + rename, as editors, git and npm do) ---------------------------------------------
{ cat "$S/.gitconfig"; echo "[jobedit]"; } > "$S/.gc.tmp"; mv "$S/.gc.tmp" "$S/.gitconfig"
printf 'job-npmrc\n' > "$S/.npmrc.tmp"; mv "$S/.npmrc.tmp" "$S/.npmrc"
printf 'job-yarnrc\n' > "$S/.yarnrc.tmp"; mv "$S/.yarnrc.tmp" "$S/.yarnrc"
printf 'job-zshrc\n' > "$S/.zshrc.tmp"; mv "$S/.zshrc.tmp" "$S/.zshrc"
printf '{"token":"T2-refreshed"}\n' > "$S/.config/devin/config.json.tmp"; mv "$S/.config/devin/config.json.tmp" "$S/.config/devin/config.json"
printf 'new\n' > "$S/.job-made"
# --- the user, meanwhile, in the real HOME ---------------------------------------------------------
printf 'user-edit-during-job\n' > "$HOME/.npmrc"
printf 'user-zshrc\n' > "$HOME/dotfiles/zshrc"
printf '{"numStartups":2,"mcpServers":{"cj":{}}}\n' > "$HOME/.claude.json"; cp "$HOME/.claude.json" "$TMP/cj.orig"

_dv_lean_home_cleanup "$S" 2>"$TMP/warn"; rm -f "$S.pid"

[ -L "$HOME/.gitconfig" ] && ok "a dotfile symlink stays a symlink after the job rewrote it" || bad "~/.gitconfig symlink was replaced by a plain file"
grep -q jobedit "$HOME/dotfiles/gitconfig" && ok "the job's edit lands in the symlink's target" || bad "job's .gitconfig edit lost: $(cat "$HOME/dotfiles/gitconfig")"
[ "$(cat "$HOME/.npmrc")" = user-edit-during-job ] && ok "a file the user changed after the job started is not overwritten" || bad "user's concurrent .npmrc edit overwritten: $(cat "$HOME/.npmrc")"
grep -rqs job-npmrc "$OSRC_HOME/dv-jobs" && grep -q '\.npmrc' "$TMP/warn" && ok "the job's conflicting .npmrc is kept and reported, not dropped" || bad "job's .npmrc version lost or unreported"
[ -L "$HOME/.zshrc" ] && [ "$(cat "$HOME/dotfiles/zshrc")" = user-zshrc ] && ok "a symlink target the user edited during the job is not overwritten" || bad "user's zshrc edit through the link lost"
[ -f "$HOME/.yarnrc" ] && [ ! -L "$HOME/.yarnrc" ] && [ "$(cat "$HOME/.yarnrc")" = job-yarnrc ] && ok "an untouched file takes the job's rewrite" || bad ".yarnrc: $(cat "$HOME/.yarnrc")"
[ "$(jq -r .token "$HOME/.config/devin/config.json" 2>/dev/null)" = T2-refreshed ] && ok "Devin's own config.json write (token refresh) reaches the real HOME" || bad "Devin config.json write dropped: $(cat "$HOME/.config/devin/config.json")"
[ "$(jq -c .mcpServers "$HOME/.config/devin/config.json" 2>/dev/null)" = '{"x":{"command":"wa"}}' ] && ok "the user's MCP servers survive the config.json harvest" || bad "MCP servers lost from devin config: $(cat "$HOME/.config/devin/config.json")"
cmp -s "$HOME/.claude.json" "$TMP/cj.orig" && ok "a stripped config the job did not touch keeps the user's concurrent edit byte-identical" || bad ".claude.json changed: $(cat "$HOME/.claude.json")"
[ "$(cat "$HOME/.job-made" 2>/dev/null)" = new ] && ok "a new file the job made is moved back" || bad "job's new file lost"
[ ! -e "$S" ] && ok "the overlay is removed" || bad "overlay left: $(ls -A "$S")"

# --- the user edits Devin's config.json during a job that also rewrites it ---------------------------
_dv_lean_home_build 2>/dev/null || { echo "FAIL: overlay build 2"; exit 1; }
S="$DV_STAGED_HOME"
printf '{"token":"T3-job"}\n' > "$S/.config/devin/config.json"
printf '{"mcpServers":{"x":{"command":"wa"},"y":{}},"token":"T-user"}\n' > "$HOME/.config/devin/config.json"
_dv_lean_home_cleanup "$S" 2>"$TMP/warn2"; rm -f "$S.pid"
[ "$(jq -r .token "$HOME/.config/devin/config.json")" = T-user ] && [ "$(jq -c '.mcpServers|keys' "$HOME/.config/devin/config.json")" = '["x","y"]' ] \
  && ok "a config.json the user changed during the job is not overwritten" || bad "user's devin config overwritten: $(cat "$HOME/.config/devin/config.json")"
grep -rqs T3-job "$OSRC_HOME/dv-jobs" && grep -q 'config.json' "$TMP/warn2" && ok "the job's conflicting config.json is kept and reported" || bad "job's config.json lost or unreported"
[ ! -e "$S" ] && ok "the conflicting overlay is still removed" || bad "overlay 2 left: $(ls -A "$S")"

# A sibling sweep took the entry after the existence check but before our mv.
S="$OSRC_HOME/dv-jobs/home.race"
mkdir -p "$S"
echo delivered > "$S/.race"
( mv() { command mv "$@"; return 1; }
  _dv_overlay_harvest "$S" "$HOME" "" ) 2>"$TMP/race.err" &&
  [ ! -s "$TMP/race.err" ] && [ ! -e "$S" ] && [ "$(cat "$HOME/.race")" = delivered ] &&
  ok "an already returned file is quiet" || bad "spurious file warning: $(cat "$TMP/race.err")"

# mv -n can succeed without moving anything. Preserve both versions, even on a later sweep.
mkdir -p "$S"
echo staged > "$S/.late"
( mv() { if [ "${3:-}" = "$HOME/.late" ]; then echo concurrent > "$HOME/.late"; fi; command mv "$@"; }
  _dv_overlay_harvest "$S" "$HOME" "" ) 2>"$TMP/late.err"
rc=$?; parked="$OSRC_HOME/dv-jobs/kept/home.race/.late"
[ "$rc" -eq 1 ] && [ "$(cat "$parked")" = staged ] && [ "$(cat "$HOME/.late")" = concurrent ] &&
  grep -qF "$parked" "$TMP/late.err" && ok "a late HOME write survives and the job copy is reported" ||
  bad "late HOME write or job copy lost"
mkdir -p "$S"
echo another > "$S/.late"
if _dv_overlay_harvest "$S" "$HOME" "" 2>"$TMP/kept.err"; then
  bad "a real parking failure must fail cleanup"
elif [ "$(cat "$S/.late")" = another ] && [ "$(cat "$parked")" = staged ] && grep -qF "kept $S/.late" "$TMP/kept.err"; then
  ok "a parking collision preserves both job copies and reports the leftover"
else
  bad "parking collision lost or misreported a job copy"
fi

echo "test_devin_harvest: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
