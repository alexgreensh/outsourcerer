# One queue per OSRC_HOME. Hold the mutex only while inspecting or moving tickets.
# The waiter becomes the command supervisor. Its PID and birth time own the ticket.

# <reading> <MB needed> [swap limit]: a healthy Mac can sit at 95% swap for days, so a wait with no end looks at
# swap only when OSRC_MAC_SWAP_MAX_PCT is set. The loop gate gives up after a while and passes its own 80.
_osrc_admit_pressure() {
  LC_ALL=C awk -v load="${OSRC_MAC_LOAD_MAX_PC:-2}" -v swap="${OSRC_MAC_SWAP_MAX_PCT:-${3:-100}}" -v need="$2" '
    { for (i=1; i<=NF; i++) {
        split($i, a, "=")
        if (a[2] ~ /^[0-9]+([.][0-9]+)?$/) v[a[1]]=a[2]+0
    } }
    END {
      if ("load_per_core" in v && v["load_per_core"] > load+0)
        print "load/core " v["load_per_core"] " above " load
      else if ("swap_pct" in v && v["swap_pct"] > swap+0)
        print "swap " v["swap_pct"] "% above " swap "%"
      else if ("available_mb" in v && v["available_mb"] < need+0)
        print "memory " v["available_mb"] " MB available, need " need " MB"
    }' <<< "$1"
}

_osrc_admit_number() { [[ "$1" =~ ^[1-9][0-9]{0,7}$ ]]; }

_osrc_admit_capacity() {
  local bytes
  max_cpu="$(_osrc_fp_ncpu)"
  if ! _osrc_admit_number "$max_cpu"; then max_cpu=1; fi
  bytes="$(sysctl -n hw.memsize 2>/dev/null)"
  if [[ "$bytes" =~ ^[1-9][0-9]{0,17}$ ]]; then max_mb=$((bytes / 1048576))
  elif [ -r /proc/meminfo ]; then max_mb="$(awk '/^MemTotal:/ {print int($2/1024); exit}' /proc/meminfo)"
  fi
  if ! _osrc_admit_number "$max_mb"; then max_mb=0; fi
}

# Keep the first three ticket lines compatible. The fourth timestamps each transition.
_osrc_admit_record() {
  case "$1" in
    quiet) printf '%s %s\n' "$2" "$owner" > "$d/.new" && mv -f "$d/.new" "$d/quiet" ;;
    waiting)
      { _osrc_slots_mark "$me" && printf '%s %s %s\n%s %s %s\n%s waiting\n' "$cpu" "$gb" "$owner" "$project" "$ts" "$scalable" "$sources"; } > "$d/.new" &&
        mv -f "$d/.new" "$2" ;;
    running)
      local claim="$cpu"
      [ "$workers" = 0 ] || claim="$workers"
      { _osrc_slots_mark "$me" && printf '%s %s %s\n%s %s 0\n%s %s\n' "$claim" "$gb" "$owner" "$project" "$ts" "$sources" "$state"; } > "$d/.new" &&
        mv -f "$d/.new" "$2" && mv -f "$2" "$d/running.$me" ;;
  esac
}

_osrc_admit_step() {
  local ts until_ts=0 reserved="" quiet="" decision state seq ticket LC_ALL=C
  ts="$(date +%s)" || return 1
  if [ "$action" = first ]; then
    printf '%s\n' "$project" > "$d/.new" && mv -f "$d/.new" "$d/first" || return 1
    echo "first=$project"; return 0
  fi
  if [ -f "$d/quiet" ]; then
    read -r until_ts reserved < "$d/quiet" && [[ "$until_ts" =~ ^[1-9][0-9]{0,11}$ && "$reserved" =~ ^[a-zA-Z0-9._:@+-]+$ ]] || return 1
    if [ "$until_ts" -le "$ts" ] || [ "$action" = resume ]; then
      case "$action" in where|compare|room) ;; *) rm -f "$d/quiet" || return 1 ;; esac
      until_ts=0
    fi
  fi
  if [ "$action" = quiet ] && [ $((ts + duration)) -gt "$until_ts" ]; then
    until_ts=$((ts + duration)); reserved="$owner"
    _osrc_admit_record quiet "$until_ts" || return 1
  fi
  [ "$until_ts" = 0 ] || quiet="quiet for $((until_ts - ts))s ($reserved)"
  case "$action" in
    room) [ "$until_ts" = 0 ] || quiet=$((until_ts - ts)) ;;
    quiet|status|resume)
      [ "$until_ts" = 0 ] || printf 'quiet %s for %ss\n' "$reserved" "$((until_ts - ts))"
      [ "$action" != resume ] || echo 'quiet reservation cleared'
      [ "$action" = status ] || return 0 ;;
  esac
  if [ "$action" != run ]; then _osrc_load_decide; return; fi
  decision="$(_osrc_load_decide)" || return $?
  read -r state seq workers reason <<< "$decision"
  [[ "$seq" =~ ^[0-9]{12}$ && "$workers" =~ ^[0-9]+$ ]] || return 1
  ticket="$d/waiting.$seq"
  if [ ! -f "$ticket" ]; then _osrc_admit_record waiting "$ticket" || return 1; fi
  case "$state" in
    full|reduced|alone) _osrc_admit_record running "$ticket" || return 1 ;;
    waiting)
      [ -n "$reason" ] || return 1
      if [ "$timeout" -ge 0 ] && [ $((SECONDS - started)) -ge "$timeout" ]; then
        rm -f "$ticket"; return 1
      fi ;;
    *) return 1 ;;
  esac
  return 0
}

