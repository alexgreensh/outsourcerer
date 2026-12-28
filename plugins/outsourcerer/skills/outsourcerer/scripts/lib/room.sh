# Node is optional for everything except rooms. Keep invite fragments out of hub reporting.
cmd_room() {
  if ! command -v node >/dev/null 2>&1 || ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' 2>/dev/null; then
    printf '%s\n' 'room needs Node.js 22 or later.' >&2
    return 1
  fi
  (umask 077; OSRC_HOME="$OSRC_HOME" node "$SCRIPT_DIR/lib/room/cli.mjs" "$@")
}
