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
  _osrc_disk_records | sed 's/^/paused: /' || return 1
  _osrc_disk_audit
}

_osrc_disk_close_fds() {
  # A caller may duplicate its output pipe, and Bash also saves redirected
  # descriptors. Neither a monitor nor a slow grandchild may keep them open.
  local fd=3
  while [ "$fd" -lt 32 ]; do eval "exec $fd>&-"; fd=$((fd+1)); done
}

_osrc_disk_start() {
  labels[$n]="$1"
  shift
  ( _osrc_disk_close_fds; _timeout 8 "$@" || exit 1 ) </dev/null >"$dir/part.$n" 2>/dev/null &
  pids[$n]=$!
  n=$((n+1))
}

_osrc_disk_status() (
  local dir i n=0
  local -a pids labels
  [ -d "$OSRC_HOME" ] || _mkdir_private "$OSRC_HOME" || return 1
  # Keep monitor startup outside every watchdog's process tree.
  ( _osrc_disk_close_fds; _osrc_disk_heartbeat || : ) </dev/null >/dev/null 2>&1 &

  dir="$(mktemp -d "$OSRC_HOME/.status.XXXXXX")" || return 1
  trap 'rm -f "$dir"/part.*; rmdir "$dir"' EXIT
  _osrc_disk_start 'free space, swap and floors' _osrc_disk_summary
  _osrc_disk_start 'paused lanes and monitor' _osrc_disk_pauses
  _osrc_disk_start 'top under OSRC_HOME' _osrc_disk_top
  _osrc_disk_start 'reclaimable folders' _osrc_disk_reclaim_report
  _osrc_disk_start 'disk inventory and growth' _osrc_inventory status
  _osrc_disk_start 'disk sweep setting' python3 -I "$_OSRC_FACTORY_DIR/lib/disk_pass.py" "$OSRC_HOME" _status
  # _timeout returns captured text even on expiry. Publish only complete results.
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      cat "$dir/part.$i"
    else
      printf 'Incomplete disk status: %s unavailable or timed out.\n' "${labels[$i]}"
    fi
  done
)
