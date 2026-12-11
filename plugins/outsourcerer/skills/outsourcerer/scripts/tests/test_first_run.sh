#!/usr/bin/env bash
# First run: `install-cli` puts a bare `outsourcerer` launcher on PATH that resolves the newest live
# plugin copy at run time and never overwrites a file it did not write; the first `brief` prints a
# one-time hello that offers a free read-only first job before the driving-mode question.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
. "$HERE/lib_scratch.sh" || exit 1
E="$(mktemp -d)"; E="$(cd "$E" && pwd -P)"; trap 'rm -rf "$E"' EXIT
export HOME="$E/home" OSRC_HOME="$E/state" GIT_CEILING_DIRECTORIES="$E"; unset CLAUDE_CONFIG_DIR OUTSOURCERER_SCRIPT
mkdir -p "$HOME" "$E/bin" "$E/work"
pass=0; fail=0; ok() { echo "PASS: $1"; pass=$((pass+1)); }; bad() { echo "FAIL: $1"; fail=$((fail+1)); }
BIN="$HOME/.local/bin"; W="$BIN/outsourcerer"
CACHE="$HOME/.claude/plugins/cache/outsourcerer/outsourcerer"
mkver() {   # <version> -> a fake plugin copy whose script prints its version and args
  local d="$CACHE/$1/skills/outsourcerer/scripts"; mkdir -p "$d"
  printf '#!/bin/sh\necho "v%s $*"\n' "$1" > "$d/outsourcerer.sh"; chmod +x "$d/outsourcerer.sh"
}
osrc() { PATH="/usr/bin:/bin:/usr/sbin:/sbin" bash "$SRC" "$@"; }

# ---- 1. resolution: a wrapper baked from a plugin-cache path picks the newest live version ----------
mkver 0.9.0; mkver 0.18.1; mkver 0.10.2
mkdir -p "$BIN"
( OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1; _osrc_launcher_render "$CACHE/0.9.0/skills/outsourcerer/scripts/outsourcerer.sh" ) > "$W"
chmod 755 "$W"
out="$("$W" fleet "a b" 2>&1)"
[ "$out" = "v0.18.1 fleet a b" ] && ok "newest cache version wins by number (0.18.1 > 0.10.2 > 0.9.0), args pass through" || bad "resolution picked: '$out'"
mkver 0.19.0; touch "$CACHE/0.19.0/.orphaned_at"
out="$("$W" x 2>&1)"
[ "$out" = "v0.18.1 x" ] && ok "a version Claude Code marked .orphaned_at is skipped" || bad "orphaned dir used: '$out'"
mkver 0.20.0
out="$("$W" x 2>&1)"
[ "$out" = "v0.20.0 x" ] && ok "a plugin update is picked up with no reinstall" || bad "update missed: '$out'"
out="$(OUTSOURCERER_SCRIPT="$CACHE/0.9.0/skills/outsourcerer/scripts/outsourcerer.sh" "$W" x 2>&1)"
[ "$out" = "v0.9.0 x" ] && ok "OUTSOURCERER_SCRIPT overrides the scan" || bad "override ignored: '$out'"
rm -rf "$HOME/.claude"
out="$("$W" x 2>&1)"; rc=$?
[ "$rc" -eq 127 ] && case "$out" in *"no installed copy found"*) true ;; *) false ;; esac \
  && ok "no copy anywhere: exit 127 with a reinstall hint" || bad "missing copy: rc=$rc out='$out'"
rm -f "$W"

