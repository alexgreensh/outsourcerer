# shellcheck shell=bash
# lib/strays.sh -- processes a job started and left running. Sourced by outsourcerer.sh; functions only.
#
# A child in its own process group outlives the job: the group kill does not reach it, and once its parent
# is gone nothing links it to the job. So the supervisor writes down the job's processes while they can
# still be traced, in <job-dir>/children, one "pid|start time in UTC|name" per line.
#
#   traced      _osrc_strays_note, every supervisor poll: only processes alive now stay in the file
#   left behind the job ended and a traced process still runs with the same start time
#   stopped     `cancel <id> --strays`, the only thing that stops one: a worker may have been asked to
#               leave a server running, so the end of the job never does
#   unknown     ps gave nothing (a sandbox, Git Bash): the file stays as it was and nothing is stopped
#
# Not traced: a process that started and lost its parent between two polls, outside the job's group.
# Never counted: tmux and screen (shared, and other people's panes run under them) and Outsourcerer's own
# detached processes (another job, Mission Control), with everything below them.

_osrc_strays_ps() { ( export LC_ALL=C TZ=UTC0; ps -axww -o pid=,ppid=,pgid=,stat=,lstart=,command= 2>/dev/null ); }

# _osrc_strays_awk <mode> <job-dir> [root-pid]: reads _osrc_strays_ps. rc 2 when it was empty.
#   note: every live process of the job, for the file. left: the recorded ones, without the caller's own parents.
_osrc_strays_awk() {
  local group; group="$(cat "$2/pgid" 2>/dev/null)" || group=""
  LC_ALL=C awk -v mode="$1" -v root="${3:-}" -v group="$group" -v me="$$" -v known="$2/children" '
    BEGIN { while ((getline line < known) > 0) { split(line, f, "|"); rec[f[1]] = f[2] } }
    $9 ~ /^[0-9][0-9][0-9][0-9]$/ {
      p = $1; parent[p] = $2; kids[$2] = kids[$2] " " p
      dead[p] = ($4 ~ /^Z/); start[p] = $5 " " $6 " " $7 " " $8 " " $9
      first = $10; sub(/.*\//, "", first); gsub(/[|]/, "", first); name[p] = first
      shared[p] = (first ~ /^(tmux|screen|SCREEN)(:|$)/) || ($0 ~ /outsourcerer\.sh|hub_server\.py/ && $3 != group)
      ours[p] = (group != "" && $3 == group); order[++n] = p
    }
    # A recorded process can turn into a shared one (exec), so that is asked every time.
    function add(p) { if (!(p in job) && !shared[p]) { job[p] = 1; todo[++last] = p } }
    END {
      if (!n) exit 2
      for (p = me; mode == "left" && (p in parent) && !(p in mine); p = parent[p]) mine[p] = 1
      if (mode == "note" && (root in parent)) { job[root] = 1; todo[++last] = root }
      for (i = 1; i <= n; i++) { p = order[i]; if (((p in rec) && rec[p] == start[p]) || ((root in parent) && ours[p])) add(p) }
      for (at = 1; mode == "note" && at <= last; at++) { m = split(kids[todo[at]], f, " "); for (i = 1; i <= m; i++) add(f[i]) }
      for (i = 1; i <= n; i++) { p = order[i]; if ((p in job) && p != root && !dead[p] && !(p in mine)) print p "|" start[p] "|" name[p] }
    }'
}

# _osrc_strays_note <job-dir> [root-pid] [ps-rows]: rewrite the record. Without a root, what is recorded and
# everything below it: a leftover keeps starting children after the job ends. Never fails the supervisor.
_osrc_strays_note() {
  local rows new="$1/children.$$"
  rows="$(if [ "$#" -gt 2 ]; then printf '%s\n' "$3"; else _osrc_strays_ps; fi | _osrc_strays_awk note "$1" "${2:-}")" || return 0
  if [ -z "$rows" ]; then rm -f "$1/children" 2>/dev/null; return 0; fi
  { printf '%s\n' "$rows" > "$new" && mv -f "$new" "$1/children"; } 2>/dev/null || rm -f "$new" 2>/dev/null
  return 0
}

# _osrc_strays_left <job-dir> -> "pid|start|name" lines. rc 0 some, 1 none, 2 cannot tell.
_osrc_strays_left() {
  local rows ps
  [ -s "$1/children" ] || return 1
  ps="$(_osrc_strays_ps)"; [ -n "$ps" ] || return 2
  _osrc_strays_note "$1" "" "$ps"
  rows="$(_osrc_strays_awk left "$1" <<<"$ps")" || return 2
  [ -n "$rows" ] || return 1
  printf '%s\n' "$rows"
}

# _osrc_strays_report <job-dir>: one line per process an ended job left running. Names only, never the full
# command: it can hold a key.
_osrc_strays_report() {
  local left pid start name use st=""
  [ -s "$1/children" ] || return 0
  read -r st 2>/dev/null < "$1/status"; _osrc_job_ended "$st" || return 0
  left="$(_osrc_strays_left "$1")" || return 0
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
    rc=0; left="$(_osrc_strays_left "$1")" || rc=$?
    case "$rc" in
      1) break ;;
      2) echo "could not check what ${1##*/} left running, so nothing was stopped" >&2; return 2 ;;
    esac
    while IFS='|' read -r pid start _; do
      _osrc_disk_same "$pid" "$start" utc && kill "-$sig" "$pid" 2>/dev/null && [ "$sig" = TERM ] && n=$((n+1))
    done <<<"$left"
    tries=0; while [ "$tries" -lt 10 ] && _osrc_strays_left "$1" >/dev/null; do sleep 0.2; tries=$((tries+1)); done
  done
  rc=0; _osrc_strays_left "$1" >/dev/null || rc=$?
  if [ "$rc" = 2 ]; then echo "could not check whether what ${1##*/} left running has stopped" >&2; return 2; fi
  if [ "$rc" = 0 ]; then echo "some processes ${1##*/} left behind are still running" >&2; _osrc_strays_report "$1" >&2; return 1; fi
  rm -f "$1/children" 2>/dev/null
  echo "stopped $n process(es) that ${1##*/} left running"
}