_osrc_admit() {
  local action="$1" cpu="$2" gb="$3" duration="$4" timeout="$5" started="$SECONDS"
  local d="$OSRC_HOME/heavy-admission" owner me=0 max_cpu=1 max_mb=0 sample="" reason="" previous="" rc
  local sampled=0 pressure="" spec="0 0 loop - 0 exclusive exclusive" scalable=0 kind="$6" key sources="exclusive exclusive"
  local project="${OSRC_HEAVY_PROJECT:-${PWD##*/}}" workers=0 preview
  shift 6
  if [ "$action" = first ]; then project="$1"; fi
  if ! [[ "$project" =~ ^[a-zA-Z0-9._:@+-]{1,80}$ ]]; then
    if [ "$action" = first ]; then _osrc_admit_usage >&2; return 2; fi
    project=local
  fi
  [ ! -L "$d" ] || return 1
  _osrc_admit_capacity
  if [ "$#" -gt 0 ] && [ "$action" != first ]; then
    spec="$(_osrc_load_py size "$d" "$max_cpu" "$max_mb" "$cpu" "$gb" "$@")" || return 1
    read -r cpu gb kind key scalable sources <<< "$spec"
    _osrc_admit_number "$cpu" && _osrc_admit_number "$gb" || return 1
  fi
  owner="${OSRC_HEAVY_SESSION:-${CLAUDE_CODE_SESSION_ID:-${CODEX_THREAD_ID:-shell-$PPID}}}"
  owner="${owner//[^a-zA-Z0-9._:@+-]/_}"
  owner="${owner:0:120}:$kind"
  if [ "$action" != where ]; then
    _mkdir_private "$d" && _osrc_mutex_self_pid "$d" || {
      echo "heavy: cannot use admission directory $d" >&2; return 1; }
    me="$_OSRC_MUTEX_SELF"
  fi
  while :; do
    case "$action" in run|status|where) _osrc_load_readings || return 1 ;; esac
    if [ "$action" = where ]; then
      if ! _osrc_has_machines; then _osrc_admit_step; return; fi
      preview="$(action=compare _osrc_admit_step)" || return 1
      _osrc_compare_places where "$preview" "$@"; return
    fi
    _osrc_guarded_mutex_acquire "$d/queue" || { echo 'heavy: cannot lock the queue' >&2; return 1; }
    rc=0; _osrc_admit_step || rc=$?
    _osrc_guarded_mutex_release "$d/queue" || return 1
    [ "$rc" = 0 ] || return "$rc"
    [ "$action" = run ] || return 0
    if [ -z "$reason" ]; then
      [ "$cpu" != 0 ] || return 0
      _osrc_load_exec "$@"; return
    fi
    if [ "$previous" != "${reason%% *}" ]; then echo "heavy: waiting: $reason" >&2; fi
    if [ -z "$previous" ] && [ "$cpu" != 0 ] && _osrc_has_machines; then
      previous="${reason%% *}"
      _osrc_place_hint "$@" >&2 || :
      continue  # Check again immediately after probing, outside the mutex.
    fi
    previous="${reason%% *}"
    sleep "${OSRC_HEAVY_POLL:-2}" || return 1
  done
}

# Existing local checks still take their legacy lock and keep their bounded wait.
_osrc_admit_loop_lock() {
  local started="$SECONDS"
  [[ "$1" =~ ^[0-9]{1,8}$ ]] || return 1
  _osrc_admit run 0 0 0 "$1" loop || return 1
  _osrc_heavy_lock "$((10#$1 - SECONDS + started))" && return 0
  _osrc_admit_loop_release
  return 1
}

_osrc_admit_loop_release() {
  local d="$OSRC_HOME/heavy-admission" rc=0
  _osrc_guarded_mutex_acquire "$d/queue" || return 1
  rm -f "$d/running.$_OSRC_MUTEX_SELF" || rc=1
  _osrc_guarded_mutex_release "$d/queue" && return "$rc"
}

_osrc_admit_loop_unlock() {
  _osrc_heavy_unlock
  _osrc_admit_loop_release
}

_osrc_admit_usage() {
  echo 'usage: heavy run|where [--cores N] [--mem GB] -- command [args...] | heavy first PROJECT|off | heavy status | heavy quiet 15m | heavy resume'
}

cmd_heavy() {
  local action="${1:-status}" cpu="" gb="" value scale=60
  if [ $# -gt 0 ]; then shift; fi
  case "$action" in
    first) if [ $# = 1 ]; then _osrc_admit first 0 0 0 -1 first "$1"; return; fi ;;
    status|resume) if [ $# = 0 ]; then _osrc_admit "$action" 0 0 0 -1 "$action"; return; fi ;;
    quiet)
      value="${1:-}"
      case "$value" in *s) scale=1; value="${value%s}" ;; *m) value="${value%m}" ;; esac
      if [ $# = 1 ] && _osrc_admit_number "$value"; then
        _osrc_admit quiet 0 0 "$((value * scale))" -1 quiet; return
      fi ;;
    run|where)
      while [ $# -ge 2 ]; do
        case "$1" in
          --cores) _osrc_admit_number "$2" || break; cpu="$2" ;;
          --mem) _osrc_admit_number "$2" || break; gb="$2" ;;
          --)
            shift
            [ -n "$1" ] || break
            _osrc_admit "$action" "$cpu" "$gb" 0 -1 job "$@"; return ;;
          *) break ;;
        esac
        shift 2
      done ;;
    help|-h|--help) _osrc_admit_usage; return 0 ;;
  esac
  _osrc_admit_usage >&2; return 2
}
