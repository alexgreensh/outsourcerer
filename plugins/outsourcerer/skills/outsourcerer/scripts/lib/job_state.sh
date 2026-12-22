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
    failed|wedged|timeout|blocked|permission-blocked|error|killed) _OSRC_JO=failed ;;
    launching|running|'stalled?'|'exploring?'|no-progress-writes|starting|queued|waiting|working|live|'') _OSRC_JO=running ;;
    *) _OSRC_JO=stopped ;;
  esac
}

# _osrc_job_cancel_requested <job-dir> -> 0 once `cancel` was asked for. A marker, not the status word:
# the worker overwrites the word when it starts, which is how a job canceled while launching ran anyway.
_osrc_job_cancel_requested() { [ -f "$1/cancel-requested" ]; }
_osrc_job_mark_canceled() { echo canceled > "$1/status"; printf 'canceled:operator\n' > "$1/reason" 2>/dev/null || true; }

cmd_cancel() {
  local id="${1:-}"; [ -n "$id" ] || die "cancel needs a job id"
  local jd="$OSRC_JOBS/$id"; [ -d "$jd" ] || die "no such job: $id"
  # A job that already ended keeps its ending: canceling a finished job used to relabel its result.
  local st; st="$(_reconcile_status "$id" 2>/dev/null)"
  # Marker first, then the pid: _supervise writes the pid, then reads the marker, so one of the two
  # always sees the other and a job canceled while it launches cannot start (lib/job_state.sh).
  _osrc_job_ended "$st" || : > "$jd/cancel-requested"
  local pid; pid="$(cat "$jd/pid" 2>/dev/null)"
  [ -n "$pid" ] && _kill_job "$jd" "$pid"
  if _osrc_job_ended "$st"; then echo "$id had already ended ($st); its result is unchanged"
  else _osrc_job_mark_canceled "$jd"; echo "canceled $id"; fi
  _osrc_disk_resume_rec "$jd/disk-paused" 2>/dev/null   # disk-paused: SIGCONT so the TERM lands and the supervisor reaps
  # DISCLOSED limitation: Cline's hub/spoke topology can detach spokes outside this job's tree, which
  # _kill_tree may not reach; warn so the operator can check for survivors.
  local _clane; _clane="$(jq -r '.lane // .provider // ""' "$jd/meta.json" 2>/dev/null)"
  case "$_clane" in
    cline) echo "  warning: Cline uses detached hub/spoke processes — a spoke may survive this cancel. Check with: pgrep -fl cline" >&2 ;;
  esac
}
