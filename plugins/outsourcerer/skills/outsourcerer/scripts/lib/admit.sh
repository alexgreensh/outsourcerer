# One queue per OSRC_HOME. Hold the mutex only while inspecting or moving tickets.
# The shell execs the command, so its PID and start time own the ticket throughout.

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

# No command arguments on disk. The first two lines use the job-slot liveness format.
_osrc_admit_record() {
  case "$1" in
    quiet) printf '%s %s\n' "$2" "$owner" > "$d/.new" && mv -f "$d/.new" "$d/quiet" ;;
    waiting)
      { _osrc_slots_mark "$me" && printf '%s %s %s\n' "$cpu" "$gb" "$owner"; } > "$d/.new" &&
        mv -f "$d/.new" "$2" ;;
    running) mv -f "$2" "$d/running.$me" ;;
  esac
}

_osrc_admit_read() {
  { read -r pid && read -r birth && read -r cores mem who; } < "$1" &&
    [[ "$cores" =~ ^(0|[1-9][0-9]{0,7})$ && "$mem" =~ ^(0|[1-9][0-9]{0,7})$ && "$who" =~ ^[a-zA-Z0-9._:@+-]+$ ]]
}

_osrc_admit_reason() {
  if [ "$until_ts" -gt "$ts" ]; then reason="quiet for $((until_ts - ts))s ($reserved)"
  elif [ -n "$ahead" ]; then reason="behind $ahead"
  elif [ "$exclusive" = 1 ] || { [ "$cores" = 0 ] && [ "$used_cpu" -gt 0 ]; }; then reason="exclusive loop check"
  elif [ $((used_cpu + cores)) -gt "$max_cpu" ]; then reason="cores $used_cpu/$max_cpu reserved, need $cores"
  elif [ "$max_mb" -gt 0 ] && [ $(((used_gb + mem) * 1024)) -gt "$max_mb" ]; then
    reason="memory ${used_gb} GB reserved of $max_mb MB, need $mem GB"
  elif [ "$max_mb" = 0 ] && [ "$used_cpu" -gt 0 ]; then reason="unknown memory capacity, running one at a time"
  else reason="$(_osrc_admit_pressure "$sample" "$((mem * 1024))")"; fi
}

_osrc_admit_step() {
  local f pid birth cores mem who seq=0 ts until_ts=0 reserved="" ahead="" exclusive=0
  local used_cpu=0 used_gb=0 ticket="" _OSRC_SLOTS_N=0 LC_ALL=C
  ts="$(date +%s)" || return 1
  if [ -f "$d/quiet" ]; then
    read -r until_ts reserved < "$d/quiet" && [[ "$until_ts" =~ ^[1-9][0-9]{0,11}$ && "$reserved" =~ ^[a-zA-Z0-9._:@+-]+$ ]] || return 1
    if [ "$until_ts" -le "$ts" ] || [ "$action" = resume ]; then
      rm -f "$d/quiet" || return 1
      until_ts=0
    fi
  fi
  if [ "$action" = quiet ] && [ $((ts + duration)) -gt "$until_ts" ]; then
    until_ts=$((ts + duration)); reserved="$owner"
    _osrc_admit_record quiet "$until_ts" || return 1
  fi
  case "$action" in
    quiet|status|resume)
      [ "$until_ts" = 0 ] || printf 'quiet %s for %ss\n' "$reserved" "$((until_ts - ts))"
      [ "$action" != resume ] || echo 'quiet reservation cleared'
      [ "$action" = status ] || return 0
      printf 'capacity %s cores, %s MB (0 unknown), %s\n' "$max_cpu" "$max_mb" "$sample" ;;
  esac

  # Reuse the batched ps check, including zombie and recycled-PID detection.
  _osrc_slots_count "$d"/running.* "$d"/waiting.*
  for f in "$d"/running.*; do
    [ -f "$f" ] || continue
    _osrc_admit_read "$f" || return 1
    used_cpu=$((used_cpu + cores)); used_gb=$((used_gb + mem))
    [ "$cores" != 0 ] || exclusive=1
    if [ "$action" = status ]; then
      printf 'running %s pid=%s cores=%s mem=%sGB\n' "$who" "$pid" "${cores/#0/all}" "$mem"
    fi
  done
  for f in "$d"/waiting.*; do
    [ -f "$f" ] || continue
    _osrc_admit_read "$f" || return 1
    seq="${f##*.}"
    [[ "$seq" =~ ^[0-9]{12}$ ]] || return 1
    if [ "$action" = status ]; then
      _osrc_admit_reason
      printf 'waiting %s pid=%s cores=%s mem=%sGB: %s\n' "$who" "$pid" "${cores/#0/all}" "$mem" "${reason:-ready on next poll}"
    elif [ "$pid" = "$me" ]; then ticket="$f"; break; fi
    [ -n "$ahead" ] || ahead="$who pid=$pid"
  done
  [ "$action" != status ] || return 0
  if [ -z "$ticket" ]; then
    printf -v ticket '%s/waiting.%012d' "$d" "$((10#$seq + 1))"
    _osrc_admit_record waiting "$ticket" || return 1
  fi
  cores="$cpu"; mem="$gb"
  _osrc_admit_reason
  if [ -z "$reason" ]; then _osrc_admit_record running "$ticket" || return 1
  elif [ "$timeout" -ge 0 ] && [ $((SECONDS - started)) -ge "$timeout" ]; then
    rm -f "$ticket"; return 1
  fi
  return 0
}

