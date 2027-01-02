# shellcheck shell=bash
# lib/strays.sh -- processes a job started and left running. Sourced by outsourcerer.sh; functions only.
#
# A child in its own process group outlives the job: the group kill does not reach it, and once its parent
# is gone nothing links it to the job. So the supervisor writes down the job's processes while they can
# still be traced, in <job-dir>/children, one "pid|start time in UTC|name" per line. Empty means none.
#
#   traced      _osrc_strays_note, every supervisor poll: only processes alive now stay in the file
#   left behind the job ended and a traced process still runs with the same start time
#   stopped     `cancel <id> --strays`, the only thing that stops one: a worker may have been asked to
#               leave a server running, so the end of the job never does
#   unknown     ps failed or gave nothing (a sandbox, Git Bash): the file stays and nothing is stopped
#
# One writer at a time: the supervisor replaces the file while the job runs, and nobody else writes it then.
# After the job ends, readers only add lines, or empty the file once nothing in it runs, under one lock and
# after a fresh look. So a reader with an older process list cannot drop what another one just wrote.
# A job reads as ended a little before its supervisor is gone (it writes the state, then kills), so while the
# supervisor lives the file is never emptied.
#
# Not traced: a process that started and lost its parent between two polls, outside the job's group.
# Never counted: tmux and screen (shared, and other people's panes run under them) and Outsourcerer's own
# detached processes (another job, Mission Control, a heartbeat: hub_server.py or an internal "__" command),
# with everything below them, in whatever group they run. Any other Outsourcerer command counts only in the
# job's group, in a team worker's, or when it was recorded before.

_osrc_strays_ps() { ( export LC_ALL=C TZ=UTC0; ps -axww -o pid=,ppid=,pgid=,stat=,lstart=,command= 2>/dev/null ); }

