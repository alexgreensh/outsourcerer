#!/usr/bin/env bash
# lib/job_state.sh -- what a job's status word means, once. Every reader asks here instead of keeping
# its own list (nine hand-kept lists had drifted: a live job read as stopped, a wedged one as paused).
# Sourced by outsourcerer.sh; defines functions only, forks nothing. Bash 3.2 safe.
#
# The states and who writes them ($OSRC_JOBS/<id>/status):
#   launching           bg, before the detached worker is up
#   running             _supervise, once the delegate is about to start
#   stalled? exploring? no-progress-writes   _supervise warnings on a LIVE job; each can go back to running
#   done                clean exit, last marker OSRC::DONE
#   done?               clean exit without that marker: finished, not verified
#   blocked             last marker OSRC::BLOCKED / NEED_INPUT, or parked at its cash cap
#   permission-blocked  stopped at an approval nobody can answer
#   failed              nonzero exit, empty output, refused launch, or a launch that never came up
#   wedged timeout      stopped by the watchdog
#   interrupted         its processes are gone and nothing recorded an ending (_reconcile_status)
#   (left behind)       not a state: an ended job whose own processes still run. lib/strays.sh has that map.
#   canceled            `cancel`. Final: a worker still launching must not start, and a job that already
#                       ended keeps its own ending
# launching and the live states move forward only; an ended state never changes.

# _osrc_job_ended <status> -> 0 when the job is over.
_osrc_job_ended() {
  case "${1:-}" in done|'done?'|failed|blocked|permission-blocked|timeout|wedged|interrupted|canceled) return 0 ;; esac
  return 1
}

# _osrc_job_outcome <status> -> _OSRC_JO: running | finished | unverified | failed | stopped (the History words).
_osrc_job_outcome() {
  case "${1:-}" in
    done|succeeded|success) _OSRC_JO=finished ;;
    'done?') _OSRC_JO=unverified ;;
    failed|wedged|timeout|error|killed) _OSRC_JO=failed ;;   # blocked jobs stopped to ask: stopped, below
    launching|running|'stalled?'|'exploring?'|no-progress-writes|starting|queued|waiting|working|live|'') _OSRC_JO=running ;;
    *) _OSRC_JO=stopped ;;
  esac
}

# _osrc_job_cancel_requested <job-dir> -> 0 once `cancel` was asked for. A marker, not the status word:
# the worker overwrites the word when it starts, which is how a job canceled while launching ran anyway.
_osrc_job_cancel_requested() { [ -f "$1/cancel-requested" ]; }
_osrc_job_survivors() {
  if [ -f "$1/tokencap.json" ]; then
    : > "$1/kill-survivors-remain"
    : > "$1/.token-unknown"
  fi
  printf 'kill-survivors-remain\n' >> "$1/reason" 2>/dev/null || true
}
_osrc_job_mark_canceled() {
  echo canceled > "$1/status" || return 1
  printf 'canceled:operator\n' > "$1/reason" 2>/dev/null || true
  if [ -f "$1/kill-survivors-remain" ]; then printf 'kill-survivors-remain\n' >> "$1/reason"; fi
}
# _osrc_cancel_wins <job-dir>: rc 0 when this launch was canceled, and then says so in the job's status.
_osrc_cancel_wins() {
  _osrc_job_cancel_requested "$1" || return 1
  _osrc_job_mark_canceled "$1"; echo 130 > "$1/exit" || true   # a full disk never lets a canceled worker start
}
# _osrc_job_refused <job-dir> <reason> <provider> <model> <verb>: the job ends before its worker exists. Its plan
# reads zero tokens from the folder, and from the ledger once cleanup has removed the folder.
_osrc_job_refused() {
  : > "$1/never-started"
  printf '%s\n' "$2" > "$1/reason" 2>/dev/null || true
  echo 1 > "$1/exit" 2>/dev/null || true
  if _osrc_job_cancel_requested "$1"; then _osrc_job_mark_canceled "$1"; else echo failed > "$1/status"; fi
  [ ! -f "$1/task_ref" ] || OSRC_LEDGER_FORCE=1 OSRC_JOB_DIR="$1" record_ledger "$3" "$4" "" "$5" "job:${1##*/}" 0 || true
}
# Return 0 for survivors, 1 for an empty group and 2 if we cannot tell.
_osrc_job_group_left() {
  local group rows
  group="$(tr -d '[:space:]' < "$1/pgid")" || return 2
  case "$group" in ''|0|1|*[!0-9]*) return 2 ;; esac
  rows="$(ps -axo pgid=,stat= 2>/dev/null)" && [ -n "$rows" ] || return 2
  awk -v g="$group" '$1 == g && $2 !~ /^Z/ { f = 1 } END { exit !f }' <<<"$rows"
}

