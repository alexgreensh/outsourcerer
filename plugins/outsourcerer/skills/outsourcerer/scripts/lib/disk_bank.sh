#!/usr/bin/env bash
# lib/disk_bank.sh — process identities and the pause-time bank for lib/disk_policy.sh.
# `ps -o lstart` prints a start time in the caller's time zone, and the pausing monitor and a later
# resumer can run with different TZ values. Disk records therefore store identities in UTC, and a
# check also accepts the caller's and the system zone, for records written before that.
# The bank (<job>/disk-paused-secs) is three lines: total seconds paused, the since of the pause it
# last banked, and the time it banked that pause up to, so a pause is never counted twice.
# Sourced by outsourcerer.sh; defines functions only, runs nothing at load time.

# _osrc_disk_ident <pid> -> the process's start identity in UTC; fails when it cannot be read.
_osrc_disk_ident() { ( TZ=UTC0; export TZ; _pid_start_identity "$1" 2>/dev/null ); }

# _osrc_disk_same <pid> <identity> -> 0 when pid is alive and still that process.
_osrc_disk_same() {
  case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
  [ -n "$2" ] && kill -0 "$1" 2>/dev/null || return 1
  [ "$(_osrc_disk_ident "$1")" = "$2" ] && return 0
  [ "${3:-}" != utc ] || return 1
  [ "$(_pid_start_identity "$1" 2>/dev/null)" = "$2" ] && return 0
  [ "$( unset TZ; _pid_start_identity "$1" 2>/dev/null)" = "$2" ]
}

# _osrc_disk_file_match <pid> <file> -> 0 when the start time a launcher wrote to <file> (in its own
# zone) is this pid's, read in the caller's zone, the system zone or UTC.
_osrc_disk_file_match() {
  _pid_start_file_match "$1" "$2" >/dev/null 2>&1 && return 0
  ( unset TZ; _pid_start_file_match "$1" "$2" >/dev/null 2>&1 ) && return 0
  ( TZ=UTC0; export TZ; _pid_start_file_match "$1" "$2" >/dev/null 2>&1 )
}

# _osrc_disk_paused_secs <jd> [now] -> total seconds the job has spent disk-paused, including an
# ongoing pause (read from the record or a resume claim on it). The watchdog subtracts this from
# its wall-clock deadlines.
_osrc_disk_paused_secs() {
  local t="" bs="" bu="" s f e c now="${2:-$(date +%s)}"
  { read -r t; read -r bs; read -r bu; } 2>/dev/null < "$1/disk-paused-secs"; case "$t" in ''|*[!0-9]*) t=0 ;; esac
  case "$bu" in ''|*[!0-9]*) bu=0 ;; esac
  s="$(sed -n 's/^since|//p' "$1/disk-paused" "$1"/.resuming.disk-paused.* "$1/disk-paused.identity" 2>/dev/null | head -1)"
  case "$s" in ''|*[!0-9]*) s="" ;; esac
  if [ -n "$s" ]; then
    [ "$s" = "$bs" ] && [ "$bu" -gt "$s" ] && s="$bu"   # this pause is banked up to bu already
    [ "$now" -gt "$s" ] && t=$(( t + now - s ))
  fi
  for f in "$1"/disk-paused.unbanked.*; do   # pauses whose bank write failed (full disk)
    [ -f "$f" ] || continue
    for c in "$1"/.resuming.disk-paused.*; do [ "$c" -ef "$f" ] && continue 2; done   # counted as the claim
    e="${f##*.}"; s="$(sed -n 's/^since|//p' "$f" 2>/dev/null)"
    case "$e:$s" in *[!0-9:]*|:*|*:) continue ;; esac
    [ "$s" = "$bs" ] && [ "$bu" -gt "$s" ] && s="$bu"
    [ "$e" -ge "$s" ] && t=$(( t + e - s ))
  done
  printf '%s' "$t"
}
