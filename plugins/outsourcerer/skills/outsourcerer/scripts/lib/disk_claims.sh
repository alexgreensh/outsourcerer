#!/usr/bin/env bash
# lib/disk_claims.sh — resume claims on disk-pause records (lib/disk_policy.sh). A resume claims a
# record by renaming it to .resuming.<record>.<pid>.<ck>, where pid is the resuming process and ck a
# checksum of its start identity (0 when unreadable). The claim is removed only after every SIGCONT.
# A claim whose resumer is gone (killed, interrupted, pid reused) is renamed back to the record name
# by whatever lists, pauses or resumes records next, so its processes are continued, never stranded.
# Sourced by outsourcerer.sh; defines functions only, runs nothing at load time.

# _osrc_disk_claim_ck <pid> -> checksum of that process's start identity, 0 when it cannot be read.
_osrc_disk_claim_ck() {
  local id c=""
  id="$( TZ=UTC0; export TZ; _pid_start_identity "$1" 2>/dev/null)" || { printf 0; return 0; }   # same in every TZ
  read -r c _ <<<"$(printf '%s' "$id" | cksum 2>/dev/null)"
  case "$c" in ''|*[!0-9]*) c=0 ;; esac
  printf '%s' "$c"
}

# _osrc_disk_claim_live <claim> -> 0 while the process that made the claim is still running it.
# A claim this very process made, seen outside the resume that made it, was cut short (an exit
# trap ran mid-resume, as a monitor's TERM does): it counts as gone.
_osrc_disk_claim_live() {
  local b ck pid now
  b="${1##*/}"; ck="${b##*.}"; b="${b%.*}"; pid="${b##*.}"
  case "$pid:$ck" in *[!0-9:]*|:*|*:) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  [ "$pid" = "${_OSRC_DISK_ME:-}" ] && return 1
  # This shell's own claim: its subshells (records are listed in one) run only while it waits on
  # them, never during its resume. Not in an in-process monitor, whose $$ is its launcher's.
  [ "$pid" = "$$" ] && [ "${_OSRC_DISK_ME:-$$}" = "$$" ] && return 1
  [ "$ck" = 0 ] && return 0
  now="$(_osrc_disk_claim_ck "$pid")"
  [ "$now" = "$ck" ] || [ "$now" = 0 ]   # a different start identity: the pid was reused
}

# _osrc_disk_claim_adopt <claim> -> 0 when a claim whose resumer is gone is the record again.
# A record that exists already (a newer pause) is never overwritten; the claim then stays.
_osrc_disk_claim_adopt() {
  local c="$1" b rec u
  [ -f "$c" ] || return 1
  _osrc_disk_claim_live "$c" && return 1
  b="${c##*/}"; b="${b#.resuming.}"; b="${b%.*}"; b="${b%.*}"
  [ -n "$b" ] || return 1
  rec="${c%/*}/$b"
  # An unbanked span linked to this claim is dropped: the restored record carries that time again.
  for u in "${c%/*}"/disk-paused.unbanked.*; do [ -f "$u" ] && [ "$u" -ef "$c" ] && rm -f "$u" 2>/dev/null; done
  if ln "$c" "$rec" 2>/dev/null; then rm -f "$c" 2>/dev/null
  elif [ ! -e "$rec" ]; then mv -n "$c" "$rec" 2>/dev/null || return 1
  else return 1
  fi
  _osrc_disk_log "resume claim ${c##*/} outlived its resumer; record $rec restored for the next resume"
  return 0
}

# _osrc_disk_claims_adopt — adopt every abandoned claim (jobs and foreground/tmux lanes).
_osrc_disk_claims_adopt() {
  local c
  for c in "$OSRC_JOBS"/*/.resuming.* "$(_osrc_disk_dir)"/paused/.resuming.*; do
    [ -f "$c" ] && _osrc_disk_claim_adopt "$c"
  done
  return 0
}

# _osrc_disk_rec_taken <record> -> 0 when the record exists or a running resume holds its claim
# (a pause must not re-record processes that resume is still continuing). Abandoned claims on it
# are adopted first.
_osrc_disk_rec_taken() {
  local c s n="${1##*/}"
  for c in "${1%/*}/.resuming.$n".*; do
    [ -f "$c" ] || continue
    s="${c##*/.resuming.$n.}"
    case "$s" in ''|.*|*.|*.*.*|*[!0-9.]*) continue ;; *.*) : ;; *) continue ;; esac   # another record's claim
    _osrc_disk_claim_adopt "$c" || { _osrc_disk_claim_live "$c" && return 0; }
  done
  [ -f "$1" ]
}
