#!/usr/bin/env bash
# Keep the pressure log and interactive report on the same measurements.
_osrc_disk_summary() {
  local top
  printf 'disk %s\n' "$(_osrc_disk_report_oneline)"
  top="$(_osrc_disk_rejected)"
  [ -z "$top" ] || printf 'settings rejected (not a whole number of GB, at most 7 digits), default used: %s\n' "$top"
  printf 'launch floor from: %s\npause floor from: %s\n' "$(_osrc_disk_floor_src launch)" "$(_osrc_disk_floor_src pause)"
}
_osrc_disk_reclaim_report() {
  local items="${1:-}"
  have jq 2>/dev/null || return 1
  [ -n "$items" ] || items="$(_osrc_cleanup_items --no-size 2>/dev/null)" || return 1
  [ -n "$items" ] || { printf 'outsourcerer-created reclaimable: none recorded\n'; return 0; }
  printf 'outsourcerer-created reclaimable (first 10; auto = deleted under pressure once the lane is proven merged):\n'
  printf '%s\n' "$items" | jq -r 'select(.verdict=="SAFE")
    | (if (.kind=="worktree" or .kind=="branch") then "auto" else "manual" end)
      + "  " + .kind + "  " + .path' 2>/dev/null | head -10 | sed 's/^/  /'
  printf '  %s ASK item(s) need review; dry run: %s cleanup\n' \
    "$(printf '%s\n' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)" "$0"
}
_osrc_disk_report() {
  _osrc_disk_summary
  _timeout 20 _osrc_disk_top || echo "top under OSRC_HOME: unavailable"
  _osrc_disk_reclaim_report "${1:-}" || echo "reclaimable: unavailable"
}

_osrc_disk_top() {
  local sizes
  sizes="$(du -sk "$OSRC_HOME"/* 2>/dev/null)" || return 1
  printf 'top under OSRC_HOME: '
  printf '%s\n' "$sizes" | sort -rn | awk 'NR<=3 {n=$0; sub(/.*\//,"",n); printf "%s=%sK ", n, $1} END {print ""}'
}

_osrc_disk_pauses() {
  _osrc_disk_records | sed 's/^/paused: /'
  _osrc_disk_audit
  _osrc_disk_heartbeat || :
}

_osrc_disk_part() {
  local label="$1" seconds="$2" output
  shift 2
  # Discard partial output. A truncated list could look like a complete one.
  if output="$(_timeout "$seconds" "$@")"; then
    [ -z "$output" ] || printf '%s\n' "$output"
  else
    printf 'Incomplete disk status: %s unavailable or timed out.\n' "$label"
  fi
}

_osrc_disk_status() {
  _osrc_disk_part 'free space, swap and floors' 2 _osrc_disk_summary
  _osrc_disk_part 'paused lanes and monitor' 1 _osrc_disk_pauses
  _osrc_disk_part 'top under OSRC_HOME' 1 _osrc_disk_top
  _osrc_disk_part 'reclaimable folders' 2 _osrc_disk_reclaim_report
}