_osrc_admit() {
  local action="$1" cpu="$2" gb="$3" duration="$4" timeout="$5" started="$SECONDS"
  local d="$OSRC_HOME/heavy-admission" owner me max_cpu=1 max_mb=0 sample="" reason="" previous="" rc
  owner="${OSRC_HEAVY_SESSION:-${CLAUDE_CODE_SESSION_ID:-${CODEX_THREAD_ID:-shell-$PPID}}}:$6"
  owner="${owner//[^a-zA-Z0-9._:@+-]/_}"
  [ ! -L "$d" ] && _mkdir_private "$d" && _osrc_mutex_self_pid "$d" || {
    echo "heavy: cannot use admission directory $d" >&2; return 1; }
  me="$_OSRC_MUTEX_SELF"
  _osrc_admit_capacity
  if [ "$cpu" -gt "$max_cpu" ] || { [ "$max_mb" -gt 0 ] && [ $((gb * 1024)) -gt "$max_mb" ]; }; then
    echo "heavy: request exceeds capacity ($max_cpu cores, $max_mb MB)" >&2; return 2
  fi
  while :; do
    case "$action" in run|status) sample="$(osrc_mac_load)" ;; esac
    _osrc_guarded_mutex_acquire "$d/queue" || { echo 'heavy: cannot lock the queue' >&2; return 1; }
    rc=0; _osrc_admit_step || rc=$?
    _osrc_guarded_mutex_release "$d/queue" || return 1
    [ "$rc" = 0 ] || return "$rc"
    [ "$action" = run ] && [ -n "$reason" ] || return 0
    if [ "$previous" != "${reason%% *}" ]; then echo "heavy: waiting: $reason" >&2; previous="${reason%% *}"; fi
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
  echo 'usage: heavy run --cores N --mem GB -- command [args...] | heavy status | heavy quiet 15m | heavy resume'
}

cmd_heavy() {
  local action="${1:-status}" cpu="" gb="" value scale=60
  if [ $# -gt 0 ]; then shift; fi
  case "$action" in
    status|resume) if [ $# = 0 ]; then _osrc_admit "$action" 0 0 0 -1 "$action"; return; fi ;;
    quiet)
      value="${1:-}"
      case "$value" in *s) scale=1; value="${value%s}" ;; *m) value="${value%m}" ;; esac
      if [ $# = 1 ] && _osrc_admit_number "$value"; then
        _osrc_admit quiet 0 0 "$((value * scale))" -1 quiet; return
      fi ;;
    run)
      while [ $# -ge 2 ]; do
        case "$1" in
          --cores) cpu="$2" ;;
          --mem) gb="$2" ;;
          --)
            shift
            if _osrc_admit_number "$cpu" && _osrc_admit_number "$gb" && [ -n "$1" ]; then
              _osrc_admit run "$cpu" "$gb" 0 -1 "${1##*/}" || return $?
              exec -- "$@"
            fi
            break ;;
          *) break ;;
        esac
        shift 2
      done ;;
    help|-h|--help) _osrc_admit_usage; return 0 ;;
  esac
  _osrc_admit_usage >&2; return 2
}
