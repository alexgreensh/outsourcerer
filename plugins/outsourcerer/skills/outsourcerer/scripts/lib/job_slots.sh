# job_slots.sh: one cap on background jobs for the whole machine, whichever orchestrator started them.
# Sourced by outsourcerer.sh's lib/*.sh glob; defines functions only.
#
# Each orchestrator kept to its own cap, so five of them together ran 30 jobs on one Mac. A job now takes a
# slot in $OSRC_HOME/job-slots before its delegate starts and waits, first come first served, when all are
# taken. Nothing is refused or lost: the job stays `launching` and `cancel` works while it waits.
#   OSRC_JOBS_MAX   how many run at once; 0 = no cap. Default: two thirds of the cores, 4 to 16.
# A job started from inside another job never waits (its parent holds a slot and may be waiting for it).
# A slot belongs to a live process: a killed job's slot is free again at the next look. When only the job's
# supervisor was killed, the slot stays taken for as long as the delegate it started keeps running.

# _osrc_slots_max -> the cap (0 = off).
_osrc_slots_max() {
  local m="${OSRC_JOBS_MAX:-}" n
  case "$m" in ''|*[!0-9]*) ;; *) printf '%s' "$((10#$m))"; return 0 ;; esac
  n="$(_osrc_fp_ncpu 2>/dev/null)"; case "$n" in ''|*[!0-9]*) n=8 ;; esac
  n=$((n * 2 / 3)); [ "$n" -ge 4 ] || n=4; [ "$n" -le 16 ] || n=16
  printf '%s' "$n"
}

# _osrc_slots_mark <pid> -> its slot file: line 1 the pid, line 2 its start time. In UTC: a job started under
# another TZ read as dead, and its slot was given away.
_osrc_slots_mark() { echo "$1"; TZ=UTC0 LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null; }

# _osrc_slots_drop <file> -> its process is gone. A running job's slot goes to its delegate when that one is
# still alive (pid and start time as the supervisor wrote them): rc 0. Anything else is removed: rc 1.
_osrc_slots_drop() {
  local f="$1" jd p=""
  case "${f##*/}" in run.*)
    jd="$OSRC_JOBS/${f##*/run.}"; { read -r p; } 2>/dev/null < "$jd/pid"
    case "$p" in ''|*[!0-9]*) ;; *)
      if kill -0 "$p" 2>/dev/null && _pid_start_file_match "$p" "$jd/pid_start"; then _osrc_slots_mark "$p" > "$f" && return 0; fi ;; esac ;;
  esac
  rm -f "$f"; return 1
}

# _osrc_slots_count <file...> -> sets _OSRC_SLOTS_N to how many of their processes still run; the files of the
# dead go through _osrc_slots_drop. One ps for all of them: one each was 32 launches per look with 12 running and 20 waiting.
_osrc_slots_count() {
  local f p s ids="" now=""
  _OSRC_SLOTS_N=0
  for f in "$@"; do p=""; { read -r p; } 2>/dev/null < "$f"; case "$p" in ''|*[!0-9]*) ;; *) ids="$ids,$p" ;; esac; done
  [ -z "$ids" ] || now="$(TZ=UTC0 LC_ALL=C ps -o pid=,lstart= -p "${ids#,}" 2>/dev/null)"
  for f in "$@"; do
    [ -f "$f" ] || continue
    p=""; s=""; { read -r p; read -r s; } 2>/dev/null < "$f"
    case "$p" in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
    kill -0 "$p" 2>/dev/null || { _osrc_slots_drop "$f" && _OSRC_SLOTS_N=$((_OSRC_SLOTS_N + 1)); continue; }
    # No start time on either side (a ps without lstart): the pid alone decides.
    case "${s:+${now:+ $now}}" in ''|*[[:space:]]"$p $s"*) _OSRC_SLOTS_N=$((_OSRC_SLOTS_N + 1)) ;; *) _osrc_slots_drop "$f" && _OSRC_SLOTS_N=$((_OSRC_SLOTS_N + 1)) ;; esac
  done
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
    if { [ -n "$lp" ] && ! kill -0 "$lp" 2>/dev/null; } || [ $(( $(date +%s) - m )) -gt 60 ]; then _osrc_lock_break "$lk" "$lp" 60; fi
    return 1
  fi
  _OSRC_SLOTS_MISS=0; echo "$$" > "$lk/pid"
  _osrc_slots_count "$d"/run.*; run="$_OSRC_SLOTS_N"
  set --; for f in "$d"/wait.*; do [ "$f" != "$t" ] || break; set -- "$@" "$f"; done   # the glob sorts by time
  _osrc_slots_count "$@"; ahead="$_OSRC_SLOTS_N"
  _OSRC_SLOTS_BUSY="$run"
  if [ $((run + ahead)) -lt "$cap" ]; then mv -f "$t" "$d/run.$id" 2>/dev/null && rc=0; fi
  { IFS= read -r lp < "$lk/pid"; } 2>/dev/null; [ "$lp" != "$$" ] || rm -rf "$lk" 2>/dev/null   # taken over meanwhile: not ours
  return "$rc"
}

