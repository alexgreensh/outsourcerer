# A status command has a fresh OSRC_MARK of its own. Only the saved job mark counts.
_job_marker() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/job_markers.py" "$1" "${2:-last}" "${3:-$1/out.log}"
}

_job_progress() {
  local line=""
  [ -s "$1/progress" ] || return 0
  IFS= read -r line < "$1/progress" || true
  case "$line" in
    *OSRC::*) _job_marker "$1" last "$1/progress" ;;
    *) printf '%s\n' "$line" ;;
  esac
}
