# Node is optional for everything except rooms. Keep invite fragments out of hub reporting.
cmd_room() {
  if ! command -v node >/dev/null 2>&1 || ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' 2>/dev/null; then
    printf '%s\n' 'room needs Node.js 22 or later.' >&2
    return 1
  fi
  # A signal sent to the foreground command's PID must reach the listener.
  if [ "${1:-}" = listen ] && [ "${OSRC_SOURCED:-}" != 1 ]; then
    umask 077
    export OSRC_HOME
    exec node "$SCRIPT_DIR/lib/room/cli.mjs" "$@"
  fi
  (umask 077; OSRC_HOME="$OSRC_HOME" node "$SCRIPT_DIR/lib/room/cli.mjs" "$@")
}

# Called from a fresh shell for every question. No fallback lane or forced launch.
_room_claude_allowed() {
  local _fb_user_pinned=1 OSRC_FORCE_LANE=0 OSRC_FALLBACK_PINNED=0
  _cloud_consent_ok || return 1
  _model_excluded "$1" && return 1
  _osrc_cap_gate cc "$1" claude nohop
}
