# shellcheck shell=bash
# No stdout or decision, even on failure. Leave stdin exclusively to the JSON reader.
home="${OSRC_HOME:-$HOME/.outsourcerer}"
[ -f "$home/watchsvc/installed" ] || [ -f "$home/watchsvc/run.lock/pid" ] || exit 0
if [ "${1:-}" = clear ]; then
  [ -d "$home/watchsvc/.main" ] || exit 0
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && [ ! -f "$home/watchsvc/.main/$CLAUDE_CODE_SESSION_ID.json" ]; then exit 0; fi
fi
python3 -I -B "${BASH_SOURCE[0]%/*}/watch_main.py" hook "$home" >/dev/null 2>&1 || exit 0
