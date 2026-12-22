# job_slots.sh: one cap on background jobs for the whole machine, whichever orchestrator started them.
# Sourced by outsourcerer.sh's lib/*.sh glob; defines functions only.
#
# Each orchestrator kept to its own cap, so five of them together ran 30 jobs on one Mac. A job now takes a
# slot in $OSRC_HOME/job-slots before its delegate starts and waits, first come first served, when all are
# taken. Nothing is refused or lost: the job stays `launching` and `cancel` works while it waits.
#   OSRC_JOBS_MAX   how many run at once; 0 = no cap. Default: two thirds of the cores, 4 to 16.
# A job started from inside another job never waits (its parent holds a slot and may be waiting for it).
# A slot belongs to a live process: a killed job's slot is free again at the next look.

# _osrc_slots_max -> the cap (0 = off).
_osrc_slots_max() {
  local m="${OSRC_JOBS_MAX:-}" n
  case "$m" in ''|*[!0-9]*) ;; *) printf '%s' "$((10#$m))"; return 0 ;; esac
  n="$(_osrc_fp_ncpu 2>/dev/null)"; case "$n" in ''|*[!0-9]*) n=8 ;; esac
  n=$((n * 2 / 3)); [ "$n" -ge 4 ] || n=4; [ "$n" -le 16 ] || n=16
  printf '%s' "$n"
}

# _osrc_slots_live <file> -> 0 while the process that wrote it still runs. Line 1 its pid, line 2 its start time.
_osrc_slots_live() {
  local p="" s="" now
  { IFS= read -r p; IFS= read -r s; } 2>/dev/null < "$1"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  now="$(LC_ALL=C ps -o lstart= -p "$p" 2>/dev/null)"
  [ -z "$s" ] || [ -z "$now" ] || [ "$s" = "$now" ]
}

# _osrc_slots_try <dir> <ticket> <id> <cap> -> 0 when this job got a slot. Sets _OSRC_SLOTS_BUSY.
# Under a short lock: drop the dead, count the running, and go only when no older waiter comes first.
_osrc_slots_try() {
  local d="$1" t="$2" id="$3" cap="$4" lk="$1/lock" f run=0 ahead=0 rc=1 lp="" m
  if ! _osrc_atomic_mkdir "$lk"; then
    m="$(_mtime "$lk")"
    # No lock there: just released, or it cannot be made at all. Five times in a row means the latter.
    case "$m" in ''|*[!0-9]*) _OSRC_SLOTS_MISS=$((${_OSRC_SLOTS_MISS:-0} + 1)); [ "$_OSRC_SLOTS_MISS" -ge 5 ]; return ;; esac
    _OSRC_SLOTS_MISS=0; { IFS= read -r lp < "$lk/pid"; } 2>/dev/null
    # The lock is held for well under a second: a dead holder, or 60 s, means it was killed.
    if { [ -n "$lp" ] && ! kill -0 "$lp" 2>/dev/null; } || [ $(( $(date +%s) - m )) -gt 60 ]; then rm -rf "$lk" 2>/dev/null; fi
    return 1
  fi
  _OSRC_SLOTS_MISS=0; echo "$$" > "$lk/pid"
  for f in "$d"/run.*; do
    [ -f "$f" ] || continue
    if _osrc_slots_live "$f"; then run=$((run + 1)); else rm -f "$f"; fi
  done
  for f in "$d"/wait.*; do   # the glob sorts by time
    [ -f "$f" ] || continue
    [ "$f" != "$t" ] || break
    if _osrc_slots_live "$f"; then ahead=$((ahead + 1)); else rm -f "$f"; fi
  done
  _OSRC_SLOTS_BUSY="$run"
  if [ $((run + ahead)) -lt "$cap" ]; then mv -f "$t" "$d/run.$id" 2>/dev/null && rc=0; fi
  rm -rf "$lk" 2>/dev/null
  return "$rc"
}

# _osrc_slots_wait <job-dir> -> 0 when the job may start, 1 when it was canceled while it waited.
# A folder that cannot be used never holds a job back.
_osrc_slots_wait() {
  local jd="$1" id="${1##*/}" d="$OSRC_HOME/job-slots" cap t said=0 _OSRC_SLOTS_BUSY="" _OSRC_SLOTS_MISS=0
  cap="$(_osrc_slots_max)"
  [ "$cap" -gt 0 ] || return 0
  case "${OUTSOURCERER_DEPTH:-0}" in 0|'') ;; *) return 0 ;; esac
  [ ! -L "$d" ] && _mkdir_private "$d" 2>/dev/null && [ -d "$d" ] || return 0
  [ ! -f "$d/run.$id" ] || ! _osrc_slots_live "$d/run.$id" || return 0   # a second attempt of the same job
  t="$d/wait.$(date +%s).$id"
  { echo "$$"; LC_ALL=C ps -o lstart= -p "$$" 2>/dev/null; } > "$t" 2>/dev/null || return 0
  while ! _osrc_slots_try "$d" "$t" "$id" "$cap"; do
    [ -f "$t" ] || return 0   # the folder was cleared under us
    if _osrc_job_cancel_requested "$jd"; then rm -f "$t"; return 1; fi
    # A fresh start time keeps a waiting job from being called stillborn, and lets a killed one be.
    date +%s > "$jd/started_at" 2>/dev/null
    if [ "$said" = 0 ] && [ -n "${_OSRC_SLOTS_BUSY:-}" ]; then said=1
      printf 'waiting for a free slot: %s jobs run on this machine, the cap is %s (OSRC_JOBS_MAX)\n' "$_OSRC_SLOTS_BUSY" "$cap" > "$jd/progress" 2>/dev/null
    fi
    sleep "${OSRC_JOBS_POLL:-3}"
  done
  [ "$said" = 0 ] || : > "$jd/progress"
  return 0
}