# _osrc_slots_wait <job-dir> -> 0 when the job may start, 1 when it was canceled while it waited.
# A folder that cannot be used never holds a job back; the job's own error output says the cap is off.
_osrc_slots_wait() {
  local jd="$1" id="${1##*/}" d="$OSRC_HOME/job-slots" cap t said=0 _OSRC_SLOTS_N=0 _OSRC_SLOTS_BUSY="" _OSRC_SLOTS_MISS=0
  cap="$(_osrc_slots_max)"
  [ "$cap" -gt 0 ] || return 0
  case "${OUTSOURCERER_DEPTH:-0}" in 0|'') ;; *) return 0 ;; esac
  [ ! -L "$d" ] && _mkdir_private "$d" 2>/dev/null && [ -d "$d" ] || {
    printf '[outsourcerer] %s cannot be used, so this job starts without the machine-wide job cap\n' "$d" >&2; return 0; }
  _osrc_slots_count "$d/run.$id"; [ "$_OSRC_SLOTS_N" = 0 ] || return 0   # a second attempt of the same job
  # A process runs one job at a time, so a slot it still holds is from a job that ended. Kept, a process that
  # ran as many jobs as the cap waited for itself forever.
  local f p; for f in "$d"/run.*; do p=""; { read -r p; } 2>/dev/null < "$f"; [ "$p" != "$$" ] || rm -f "$f"; done
  t="$d/wait.$(date +%s).$id"
  _osrc_slots_mark "$$" > "$t" 2>/dev/null || return 0
  while ! _osrc_slots_try "$d" "$t" "$id" "$cap"; do
    # Our ticket was cleared: take the same place again. Only a folder that is gone lets the job go.
    [ -f "$t" ] || { [ -d "$d" ] && _osrc_slots_mark "$$" > "$t"; } 2>/dev/null || return 0
    if _osrc_job_cancel_requested "$jd"; then rm -f "$t"; [ "$said" = 0 ] || : > "$jd/progress"; return 1; fi
    # A fresh start time keeps a waiting job from being called stillborn, and lets a killed one be.
    date +%s > "$jd/started_at" 2>/dev/null
    if [ "$said" = 0 ] && [ -n "${_OSRC_SLOTS_BUSY:-}" ]; then said=1
      printf 'waiting for a free slot: %s of %s jobs running (OSRC_JOBS_MAX)\n' "$_OSRC_SLOTS_BUSY" "$cap" > "$jd/progress" 2>/dev/null
    fi
    sleep "${OSRC_JOBS_POLL:-3}"
  done
  [ "$said" = 0 ] || : > "$jd/progress"
  return 0
}

# _osrc_slots_queued <id> -> 0 while the job stands in line for a slot. No process: a page asks for every job.
_osrc_slots_queued() {
  local f t
  for f in "$OSRC_HOME"/job-slots/wait.*."$1"; do
    [ -f "$f" ] || continue
    t="${f##*/wait.}"; [ "${t#*.}" != "$1" ] || return 0
  done
  return 1
}