# _osrc_start_utc <pid> <start-file>: the same start time in UTC, as <start-file>.utc. ps prints it in the caller's
# zone, so a job started under another TZ read as a stranger and cancel left it running. <start-file> itself stays
# in the local zone for versions before 0.20. Write this one first: readers go by <start-file> being there.
_osrc_start_utc() { ( export TZ=UTC0; _pid_start_identity "$1" 2>/dev/null ) > "$2.utc" 2>/dev/null || :; }

# _osrc_cc_answer <out.log>: Claude's final message from its event stream. The log opens with plain launch lines,
# so each line is parsed alone: one that is not JSON used to fail the whole read and print the raw log instead.
# It counts only as the last thing the job said: our own lines and more events may follow it, other text may not.
# So a failed try before a plain-text retry, or an example a text-only worker printed, is never taken for the answer.
_osrc_cc_answer() {
  jq -nRr 'reduce inputs as $l (null; [$l | fromjson? | objects | select(.type | type == "string")] as $o
    | if $o != [] then (if $o[0].type == "result" then $o[0].result else . end)
      elif ($l | test("^(>>> |\\[(keycard|outsourcerer)\\]|\\s*$)")) then . else null end) // empty' "$1" 2>/dev/null
}

# _osrc_piped_task: the task text for `bg ... -`. A worker that gets a bare dash has nothing to do. A text that
# starts with a dash gets a line break first, so it is never read as a flag.
_osrc_piped_task() {
  local t="" max="${_OSRC_ARG_MAX:-120000}"
  case "${OSTYPE:-}" in msys*|cygwin*|win32*) max="${_OSRC_ARG_MAX:-24000}" ;; esac   # the system's limit for one argument
  [ -t 0 ] || t="$(cat)"
  case "$t" in *[![:space:]]*) ;;
    *) die 'bg: "-" reads the task from a pipe or file, and nothing was there. Nothing was started. Example: bg run - < brief.md' ;; esac
  [ "$(printf '%s' "$t" | wc -c)" -le "$max" ] ||
    die "bg: the piped task is longer than $max bytes. Nothing was started. Save it as a file in the project and name that file in a short task."
  case "$t" in -*) printf '\n' ;; esac
  printf '%s' "$t"
}

# _osrc_bg_task <verb> [flags] <task...>: rc 1 when there are only flags. Sets _BG_ARGV, with the piped text in
# place of a task that is exactly "-". A dash that is a flag's value, follows "--" or is one word of several stays.
_osrc_bg_task() {
  local i=1 a at=0 words=0 skip=0 sep=0 text
  for a in "$@"; do
    if [ "$i" = 1 ]; then i=2; continue; fi          # position 1 is the verb
    if [ "$skip" = 1 ]; then skip=0                  # this is a flag's value
    elif [ "$sep" = 1 ]; then words=$((words+1))
    else case "$a" in
      -m|--model|--tier|--with|--perm|--account|--cap|--trust-lane|--effort|--reasoning|--provider) [ "$words" != 0 ] || skip=1 ;;
      --perm=*|--cap=*|--provider=*|--allow-downgrade|--force-lane|--spend-ok|--no-advise|--cloud-ack|--wait|--foreground) ;;
      --) sep=1 ;;                                   # whatever follows is the task
      *) words=$((words+1)); at="$i" ;;
    esac; fi
    i=$((i+1))
  done
  [ "$words" != 0 ] || return 1
  _BG_ARGV=("$@")
  if [ "$words" = 1 ] && [ "$at" = "$#" ] && [ "${!#}" = - ]; then
    text="$(_osrc_piped_task)" || exit 1
    _BG_ARGV=("${@:1:$#-1}" "$text")
  fi
}