# _osrc_strays_awk <mode> <job-dir> [root-pid]: reads _osrc_strays_ps. rc 2 when it was empty, 4 when nothing was
# found but the job's own supervisor still runs.
#   trace: the job's live processes, from its main process, its group and the record. The main process counts
#          only with the start time written at launch, since its number can be reused within one poll.
#   left:  the recorded ones and everything below them. others: the same without the caller, its parents and its helpers.
_osrc_strays_awk() {
  local group born; group="$(cat "$2/pgid" 2>/dev/null)" || group=""
  born="$(cat "$2/pid_start.utc" 2>/dev/null)" || born=""
  LC_ALL=C awk -v mode="$1" -v root="${3:-}" -v group="$group" -v born="$born" -v me="$$" -v id="${2##*/}" -v known="$2/children" '
    BEGIN { while ((getline line < known) > 0) { split(line, f, "|"); rec[f[1] "|" f[2]] = 1 } }
    $9 ~ /^[0-9][0-9][0-9][0-9]$/ {
      p = $1; parent[p] = $2; kids[$2] = kids[$2] " " p; pgid[p] = $3; order[++n] = p
      dead[p] = ($4 ~ /^Z/); start[p] = $5 " " $6 " " $7 " " $8 " " $9
      first = $10; sub(/.*\//, "", first); gsub(/[|]/, "", first); name[p] = first
      mux[p] = (first ~ /^(tmux|screen|SCREEN)(:|$)/); own[p] = ($0 ~ /outsourcerer\.sh/)
      service[p] = ($0 ~ /hub_server\.py/)
      if (match($0, /outsourcerer\.sh (--osrc-pinned-route [^ ]+ [^ ]+ )?__[a-z]/)) {
        verb = substr($0, RSTART + RLENGTH - 3) " "
        if (index(verb, "__runjob " id " ") == 1) { boss[p] = 1; if (!dead[p]) watched = 1 } else service[p] = 1
      }
      if ($0 ~ /team_guard\.py/) team[$3] = 1
    }
    function add(p) { if (!(p in job) && !(p in shared)) { job[p] = 1; todo[++last] = p } }
    function share(p) { if (!(p in shared) && !(p in boss) && !(alive && p == root)) { shared[p] = 1; line_up[++many] = p } }
    END {
      if (!n) exit 2
      alive = (mode == "trace" && root != "" && (root in parent) && born != "" && start[root] == born)
      for (i = 1; i <= n; i++) { p = order[i]; if (mux[p] || service[p] || (own[p] && pgid[p] != group && !(pgid[p] in team) && !((p "|" start[p]) in rec))) share(p) }
      for (at = 1; at <= many; at++) { m = split(kids[line_up[at]], f, " "); for (i = 1; i <= m; i++) share(f[i]) }
      if (alive) { job[root] = 1; todo[++last] = root }
      for (i = 1; i <= n; i++) { p = order[i]; if (((p "|" start[p]) in rec) || (alive && group != "" && pgid[p] == group)) add(p) }
      for (at = 1; at <= last; at++) { m = split(kids[todo[at]], f, " "); for (i = 1; i <= m; i++) add(f[i]) }
      for (p = me; mode == "others" && (p in parent) && !(p in mine); p = parent[p]) mine[p] = 1
      if (mode == "others") { below[1] = me; end = 1 }
      for (at = 1; at <= end; at++) { m = split(kids[below[at]], f, " "); for (i = 1; i <= m; i++) if (!(f[i] in mine)) { mine[f[i]] = 1; below[++end] = f[i] } }
      for (i = 1; i <= n; i++) { p = order[i]; if ((p in job) && !(alive && p == root) && !dead[p] && !(p in mine)) { print p "|" start[p] "|" name[p]; some = 1 } }
      if (!some && watched) exit 4
    }'
}

# _osrc_strays_clear <job-dir>: nothing in the record runs any more. Emptied in place with the age of the job's
# end, so clearing it does not make an old folder look new to cleanup.
_osrc_strays_clear() {
  { : > "$1/children" && touch -r "$1/status" "$1/children"; } 2>/dev/null || :
}

# _osrc_strays_note <job-dir> <root-pid>: the supervisor's own rewrite of the record. Never fails it.
_osrc_strays_note() {
  local ps rows new="$1/children.$$"
  ps="$(_osrc_strays_ps)" || return 0
  rows="$(_osrc_strays_awk trace "$1" "$2" <<<"$ps")"; case "$?" in 0|4) ;; *) return 0 ;; esac
  if [ -z "$rows" ]; then [ ! -s "$1/children" ] || _osrc_strays_clear "$1"; return 0; fi
  { printf '%s\n' "$rows" > "$new" && mv -f "$new" "$1/children"; } 2>/dev/null || rm -f "$new" 2>/dev/null
  return 0
}

# _osrc_strays_settle <job-dir> <rows>: bring an ended job's record up to date. Adding is always safe; emptying
# needs the lock and a second look, since another reader may just have added a child this one could not see.
_osrc_strays_settle() {
  local new="" rows ps lock="$OSRC_HOME/strays"
  if [ -n "$2" ]; then
    new="$(LC_ALL=C grep -vxF -f "$1/children" <<<"$2")"
    [ -n "$new" ] || return 0
  fi
  if ! _osrc_guarded_mutex_acquire "$lock" 2>/dev/null; then
    [ -z "$new" ] || { printf '%s\n' "$new" >> "$1/children"; } 2>/dev/null; return 0
  fi
  if [ -n "$new" ]; then { printf '%s\n' "$new" >> "$1/children"; } 2>/dev/null
  elif ps="$(_osrc_strays_ps)" && rows="$(_osrc_strays_awk left "$1" <<<"$ps")" && [ -z "$rows" ]; then _osrc_strays_clear "$1"; fi
  _osrc_guarded_mutex_release "$lock" 2>/dev/null || :
}

