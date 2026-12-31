# job_slots.sh: one cap on background jobs for the whole machine, whichever orchestrator started them.
# Sourced by outsourcerer.sh's lib/*.sh glob; defines functions only.
#
# Each orchestrator kept to its own cap, so five of them together ran 30 jobs on one Mac. A job now takes a
# slot in $OSRC_HOME/job-slots before its delegate starts and waits, first come first served, when all are
# taken. Nothing is refused or lost: the job stays `launching` and `cancel` works while it waits.
#   OSRC_JOBS_MAX   how many run at once; 0 = no cap. Default: two thirds of the cores, 4 to 16.
# A job started from inside another job never waits (its parent holds a slot and may be waiting for it).
# A job gives its slot back when it ends. A slot belongs to a live process: a killed job's slot is free again at
# the next look. When only the job's supervisor was killed, the slot stays taken for as long as the delegate it
# started keeps running.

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
# A ps without lstart leaves line 2 empty, and the pid alone decides.
_osrc_slots_mark() { echo "$1"; TZ=UTC0 LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null || echo; }

# _osrc_slots_drop <file> -> its process is gone. A running job's slot goes to its delegate when that one is
# still alive (pid and start time as the supervisor wrote them): rc 0. Anything else is removed: rc 1.
_osrc_slots_drop() {
  local f="$1" jd p=""
  case "${f##*/}" in run.*)
    jd="$OSRC_JOBS/${f##*/run.}"; { read -r p; } 2>/dev/null < "$jd/pid"
    case "$p" in ''|*[!0-9]*) ;; *)
      if _osrc_job_pid_alive "$jd" "$p" && _pid_start_file_match "$p" "$jd/pid_start"; then _osrc_slots_mark "$p" > "$f" && return 0; fi ;; esac ;;
  esac
  rm -f "$f"; return 1
}

# _osrc_slots_release <job-dir>: the job ended, so its slot is free now (or its delegate's, if that outlived the kill).
_osrc_slots_release() { local f="$OSRC_HOME/job-slots/run.${1##*/}"; [ ! -f "$f" ] || _osrc_slots_drop "$f" || :; }

# _osrc_slots_lives <pid> <start time> -> 0 while that process runs, by the ps rows in the caller's $now. Not a
# zombie: where the first process never collects ended ones (many containers), those pass kill -0 forever.
_osrc_slots_lives() {
  local nl='
'
  local row="$nl$now$nl"
  kill -0 "$1" 2>/dev/null || return 1
  [ -n "$now" ] || return 0   # a ps without lstart: the pid alone decides
  case "$row" in *"$nl$1 "*) ;; *) return 1 ;; esac
  row="${row#*"$nl$1 "}"; row="${row%%"$nl"*}"
  case "${row##* }" in Z*) return 1 ;; esac
  case "$row" in "$2"*) return 0 ;; esac   # no start time on record: the pid alone decides
  return 1
}

# _osrc_slots_count <file...> -> sets _OSRC_SLOTS_N to how many of their processes still run; the files of the
# dead go through _osrc_slots_drop. One ps for all of them: one each was 32 launches per look with 12 running and 20 waiting.
_osrc_slots_count() {
  local f p s ids="" now="" mode=count extra
  case "${1:-}" in --list|--preview) mode="$1"; shift ;; esac
  _OSRC_SLOTS_N=0
  for f in "$@"; do p=""; { read -r p; } 2>/dev/null < "$f"; case "$p" in ''|*[!0-9]*) ;; *) ids="$ids,$p" ;; esac; done
  [ -z "$ids" ] || now="$(TZ=UTC0 LC_ALL=C ps -o pid=,lstart=,stat= -p "${ids#,}" 2>/dev/null | sed 's/^ *//;s/ *$//')"
  for f in "$@"; do
    [ -f "$f" ] || continue
    p=""; s=""; { read -r p; read -r s; } 2>/dev/null < "$f"
    case "$p" in ''|*[!0-9]*) [ "$mode" = --preview ] || rm -f "$f"; continue ;; esac
    # A heavy supervisor may have handed this ticket to its child between reads.
    case "$mode,$ids," in
      count,*|*,"$p",*) ;;
      *) extra="$(TZ=UTC0 LC_ALL=C ps -o pid=,lstart=,stat= -p "$p" 2>/dev/null | sed 's/^ *//;s/ *$//')"
         [ -z "$extra" ] || now="$now
$extra" ;;
    esac
    if _osrc_slots_lives "$p" "$s" || { [ "$mode" != --preview ] && _osrc_slots_drop "$f"; }; then
      _OSRC_SLOTS_N=$((_OSRC_SLOTS_N + 1))
      [ "$mode" = count ] || printf '%s\n' "${f##*/}"
    fi
  done
  return 0
}