# _osrc_pid_write <pid> <file>: the file appears with the pid already in it, never empty.
_osrc_pid_write() {
  { printf '%s\n' "$1" > "$2.new" && mv -f "$2.new" "$2"; } 2>/dev/null && return 0
  rm -f "$2.new" 2>/dev/null; printf '%s\n' "$1" > "$2"   # Windows refuses the move while someone reads the old file
}

# _osrc_supervisor_record <job-dir>: this process watches the job. If it dies while the worker runs on, no stall
# or time limit can fire, so readers check it too. The start time is in the C locale, as _pid_start_identity
# prints it; readers use _pid_start_file_match, which also accepts records from older versions.
_osrc_supervisor_record() {
  rm -f "$1/supervisor_pid_start" "$1/supervisor_pid_start.utc" 2>/dev/null   # an earlier run's would call us a stranger
  _osrc_pid_write "$$" "$1/supervisor_pid"
  _osrc_start_utc "$$" "$1/supervisor_pid_start"
  _pid_start_identity "$$" > "$1/supervisor_pid_start" 2>/dev/null || true
}

# _osrc_job_pid_alive <job-dir> <pid> -> 0 while the job's own process still runs: not a zombie, and not
# another program that was given the same pid later.
_osrc_job_pid_alive() {
  local rc=0
  case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$2" 2>/dev/null || return 1
  case "$(ps -o stat= -p "$2" 2>/dev/null)" in *Z*) return 1 ;; esac
  _pid_start_file_match "$2" "$1/pid_start" || rc=$?
  [ "$rc" != 1 ]
}

