# Folder claims live separately from pause records and the cleanup manifest.
_osrc_folder() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_sweep.py" "$OSRC_HOME" "$@"
}

_osrc_inventory() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_scan.py" "$OSRC_HOME" "$@"
}

# The normal pass supplies one manifest worktree and never a branch.
_osrc_sweep_lane() {
  local item="$1" mode="$2" _sweep_identity="$3" _sweep_deadline="$4" verdict readings f l p c
  case "$mode" in sweep|sweep-preview) ;; *) return 1 ;; esac
  readings="$(_osrc_disk_readings)" || { echo "free space unknown"; return 1; }
  read -r f l p c <<<"$readings"
  [ "$f" -ge "$p" ] || { echo "below pause floor, pressure policy applies"; return 1; }
  verdict="$(_osrc_cleanup_verdict "$item")" || return 1
  case "$verdict" in SAFE*) ;; *) echo "$verdict"; return 1 ;; esac
  item="$(jq -ce '. + {verdict:"SAFE"}' <<<"$item")" || return 1
  [ "$(_osrc_disk_reclaim_lane "$(jq -r .session <<<"$item")" "$item" "$mode")" = 1 ]
}

_osrc_lane_sweep_guard() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_lanes.py" "$OSRC_HOME" "$1" "$_sweep_identity" "$_sweep_deadline"
}

_osrc_claim_job_output() {
  ( set -m; nohup python3 -I "$_OSRC_FACTORY_DIR/lib/disk_own.py" "$OSRC_HOME" "$1" "$2" \
      </dev/null >/dev/null 2>&1 7>&- 8>&- 9>&- & ) 2>/dev/null || true
}

_osrc_sweep_tick() {
  # The beacon already ran this recovery and recorded its result.
  if [ "${1:-}" != --no-loop ] && declare -F _loop_tick >/dev/null; then _loop_tick || :; fi
  [ -z "${OSRC_STEP_GROUP:-}" ] || return 0   # it would stop with this loop step (lib/loop_guard.py)
  [ -f "$OSRC_HOME/disk-claims/sweep.on" ] || return 0
  ( set -m; nohup python3 -I -B "$_OSRC_FACTORY_DIR/lib/disk_pass.py" "$OSRC_HOME" _tick \
      </dev/null >/dev/null 2>&1 7>&- 8>&- 9>&- & ) 2>/dev/null || true   # a sandbox may refuse the new group; the shell says so on stderr
}

_osrc_sweep() {
  local _OL_SELF="" _OL_SELF_KIND=""
  case "$#:${1:-}" in
    0:|1:off) ;;
    1:on|1:own)
      if [ ! -t 0 ] || [ ! -t 1 ] || [ "${OUTSOURCERER_DEPTH:-0}" != 0 ] ||
         [ -n "${_PA_KEEPER:-}${OSRC_JOB_DIR:-}${OSRC_TASK_REF:-}" ] || _osrc_lane_self; then
        echo "disk sweep $1 requires a person's terminal outside a lane or plan." >&2
        return 2
      fi ;;
    *) echo "usage: disk sweep [own|on|off]" >&2; return 2 ;;
  esac
  python3 -I "$_OSRC_FACTORY_DIR/lib/disk_pass.py" "$OSRC_HOME" "$@"
}

_osrc_disk_dispatch() {
  case "${1:-status}" in
    sweep) shift; _osrc_sweep "$@" ;;
    claim|release|check) _osrc_folder "$@" ;;
    watch|unwatch|scan|adopt) _osrc_inventory "$@" ;;
    build-dir) shift; _osrc_disk_build_dir "$@" ;;
    status)
      [ "$#" -eq 0 ] || shift
      if [ "$#" -eq 0 ]; then
        _osrc_disk_cmd status
      elif [ "$#" -eq 1 ] && [ "$1" = --json ] && declare -F _timeout >/dev/null; then
        local result
        if result="$(_timeout 8 _osrc_inventory status --json)"; then printf '%s\n' "$result"
        else printf '%s\n' '{"partial":true,"warnings":["disk inventory unavailable or timed out"]}'; fi
      else _osrc_inventory status "$@"; fi ;;
    resume) _osrc_disk_cmd resume ;;
    help|-h|--help)
      cat <<'EOF'
disk claim PATH --for WHY --until job:ID|session:ID|merged:BRANCH|tag:NAME|date:ISO|idle:DAYS
disk check PATH     Show the current claim, state and reason as JSON.
disk release PATH   End the claim and leave the folder in place.
disk build-dir [--until COND]   Print a new claimed path. Defaults to the current job or session.
disk watch ROOT     Include this project folder in future scans.
disk unwatch ROOT   Stop watching this exact path, even if it is gone.
disk scan           List build output and worktrees. Nothing is removed.
disk sweep          Preview the next pass, including reasons and known sizes.
disk sweep own      Enable or narrow cleanup to Outsourcerer's own output.
disk sweep on       Expand cleanup to all eligible claims.
disk sweep off      Stop the sweep. Off is the default, including after upgrades without a switch.
                    Confirm own or on by typing the full phrase in your terminal outside a lane or plan.
disk adopt PATH --until COND   Claim a watched folder with an end condition.
disk status         Show free space, measured gains, decisions and growth. Name unfinished checks after about 8 seconds.
disk resume         Resume paused lanes.
Add --json to watch, unwatch, scan, adopt or status for machine-readable output.
EOF
      ;;
    *) echo "disk: claim | check | release | build-dir | watch | unwatch | scan | sweep | adopt | status | resume" >&2; return 2 ;;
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
