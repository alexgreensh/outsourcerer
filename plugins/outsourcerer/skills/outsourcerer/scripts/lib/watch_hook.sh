# shellcheck shell=bash
# lib/watch_hook.sh: the Claude Code prompt hooks (hooks/hooks.json runs this file).
# No stdout or decision, even on failure. Leave stdin exclusively to the JSON reader.
# Sourced by the engine as a library, it only defines a function: an exit here would end every command.
_watch_hook_main() { # [clear]
  local home="${OSRC_HOME:-$HOME/.outsourcerer}"
  [ -f "$home/watchsvc/installed" ] || [ -f "$home/watchsvc/run.lock/pid" ] || return 0
  if [ "${1:-}" = clear ]; then
    [ -d "$home/watchsvc/.main" ] || return 0
    if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ ! -f "$home/watchsvc/.main/$CLAUDE_CODE_SESSION_ID.json" ]; then return 0; fi
  fi
  python3 -I -B "${BASH_SOURCE[0]%/*}/watch_main.py" hook "$home" >/dev/null 2>&1 || return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then _watch_hook_main "$@"; exit 0; fi