# ---- 2. install-cli writes it, refreshes its own file, refuses anyone else's ----------------------
out="$(osrc install-cli 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -x "$W" ] && ok "install-cli writes an executable launcher into ~/.local/bin" || bad "install failed rc=$rc: $out"
case "$out" in *"not on your PATH yet"*'export PATH='*) ok "install-cli says how to add ~/.local/bin to PATH when it is missing" ;; *) bad "no PATH hint: $out" ;; esac
v="$("$W" --version 2>&1)"
case "$v" in "outsourcerer "[0-9]*) ok "the launcher runs the real script (non-cache install path is used as baked)" ;; *) bad "launcher --version: '$v'" ;; esac
out="$(PATH="$BIN:/usr/bin:/bin" bash "$SRC" install-cli 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && case "$out" in "updated "*) true ;; *) false ;; esac && ok "re-running install-cli refreshes its own launcher" || bad "refresh: rc=$rc $out"
case "$out" in *"not on your PATH"*) bad "PATH hint shown although ~/.local/bin is on PATH" ;; *) ok "no PATH hint when ~/.local/bin is already on PATH" ;; esac
printf '#!/bin/sh\necho mine\n' > "$W"
out="$(osrc install-cli 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(cat "$W")" = "$(printf '#!/bin/sh\necho mine')" ] && ok "a foreign file at the target is refused and left byte-identical" || bad "foreign file: rc=$rc content=$(cat "$W")"
out="$(osrc install-cli remove 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ -f "$W" ] && ok "remove refuses a file it did not write" || bad "remove foreign: rc=$rc"
rm -f "$W"; ln -s /usr/bin/true "$W"
out="$(osrc install-cli 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ -L "$W" ] && [ "$(readlink "$W")" = /usr/bin/true ] && ok "a symlink at the target is refused and left alone" || bad "symlink: rc=$rc"
rm -f "$W"
mkdir -p "$E/mybin"
out="$(osrc install-cli --dir "$E/mybin" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -x "$E/mybin/outsourcerer" ] && [ ! -e "$W" ] && ok "--dir installs into a user-chosen directory" || bad "--dir: rc=$rc $out"
out="$(osrc install-cli remove --dir "$E/mybin" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$E/mybin/outsourcerer" ] && ok "remove deletes its own launcher" || bad "remove own: rc=$rc $out"
left="$(find "$BIN" "$E/mybin" -name '.outsourcerer.install.*' 2>/dev/null)"
[ -z "$left" ] && ok "no temp files left behind" || bad "temp file left behind: $left"

# ---- 2b. hostile install paths: a space works, $(...) / backticks / quotes are data, never code ----
# (torture H9: awk -v ate the %q escapes, so a space gave rc 127 and $(...) ran on every launch)
for name in 'John Smith' 'x$(touch PWNED)y' 'a`touch PWNED`b' "it's \"q\" \\ \$HOME *" "$(printf 'new\nline')"; do
  d="$E/odd/$name/skills/outsourcerer/scripts"; mkdir -p "$d"
  printf '#!/bin/sh\necho "REAL $*"\n' > "$d/outsourcerer.sh"; chmod +x "$d/outsourcerer.sh"
  ob="$E/oddbin"; rm -rf "$ob" "$E/work/PWNED" "$ob/PWNED"; mkdir -p "$ob"
  out="$(cd "$E/work" && OSRC_SOURCED=1 bash -c '. "$1" >/dev/null 2>&1; SCRIPT_PATH="$3"; cmd_install_cli --dir "$2"' _ "$SRC" "$ob" "$d/outsourcerer.sh" 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ -x "$ob/outsourcerer" ] || { bad "install-cli from [$name]: rc=$rc $out"; continue; }
  r="$(cd "$E/work" && "$ob/outsourcerer" go "a b" 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ "$r" = "REAL go a b" ] && ok "launcher baked from [$name] runs that script with args intact" || bad "launcher from [$name]: rc=$rc out='$r'"
  [ ! -e "$E/work/PWNED" ] && [ ! -e "$ob/PWNED" ] && ok "path [$name] is never evaluated as shell code" || bad "path [$name] was executed"
  case "$out" in *"runs: $d/outsourcerer.sh "*) ok "install-cli reports the real path for [$name]" ;; *) bad "runs line for [$name]: $out" ;; esac
  sh -n "$ob/outsourcerer" 2>/dev/null && ok "wrapper for [$name] parses under sh" || bad "wrapper for [$name] has a sh syntax error"
