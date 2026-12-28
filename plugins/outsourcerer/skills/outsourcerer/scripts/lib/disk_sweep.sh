# Folder claims live separately from pause records and the cleanup manifest.
_osrc_folder() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_sweep.py" "$OSRC_HOME" "$@"
}

_osrc_disk_dispatch() {
  case "${1:-status}" in
    claim|release|check) _osrc_folder "$@" ;;
    status|resume) _osrc_disk_cmd "$@" ;;
    help|-h|--help)
      cat <<'EOF'
disk claim PATH --for WHY --until job:ID|session:ID|merged:BRANCH|tag:NAME|date:ISO|idle:DAYS
disk check PATH     Show the current claim, state and reason as JSON.
disk release PATH   End the claim and leave the folder in place.
disk status | resume
EOF
      ;;
    *) echo "disk: claim | check | release | status | resume" >&2; return 2 ;;
  esac
}

_osrc_build_env() {
  local dir
  dir="$(_osrc_folder allocate "$1")" || return 1
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  # Children can launch jobs too. Replace only defaults inherited from us.
  if [ -n "${OSRC_BUILD_DIR:-}" ]; then
    [ "${CARGO_TARGET_DIR:-}" != "$OSRC_BUILD_DIR" ] || unset CARGO_TARGET_DIR
    [ "${GOCACHE:-}" != "$OSRC_BUILD_DIR/go" ] || unset GOCACHE
  fi
  export OSRC_BUILD_DIR="$dir"
  if [ -z "${CARGO_TARGET_DIR+x}${CARGO_BUILD_TARGET_DIR+x}" ]; then
    export CARGO_TARGET_DIR="$dir"
  fi
  if [ -z "${GOCACHE+x}" ]; then export GOCACHE="$dir/go"; fi
}

# A long-lived tmux server has its own environment. Carry the caller's
# settings, including explicit overrides, across that boundary.
_osrc_build_prefix() {
  _osrc_build_env "session:$1" || return 1
  local name
  for name in OSRC_BUILD_DIR CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR GOCACHE; do
    if [ -n "${!name+x}" ]; then printf '%s=%q ' "$name" "${!name}"; fi
  done
}

_osrc_build_foreground() {
  if [ "${_job_child:-0}" = 1 ] || [ "${OSRC_BUILD_PANE:-}" = 1 ]; then
    unset OSRC_BUILD_PANE
    return 0
  fi
  _osrc_build_env idle:1
}
