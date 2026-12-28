# Folder claims live separately from pause records and the cleanup manifest.
_osrc_folder() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_sweep.py" "$OSRC_HOME" "$@"
}

_osrc_disk_dispatch() {
  case "${1:-status}" in
    claim|release|check) _osrc_folder "$@" ;;
    build-dir) shift; _osrc_disk_build_dir "$@" ;;
    status|resume) _osrc_disk_cmd "$@" ;;
    help|-h|--help)
      cat <<'EOF'
disk claim PATH --for WHY --until job:ID|session:ID|merged:BRANCH|tag:NAME|date:ISO|idle:DAYS
disk check PATH     Show the current claim, state and reason as JSON.
disk release PATH   End the claim and leave the folder in place.
disk build-dir [--until COND]   Print a new claimed path. Defaults to the current job or session.
disk status | resume
EOF
      ;;
    *) echo "disk: claim | check | release | build-dir | status | resume" >&2; return 2 ;;
  esac
}

_osrc_disk_build_dir() {
  if [ "$#" -gt 0 ]; then _osrc_folder build-dir "$@"; return; fi
  local _OL_SELF="" _OL_SELF_KIND="" until=""
  if _osrc_lane_self && [ "$_OL_SELF_KIND" = lane ]; then
    if [ -d "$OSRC_JOBS/$_OL_SELF" ]; then until="job:$_OL_SELF"
    else until="session:$_OL_SELF"; fi
  fi
  [ -n "$until" ] || { echo "disk build-dir: --until is required outside a job or session" >&2; return 2; }
  _osrc_folder build-dir --until "$until"
}