# _osrc_strays_left <job-dir> [others] -> "pid|start|name" lines. rc 0 some, 1 none, 2 cannot tell, 3 only
# the processes this very command runs under (asked with "others").
_osrc_strays_left() {
  local rows ps st="" rc=0
  [ -s "$1/children" ] || return 1
  # The state first: a process list from before the end says nothing about what the job left.
  read -r st 2>/dev/null < "$1/status"
  ps="$(_osrc_strays_ps)" || return 2
  rows="$(_osrc_strays_awk left "$1" <<<"$ps")" || rc=$?
  case "$rc" in 0) ;; 4) return 1 ;; *) return 2 ;; esac
  if _osrc_job_ended "$st"; then _osrc_strays_settle "$1" "$rows"; fi
  [ -n "$rows" ] || return 1
  if [ "${2:-}" = others ]; then
    rows="$(_osrc_strays_awk others "$1" <<<"$ps")"
    [ -n "$rows" ] || return 3
  fi
  printf '%s\n' "$rows"
}

# _osrc_strays_report <job-dir>: one line per process an ended job left running. Names only, never the full
# command: it can hold a key.
_osrc_strays_report() {
  local left pid start name use st=""
  [ -s "$1/children" ] || return 0
  read -r st 2>/dev/null < "$1/status"; _osrc_job_ended "$st" || return 0
  left="$(_osrc_strays_left "$1" others)" || return 0
  echo "[outsourcerer] job ${1##*/} ended ($st) but left these running:"
  while IFS='|' read -r pid start name; do
    use="$(LC_ALL=C ps -o etime=,pcpu= -p "$pid" 2>/dev/null | awk '{ print "up " $1 ", " $2 "% CPU" }')"
    echo "  $name (pid $pid${use:+, $use})"
  done <<<"$left"
  echo "  Stop them if nobody needs them: $0 cancel ${1##*/} --strays"
}

# _osrc_strays_all: the same for every job, for `cleanup`.
_osrc_strays_all() {
  local f
  for f in "$OSRC_JOBS"/*/children; do [ ! -s "$f" ] || _osrc_strays_report "${f%/children}"; done
}

# _osrc_strays_hold <job-dir> -> 0 while its folder is the only proof of whose a running process is.
_osrc_strays_hold() {
  local rc=0
  _osrc_strays_left "$1" >/dev/null || rc=$?
  [ "$rc" != 1 ]
}

# _osrc_strays_stop <job-dir>: rc 0 when none is left, 1 when one survived, 2 when nothing could be checked.
# The start time is read again before each signal, so a number that now belongs to another program is skipped.
_osrc_strays_stop() {
  local sig left rc pid start n=0 tries
  for sig in TERM KILL; do
    rc=0; left="$(_osrc_strays_left "$1" others)" || rc=$?
    case "$rc" in
      1|3) break ;;
      2) if [ "$n" = 0 ]; then echo "could not check what ${1##*/} left running, so nothing was stopped" >&2
         else echo "asked $n process(es) to stop, but could not check whether they did" >&2; fi; return 2 ;;
    esac
    while IFS='|' read -r pid start _; do
      _osrc_disk_same "$pid" "$start" utc && kill "-$sig" "$pid" 2>/dev/null && [ "$sig" = TERM ] && n=$((n+1))
    done <<<"$left"
    for tries in 1 2 3 4 5 6 7 8 9 10; do   # an unreadable ps is no sign that they are gone
      rc=0; _osrc_strays_left "$1" others >/dev/null || rc=$?
      case "$rc" in 1|3) break ;; esac; sleep 0.2
    done
  done
  rc=0; _osrc_strays_left "$1" others >/dev/null || rc=$?
  if [ "$rc" = 3 ]; then echo "stopped $n process(es). This command runs under something ${1##*/} started, so that was not stopped" >&2; return 1; fi
  if [ "$rc" = 2 ]; then echo "could not check whether what ${1##*/} left running has stopped" >&2; return 2; fi
  if [ "$rc" = 0 ]; then echo "some processes ${1##*/} left behind are still running" >&2; _osrc_strays_report "$1" >&2; return 1; fi
  echo "stopped $n process(es) that ${1##*/} left running"
}