# cmd_cancel <id>: rc 0 once the job is stopped (or had already ended), 1 when it could not be stopped.
cmd_cancel() {
  local id="${1:-}"; [ -n "$id" ] || die "cancel needs a job id"
  case "$id" in .|..|*/*) die "not a job id: $id" ;; esac
  local jd="$OSRC_JOBS/$id"; [ -d "$jd" ] || die "no such job: $id"
  local st pid now ended=0 guess=0 left=0 rc=0 warn=0 grp=0; st="$(_reconcile_status "$id" 2>/dev/null)"
  # A launch with no process after its grace time reads as failed, but that is a guess: the worker may still
  # come up. No pid, no exit code and the "stillborn" note say it is the guess, so it is canceled like a live one.
  if [ "$st" = failed ] && [ ! -e "$jd/pid" ] && [ ! -e "$jd/exit" ]; then
    case "$(head -c 9 "$jd/error" 2>/dev/null)" in stillborn) guess=1 ;; esac
  fi
  [ "$guess" = 1 ] || ! _osrc_job_ended "$st" || ended=1
  if [ "${2:-}" = --strays ] && [ "$ended" = 1 ]; then
    # A supervisor writes the ending before it stops the job. If it died in between, the main process still runs.
    pid="$(cat "$jd/pid" 2>/dev/null)"
    if [ ! -f "$jd/t3-job" ] && _osrc_job_pid_alive "$jd" "$pid" && _pid_start_file_match "$pid" "$jd/pid_start"; then
      _osrc_strays_left "$jd" >/dev/null   # on record before their parent goes
      _kill_job "$jd" "$pid"
      if _osrc_job_pid_alive "$jd" "$pid"; then echo "the main process of $id ($pid) is still running after the kill" >&2; rc=1
      else echo "stopped the main process of $id, which was still running"; fi
      ! _osrc_strays_any "$jd" || _osrc_strays_stop "$jd" || rc=$?
      return "$rc"
    fi
    if _osrc_strays_any "$jd"; then _osrc_strays_stop "$jd"; else echo "$id left nothing running that was recorded"; fi; return
  fi
  if [ -f "$jd/t3-job" ]; then
    if [ "$ended" = 1 ]; then echo "$id had already ended ($st)"; _osrc_strays_report "$jd" >&2; return 0; fi
    if [ "${2:-}" = --let-go ]; then _t3_let_go "$jd"; else _t3_stop "$jd"; fi || rc=$?
    [ "${2:-}" != --strays ] || echo "  once it has ended, run this again to stop what it left running" >&2
    return "$rc"
  fi
  [ "${2:-}" != --let-go ] || die "--let-go is only for T3 jobs"
  case "${2:-}" in ''|--strays) ;; *) die "cancel does not know $2 (only --strays)" ;; esac
  # Marker first, then the pid: _supervise writes the pid, then reads the marker, so one of the two
  # always sees the other and a job canceled while it launches cannot start.
  if [ "$ended" = 0 ] && ! { : > "$jd/cancel-requested"; } 2>/dev/null; then
    echo "could not cancel $id: its folder cannot be written ($jd), so it may still be running" >&2; return 1
  fi
  pid="$(cat "$jd/pid" 2>/dev/null)"
  # _kill_job never signals a pid that now belongs to another program. An ended job's pid is likely reused, so
  # there the start time must be on record and match; no record means no signal.
  if [ -n "$pid" ] && { [ "$ended" = 0 ] || _pid_start_file_match "$pid" "$jd/pid_start"; }; then _kill_job "$jd" "$pid" || left=1; fi
  _osrc_disk_resume_rec "$jd/disk-paused" 2>/dev/null   # disk-paused: SIGCONT so the TERM lands and the supervisor reaps
  # Its main process can be gone while a child in its group lives on. Say so; never kill on the number alone.
  if [ -s "$jd/pgid" ] && _osrc_job_group_left "$jd"; then sleep 0.3; _osrc_job_group_left "$jd" && warn=1; fi
  if [ "$warn" = 1 ] && [ -f "$jd/tokencap.json" ]; then _osrc_job_survivors "$jd"; fi
  now="$(cat "$jd/status" 2>/dev/null)"
  if [ "$ended" = 1 ]; then echo "$id had already ended ($st); its result is unchanged"
  elif [ -n "$pid" ] && _osrc_job_pid_alive "$jd" "$pid"; then
    echo "could not cancel $id: process $pid is still running after the kill" >&2; return 1
  elif [ "$guess" = 0 ] && [ "$now" != canceled ] && [ "$now" != interrupted ] && _osrc_job_ended "$now"; then
    # It finished by itself while cancel was on its way: a real ending is kept.
    rm -f "$jd/cancel-requested" 2>/dev/null; echo "$id ended by itself first ($now); its result is unchanged"
  elif ! _osrc_job_mark_canceled "$jd" 2>/dev/null; then
    echo "stopped $id, but its status could not be written ($jd)" >&2; rc=1
  elif [ "$warn" = 1 ]; then warn=0 grp=1
    [ -f "$jd/tokencap.json" ] || printf 'kill-survivors-remain\n' >> "$jd/reason" 2>/dev/null
    echo "canceled $id, but some of its processes are still running (group $(cat "$jd/pgid" 2>/dev/null))" >&2; rc=1
  else echo "canceled $id"; fi
  if [ "$warn" = 1 ]; then
    echo "  warning: something in its process group $(cat "$jd/pgid" 2>/dev/null) is still running, probably a child it left behind. Look: ps -axo pid,pgid,command | awk '\$2 == $(cat "$jd/pgid" 2>/dev/null)'" >&2; rc=1
  fi
  # DISCLOSED limitation: Cline's hub/spoke topology can detach spokes outside this job's tree, which
  # _kill_tree may not reach; warn so the operator can check for survivors.
  local _clane; _clane="$(jq -r '.lane // .provider // ""' "$jd/meta.json" 2>/dev/null)"
  case "$_clane" in
    cline) echo "  warning: Cline uses detached hub/spoke processes, and a spoke may survive this cancel. Look: ps -axo pid,command | awk '/[c]line/'" >&2 ;;
  esac
  if [ "${2:-}" = --strays ] && _osrc_strays_any "$jd"; then
    # What survived in its group is one of those: once it is stopped too, the cancel worked after all.
    local gone=0; _osrc_strays_stop "$jd" || gone=$?
    if [ "$gone" != 0 ]; then rc="$gone"; elif [ "$grp" = 1 ]; then _osrc_job_group_left "$jd" || gone=$?; [ "$gone" != 1 ] || rc=0; fi
  else _osrc_strays_report "$jd" >&2; fi
  return "$rc"
}
_OSRC_LIBEND_JOBSTATE=1   # last line: the loader proves this lib loaded whole (_osrc_spend_libs_ok)