# _osrc_slots_try <dir> <ticket> <id> <cap> -> 0 when this job got a slot. Sets _OSRC_SLOTS_BUSY.
# Under a short lock: drop the dead, count the running, and go only when no older waiter comes first.
# A waiter with others in front of it and no room by the file count takes that look every tenth time only (those
# in front may all be dead). When all of them took it, the one whose turn it was could not get the lock.
_osrc_slots_try() {
  local d="$1" t="$2" id="$3" cap="$4" lk="$1/lock" f run=0 ahead=0 rc=1 lp="" m
  _OSRC_SLOTS_LOOK=$((${_OSRC_SLOTS_LOOK:-0} + 1))
  for f in "$d"/run.*; do [ ! -f "$f" ] || run=$((run + 1)); done
  for f in "$d"/wait.*; do [ "$f" != "$t" ] || break; ahead=$((ahead + 1)); done   # the glob sorts by time
  if [ "${OSRC_JOBS_FORCE:-0}" != 1 ] && [ "$ahead" -gt 0 ] && [ $((run + ahead)) -ge "$cap" ] && [ $((_OSRC_SLOTS_LOOK % 10)) != 0 ]; then _OSRC_SLOTS_BUSY="$run"; return 1; fi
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
  set --; for f in "$d"/wait.*; do [ "$f" != "$t" ] || break; set -- "$@" "$f"; done
  _osrc_slots_count "$@"; ahead="$_OSRC_SLOTS_N"
  [ "${OSRC_JOBS_FORCE:-0}" != 1 ] || ahead=0   # earlier tickets may also be waiting for load to fall
  _OSRC_SLOTS_BUSY="$run"
  _OSRC_SLOTS_PRESSURE=""
  if [ $((run + ahead)) -lt "$cap" ]; then
    if [ "${OSRC_JOBS_FORCE:-0}" != 1 ]; then
      _OSRC_SLOTS_PRESSURE="$(_osrc_admit_pressure "$(osrc_mac_load)" "${OSRC_FACTORY_LANE_MB:-768}")"
      # With no job of ours running, the load is someone else's and may never fall: after ten minutes one may start.
      case "$run:$_OSRC_SLOTS_PRESSURE" in 0:load/core*)
        m="${t##*/wait.}"; m="${m%%.*}"
        case "$m" in ''|*[!0-9]*) ;; *) [ $(( $(date +%s) - m )) -lt 600 ] || _OSRC_SLOTS_PRESSURE="" ;; esac ;;
      esac
    fi
    if [ -z "$_OSRC_SLOTS_PRESSURE" ]; then mv -f "$t" "$d/run.$id" 2>/dev/null && rc=0; fi
  fi
  { IFS= read -r lp < "$lk/pid"; } 2>/dev/null; [ "$lp" != "$$" ] || rm -rf "$lk" 2>/dev/null   # taken over meanwhile: not ours
  return "$rc"
}

# _osrc_slots_wait <job-dir> -> 0 when the job may start, 1 when it was canceled while it waited.
# A folder that cannot be used never holds a job back; the job's own error output says the cap is off.
_osrc_slots_wait() {
  local _OSRC_SLOTS_PRESSURE="" note="" previous=""
  local jd="$1" id="${1##*/}" d="$OSRC_HOME/job-slots" cap t said=0 _OSRC_SLOTS_N=0 _OSRC_SLOTS_BUSY="" _OSRC_SLOTS_MISS=0 _OSRC_SLOTS_LOOK=0
  cap="$(_osrc_slots_max)"
  [ "$cap" -gt 0 ] || return 0
  case "${OUTSOURCERER_DEPTH:-0}" in 0|'') ;; *) return 0 ;; esac
  [ ! -L "$d" ] && _mkdir_private "$d" 2>/dev/null && [ -d "$d" ] || {
    printf '[outsourcerer] %s cannot be used, so this job starts without the machine-wide job cap\n' "$d" >&2; return 0; }
  _osrc_slots_count "$d/run.$id"; [ "$_OSRC_SLOTS_N" = 0 ] || return 0   # a second attempt of the same job
  t="$d/wait.$(date +%s).$id"
  _osrc_slots_mark "$$" > "$t" 2>/dev/null || return 0
  while ! _osrc_slots_try "$d" "$t" "$id" "$cap"; do
    # Our ticket was cleared: take the same place again. Only a folder that is gone lets the job go.
    [ -f "$t" ] || { [ -d "$d" ] && _osrc_slots_mark "$$" > "$t"; } 2>/dev/null || return 0
    if _osrc_job_cancel_requested "$jd"; then rm -f "$t"; [ "$said" = 0 ] || : > "$jd/progress"; return 1; fi
    # A fresh start time keeps a waiting job from being called stillborn, and lets a killed one be.
    date +%s > "$jd/started_at" 2>/dev/null
    if [ -n "${_OSRC_SLOTS_BUSY:-}" ]; then
      note="waiting for a free slot: $_OSRC_SLOTS_BUSY of $cap jobs running (OSRC_JOBS_MAX)"
      [ -z "$_OSRC_SLOTS_PRESSURE" ] || note="waiting for a free slot: $_OSRC_SLOTS_PRESSURE"
      if [ "$note" != "$previous" ]; then
        printf '%s\n' "$note" > "$jd/progress" 2>/dev/null
        previous="$note"; said=1
      fi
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
