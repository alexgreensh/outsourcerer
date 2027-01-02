# shellcheck shell=bash
# lib/strays.sh -- processes a job started and left running. Sourced by outsourcerer.sh; functions only.
#
# A child in its own process group outlives the job: the group kill does not reach it, and once its parent
# is gone nothing links it to the job. So the supervisor writes down the job's processes while they can
# still be traced, in <job-dir>/children, one "pid|start time in UTC|name" per line. Empty means none.
#
#   traced      _osrc_strays_note, every supervisor poll, around every stop and once at the end: only processes alive now stay in the file
#   left behind the job ended and a traced process still runs with the same start time
#   stopped     `cancel <id> --strays`, the only thing that stops one: a worker may have been asked to
#               leave a server running, so the end of the job never does
#   unknown     ps failed or gave nothing (a sandbox, Git Bash): the file stays and nothing is stopped
#
# The supervisor replaces the file while the job runs, and nobody else writes it then. After the end, readers only
# ever add lines. "Nothing left" is a copy of exactly the lines that were checked, in children.none: a line another
# reader adds meanwhile makes the two differ, so it can never be lost. No lock is needed.
# A job reads as ended a little before its supervisor is gone (it writes the state, then kills), so while the
# supervisor lives nothing is called finished.
#
# Not traced: a process that started and lost its parent between two polls, outside the job's group.
# Never counted: tmux and screen (shared, and other people's panes run under them) and Outsourcerer's own
# detached processes (another job, Mission Control, the watcher, a heartbeat: hub_server.py or an internal "__"
# command), with everything below them, in whatever group they run. Any other Outsourcerer command counts only in
# the job's group, in a team worker's, or when it was recorded before. What a process is comes from the program it
# runs, never from its other arguments: a worker's prompt can name any of these.

unset _OSRC_LIBEND_STRAYS   # set again on the last line: every stop of a job goes through this file
_osrc_strays_ps() { ( export LC_ALL=C TZ=UTC0; ps -axww -o pid=,ppid=,pgid=,stat=,lstart=,command= 2>/dev/null ); }

# _osrc_strays_awk <mode> <job-dir> [root-pid]: reads _osrc_strays_ps. rc 2 when it was empty, 4 when nothing was
# found but the job's own supervisor still runs.
#   trace: the job's live processes, from its main process, its group and the record. The main process counts
#          only with the start time written at launch, since its number can be reused within one poll. Once it is
#          gone, a group without a leader is still the job's: its number is not reused while anyone is in it.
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
      mux[p] = (first ~ /^(tmux|screen|SCREEN)(:|$)/)
      if ($0 ~ /outsourcerer|hub_server|team_guard/) {
        ran = program(); own[p] = (ran ~ /^outsourcerer(\.sh)?$/)
        if (ran == "hub_server.py" || (own[p] && args ~ /^watcher run( |$)/)) service[p] = 1
        else if (ran == "team_guard.py") team[$3] = 1
        else if (own[p] && args ~ /^__[a-z]/) {
          if (index(args " ", "__runjob " id " ") == 1) { boss[p] = 1; if (!dead[p]) watched = 1 } else service[p] = 1
        }
      }
    }
    function word() { match(args " ", / /); w = substr(args, 1, RSTART - 1); args = substr(args, RSTART + 1); sub(/^ +/, "", args); return w }
    # Asked of the shell: macOS awk gives up on the whole list when it is made to open a folder.
    function exists(f) {
      if (!(f in found)) found[f] = (!index(f, "\047") && system("test -f \047" f "\047") == 0)
      return found[f]
    }
    # The name of the script or program a line runs, with what follows it in args. "" for code given with -c or -m.
    function program(   i, at, sh, py, from) {
      args = $0; for (i = 1; i <= 9; i++) sub(/^ *[^ ]+/, "", args); sub(/^ +/, "", args); args = substr(args, 1, 4000)
      at = ENVIRON["HOME"]; if (at != "" && index(args, at "/") == 1) args = substr(args, length(at) + 1)   # it can hold spaces
      at = args; sub(/ .*/, "", at)
      sh = (at ~ /(^|\/|-)(ba|da|z|k)?sh[-0-9.]*$/); py = (at ~ /(^|\/)[Pp]ython[0-9.]*$/)
      if (sh || py) {
        word()
        while (args ~ /^[-+]/) {
          word(); if (w ~ (py ? "^-[A-Za-z]*[cm]$" : "^-[A-Za-z]*c[A-Za-z]*$")) return ""
          if (w ~ (py ? "^-[WX]$" : "^[-+][oO]$")) word()
        }
      }
      # A path can hold spaces, and ps does not show where it ends. So a longer one counts only when that file exists.
      at = args; sub(/ .*/, "", at)
      if ((sh || py) && args ~ /^\/[^ ]* .*\/(outsourcerer(\.sh)?|hub_server\.py|team_guard\.py)( |$)/ && !exists(at)) {
        for (from = 1; match(substr(args, from), /\/(outsourcerer(\.sh)?|hub_server\.py|team_guard\.py)( |$)/); from += RLENGTH) {
          from += RSTART - 1; at = substr(args, 1, from + RLENGTH - 1); sub(/ $/, "", at)
          if (exists(at)) { args = substr(args, from + 1); break }
        }
      }
      at = word(); sub(/.*\//, "", at)
      if (at ~ /^outsourcerer/ && args ~ /^--osrc-pinned-route /) { word(); word(); word() }
      return at
    }
    function add(p) { if (!(p in job) && !(p in shared)) { job[p] = 1; todo[++last] = p } }
    function share(p) { if (!(p in shared) && !(p in boss) && !(alive && p == root)) { shared[p] = 1; line_up[++many] = p } }
    END {
      if (!n) exit 2
      alive = (mode == "trace" && root != "" && (root in parent) && born != "" && start[root] == born)
      for (i = 1; i <= n; i++) { p = order[i]; if (mux[p] || service[p] || (own[p] && pgid[p] != group && !(pgid[p] in team) && !((p "|" start[p]) in rec))) share(p) }
      for (at = 1; at <= many; at++) { m = split(kids[line_up[at]], f, " "); for (i = 1; i <= m; i++) share(f[i]) }
      grouped = (group != "" && (alive || (mode == "trace" && root != "" && !(root in parent) && !(group in parent))))
      if (alive) { job[root] = 1; todo[++last] = root }
      for (i = 1; i <= n; i++) { p = order[i]; if (((p "|" start[p]) in rec) || (grouped && pgid[p] == group)) add(p) }
      for (at = 1; at <= last; at++) { m = split(kids[todo[at]], f, " "); for (i = 1; i <= m; i++) add(f[i]) }
      for (p = me; mode == "others" && (p in parent) && !(p in mine); p = parent[p]) mine[p] = 1
      if (mode == "others") { below[1] = me; end = 1 }
      for (at = 1; at <= end; at++) { m = split(kids[below[at]], f, " "); for (i = 1; i <= m; i++) if (!(f[i] in mine)) { mine[f[i]] = 1; below[++end] = f[i] } }
      for (i = 1; i <= n; i++) { p = order[i]; if ((p in job) && !(alive && p == root) && !dead[p] && !(p in mine)) { print p "|" start[p] "|" name[p]; some = 1 } }
      if (!some && watched) exit 4
    }'
}

