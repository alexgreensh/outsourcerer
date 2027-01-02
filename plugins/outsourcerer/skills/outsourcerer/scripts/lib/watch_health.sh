# shellcheck shell=bash
# A loop can own the lock before it has finished a single tick. Only success proves coverage.
_ws_recent() {
  local t age
  t="$(_sv_num "$(cat "$1" 2>/dev/null)" 0)"
  [ "$t" -gt 0 ] || return 1
  age=$(( $(_sv_now) - t ))
  [ "$age" -ge 0 ] && [ "$age" -le "$(_ws_stale)" ]
}

_ws_main() {
  local r; r="$(_ws_root)"
  [ -d "$r/.main" ] || return 0
  OSRC_NOW="$(_sv_now)" python3 -I -B "$(dirname "${BASH_SOURCE[0]}")/watch_main.py" "$1" "$OSRC_HOME"
}

_ws_cycle() {
  local r rc=0; r="$(_ws_root)"
  _sv_now > "$r/alive" || return 1
  _quiet_timeout="$1" _quiet_run watcher "${iv:-30}" _sv_bounded "$1" _ws_tick || rc=$?
  _ws_mine "$r/run.lock" && [ ! -e "$r/stopping" ] || return 1
  if [ "$rc" = 0 ]; then
    _sv_now > "$r/run.lock/ok.tmp" && mv -f "$r/run.lock/ok.tmp" "$r/run.lock/ok" || return 1
  else
    rm -f "$r/run.lock/ok"
    _ws_log "tick failed or timed out (rc $rc)"
  fi
}

_ws_health() {
  local r launcher running
  r="$(_ws_root)"
  launcher="$(sed -n 's/^# script: //p' "$r/launch" 2>/dev/null)"
  running="$(cat "$r/run.lock/script" 2>/dev/null)"
  if [ -e "$r/stopping" ]; then
    _ws_state=uninstalled
  elif { [ -e "$OSRC_HOME" ] && [ ! -w "$OSRC_HOME" ]; } ||
       { [ -e "$r" ] && { [ ! -d "$r" ] || [ ! -w "$r" ]; }; }; then
    _ws_state=broken
  elif [ -f "$r/installed" ] && { [ ! -f "$launcher" ] || [ ! -r "$r/env" ] || ! _ws_follows "$launcher"; }; then
    _ws_state=broken
  elif [ ! -f "$r/installed" ] && [ ! -d "$r/run.lock" ]; then
    _ws_state=absent
  elif [ -z "$1" ] || [ -z "$running" ] || { [ -n "$launcher" ] && [ "$running" != "$launcher" ]; } ||
       ! _ws_recent "$r/run.lock/ok"; then
    _ws_state=stale
  else
    _ws_state=running
  fi
}

_ws_daily_hint() {
  local d="$OSRC_HOME/watcher-hint" day f cmd="$SCRIPT_PATH"
  [ ! -f "$(_ws_root)/installed" ] || return 0
  day="$(date +%Y-%m-%d)" || return 0
  mkdir -p "$d" 2>/dev/null && ( set -C; : > "$d/.daily-$day" ) 2>/dev/null || return 0
  _ws_install_path "$cmd" || cmd=outsourcerer.sh
  for f in "$d"/.daily-*; do [ "$f" = "$d/.daily-$day" ] || rm -f "$f"; done
  printf 'Watcher not installed. To flag waiting sessions and watch lanes, run %s watcher install from the installed plugin.\n' "$(_osrc_q "$cmd")"
}

# Never pin or follow a Git checkout, including a symlink from the plugin cache into a worktree.
# People keep ~ or ~/.claude itself in Git: a .git there says nothing about the plugin inside it.
_ws_install_path() {
  case "$1" in */.outsourcerer/worktrees/*|*$'\n'*) return 1 ;; esac
  python3 -I -c 'from pathlib import Path
import sys
p = Path(sys.argv[1]).resolve()
home = Path.home().resolve()
bad = ".outsourcerer/worktrees/" in p.as_posix()
for d in p.parents:
    if d == home or (d.parent == home and d.name.startswith(".")):
        break
    bad = bad or (d / ".git").exists()
sys.exit(int(bad))' "$1"
}