done
rm -rf "$E/odd" "$E/oddbin"

# ---- 3. first-run hello: shown once, before the mode question, offers a free read-only job --------
printf '#!/bin/sh\nexit 0\n' > "$E/bin/agy"; chmod +x "$E/bin/agy"   # keyless Gemini lane present
mkdir -p "$HOME/.gemini/antigravity-cli"; echo tok > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"   # signed in: billing proves "subscription"
b1="$(cd "$E/work" && PATH="$E/bin:/usr/bin:/bin:/usr/sbin:/sbin" OSRC_BRIEF_NO_HEAL=1 bash "$SRC" brief 2>&1)"
case "$b1" in *"welcome to outsourcerer"*) ok "first brief prints the welcome" ;; *) bad "no welcome in first brief: $b1" ;; esac
case "$b1" in *"free first job"*"Gemini (keyless)"*) ok "offers the free first job on the keyless Gemini lane" ;; *) bad "no Gemini first job: $b1" ;; esac
case "$b1" in *"bg --provider gm explore"*) ok "the offered command is a read-only explore on gm" ;; *) bad "first-job command missing: $b1" ;; esac
case "$b1" in *"--spend-ok"*"refuses"*) ok "says no --spend-ok is passed" ;; *) bad "spend wording missing" ;; esac
case "$b1" in *"--spend-ok"*"bg --provider"*) bad "offered command carries --spend-ok" ;; *) true ;; esac
case "$b1" in *"install-cli"*) ok "offers install-cli when no launcher exists" ;; *) bad "no install-cli offer: $b1" ;; esac
w="$(printf '%s\n' "$b1" | grep -n 'welcome to outsourcerer' | cut -d: -f1)"; m="$(printf '%s\n' "$b1" | grep -n 'driving mode' | head -1 | cut -d: -f1)"
[ -n "$w" ] && [ -n "$m" ] && [ "$w" -lt "$m" ] && ok "the hello comes before the driving-mode question" || bad "order: welcome@$w mode@$m"
[ -f "$OSRC_HOME/first-run-shown" ] && ok "marker written" || bad "no marker"
b2="$(cd "$E/work" && PATH="$E/bin:/usr/bin:/bin:/usr/sbin:/sbin" OSRC_BRIEF_NO_HEAL=1 bash "$SRC" brief 2>&1)"
case "$b2" in *"welcome to outsourcerer"*) bad "welcome shown a second time" ;; *) ok "second brief does not repeat the welcome" ;; esac
case "$b2" in *"outsourcerer session brief"*) ok "second brief still prints the normal brief" ;; *) bad "brief body missing" ;; esac
rm -f "$OSRC_HOME/first-run-shown" "$E/bin/agy"
osrc install-cli >/dev/null 2>&1
b3="$(cd "$E/work" && PATH="/usr/bin:/bin:/usr/sbin:/sbin" OSRC_BRIEF_NO_HEAL=1 bash "$SRC" brief 2>&1)"
case "$b3" in *"no free helper found yet"*) ok "no free lane: names what to add instead of inventing a job" ;; *) bad "no-lane wording: $b3" ;; esac
case "$b3" in *"bg --provider"*) bad "offered a job with no free lane" ;; *) ok "no job offered without a free lane" ;; esac
case "$b3" in *"install-cli"*) bad "install-cli offered although the launcher is installed" ;; *) ok "no install-cli offer once the launcher exists" ;; esac
rm -f "$OSRC_HOME/first-run-shown"
b4="$(cd "$E/work" && OSRC_FIRST_RUN=0 PATH="/usr/bin:/bin" OSRC_BRIEF_NO_HEAL=1 bash "$SRC" brief 2>&1)"
case "$b4" in *"welcome to outsourcerer"*) bad "OSRC_FIRST_RUN=0 ignored" ;; *) ok "OSRC_FIRST_RUN=0 turns the hello off" ;; esac

echo; echo "first run: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