# _osrc_strays_any <job-dir>: 0 while the record holds a line nobody has found finished yet.
_osrc_strays_any() { [ -s "$1/children" ] && ! cmp -s "$1/children" "$1/children.none"; }

# _osrc_strays_note <job-dir> <root-pid>: the supervisor's own rewrite of the record. Never fails it.
_osrc_strays_note() {
  local ps rows new="$1/children.$$"
  ps="$(_osrc_strays_ps)" || return 0
  rows="$(_osrc_strays_awk trace "$1" "$2" <<<"$ps")"; case "$?" in 0|4) ;; *) return 0 ;; esac
  if [ -z "$rows" ]; then [ ! -s "$1/children" ] || : > "$1/children"; return 0; fi
  { printf '%s\n' "$rows" > "$new" && mv -f "$new" "$1/children"; } 2>/dev/null || rm -f "$new" 2>/dev/null
  return 0
}

# _osrc_strays_kill <job-dir> <root-pid>: how a supervisor stops its own job. A look first, because what got away from
# the group is found only through its parents, and one after for what came in between. rc of the kill.
_osrc_strays_kill() {
  local rc=0
  _osrc_strays_note "$1" "$2"; _kill_job "$1" "$2" || rc=$?; _osrc_strays_note "$1" "$2"
  return "$rc"
}

# _osrc_strays_add <job-dir> <rows>: an ended job's record gains what its processes started since. It keeps the age
# of the job's end, so an old folder does not look new to cleanup.
_osrc_strays_add() {
  local new; new="$(LC_ALL=C grep -vxF -f "$1/children" <<<"$2")"
  [ -z "$new" ] || { printf '%s\n' "$new" >> "$1/children" && touch -r "$1/status" "$1/children"; } 2>/dev/null || :
}

# _osrc_strays_left <job-dir> [others] -> "pid|start|name" lines. rc 0 some, 1 none, 2 cannot tell, 3 only
# the processes this very command runs under (asked with "others").
_osrc_strays_left() {
  local rows ps st="" rc=0 look seen new
  for look in 1 2 3; do   # again only when another reader added a line during this look
    _osrc_strays_any "$1" || return 1
    # The state and the record first: a process list from before them says nothing about either.
    read -r st 2>/dev/null < "$1/status"; seen="$(cat "$1/children" 2>/dev/null)" || return 2
    ps="$(_osrc_strays_ps)" || return 2
    rows="$(_osrc_strays_awk left "$1" <<<"$ps")" || rc=$?
    case "$rc" in 0) ;; 4) return 1 ;; *) return 2 ;; esac
    [ -z "$rows" ] || break
    _osrc_job_ended "$st" || return 1
    new="$(mktemp "$1/children.XXXXXX" 2>/dev/null)" || return 2
    { printf '%s\n' "$seen" > "$new" && touch -r "$1/status" "$new" "$1/children" && mv -f "$new" "$1/children.none" && touch -r "$1/status" "$1"; } 2>/dev/null || { rm -f "$new"; return 2; }
  done
  [ -n "$rows" ] || return 2
  ! _osrc_job_ended "$st" || _osrc_strays_add "$1" "$rows"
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
  _osrc_strays_any "$1" || return 0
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
  for f in "$OSRC_JOBS"/*/children; do _osrc_strays_report "${f%/children}"; done
}

# _osrc_strays_hold <job-dir> -> 0 while its folder is the only proof of whose a running process is.
_osrc_strays_hold() {
  local rc=0
  _osrc_strays_left "$1" >/dev/null || rc=$?
  [ "$rc" != 1 ] || { _osrc_job_ended "$(cat "$1/status" 2>/dev/null)" && _osrc_strays_any "$1"; }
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
_OSRC_LIBEND_STRAYS=1   # last line: the loader proves this lib loaded whole (_osrc_spend_libs_ok)
