#!/usr/bin/env bash
# Damage either pause receipt and check the process itself after recovery.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
root="$(mktemp -d)" || exit 1
export HOME="$root" OSRC_HOME="$root/osrc" OSRC_SOURCED=1 OSRC_HEARTBEAT_DISABLED=1
unset TMUX TMUX_PANE
set --
. ./outsourcerer.sh >/dev/null || exit 1
tmux() { return 1; }
_osrc_disk_heartbeat() { :; }
_osrc_disk_report() { :; }
# A stopped process in the runner's own process group lets the kernel hang up that whole group, runner included.
apart() { exec python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"; }
settled() { local i; for ((i=0;i<400;i++)); do [ "$(ps -o pgid= -p "$1" | tr -d ' ')" != "$1" ] || return 0; sleep 0.05; done; echo "FAIL no session for $1"; return 1; }
apart sleep 180 & pid=$!
trap 'kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rm -rf "$root"' EXIT
jd="$OSRC_JOBS/unit"
rec="$jd/disk-paused"
copy="$jd/disk-paused.identity"
mkdir -p "$jd" "$OSRC_HOME/disk-policy"
settled "$pid" || exit 1
echo running > "$jd/status"
echo "$pid" > "$jd/pid"
_pid_start_identity "$pid" > "$jd/pid_start" || exit 1
pgid="$(ps -o pgid= -p "$pid" | tr -d ' ')"
fail=0
check() {
  local name="$1"; shift
  if "$@"; then echo "PASS $name"; else echo "FAIL $name"; fail=$((fail+1)); fi
  kill -CONT "$pid" || exit 1
  rm -f "$copy" "$rec" "$jd"/.resuming.*
}
stopped() { case "$(ps -o stat= -p "$pid")" in *T*) return 0 ;; *) return 1 ;; esac; }
pause() { _osrc_disk_pause_job "$jd" && stopped; }
listed() {
  local out; out="$(_osrc_disk_cmd status)"
  case "$out" in *"pid=$pid "*"copies=$1"*) return 0 ;; *) echo "$out"; return 1 ;; esac
}
both() (
  kill() {
    if [ "$1" = -STOP ]; then
      cmp -s "$rec" "$copy" && [ ! "$rec" -ef "$copy" ] &&
        grep -qx "pgid|$pid|$pgid" "$copy" || return 1
    fi
    builtin kill "$@"
  }
  pause
)
check 'independent pid, start and group on disk before STOP' both
recover() {
  pause || return 1
  case "$2" in remove) rm -f "$1" ;; truncate) echo 'since|1' > "$1" ;; esac
  listed 1 && [ "$(_osrc_disk_resume_all)" = 1 ] && ! stopped &&
    [ "$(_osrc_disk_resume_all)" = 0 ] && [ ! -e "$rec" ] && [ ! -e "$copy" ]
}
check 'missing primary, repeat resume' recover "$rec" remove
check 'damaged primary, repeat resume' recover "$rec" truncate
check 'missing job copy' recover "$copy" remove
check 'damaged job copy' recover "$copy" truncate
registered() (
  local dir="$OSRC_HOME/disk-policy"
  mkdir -p "$dir/procs"
  printf 'fg|%s|%s\n' "$$" "$(_osrc_disk_ident "$$")" > "$dir/procs/fg-unit"
  _osrc_disk_tree() { echo "$pid"; }
  _osrc_disk_pause_reg "$dir/procs/fg-unit" && stopped || return 1
  rm -f "$dir/paused/fg-unit"
  listed 1 && [ "$(_osrc_disk_resume_all)" = 1 ] && ! stopped &&
    [ ! -e "$dir/identities/fg-unit" ]
)
check 'registered lane recovers from its independent copy' registered
no_copy() (
  mkdir "$copy" || return 1
  _osrc_disk_pause_job "$jd"; rc=$?
  rmdir "$copy" || return 1
  [ "$rc" != 0 ] && ! stopped
)
check 'failed second write prevents STOP' no_copy
retry() (
  pause || return 1
  _osrc_disk_same() { return 1; }
  [ "$(_osrc_disk_resume_all)" = 0 ] && stopped && [ -s "$copy" ] && [ -s "$rec" ]
)
check 'unverified live process stays paused for retry' retry
lost() {
  pause || return 1
  rm -f "$rec" "$copy"
  listed 0 && [ "$(_osrc_disk_resume_all)" = 0 ] && stopped
}
check 'no receipt, show stopped job without signaling' lost
refusal() (
  kill() { if [ "$1" = -CONT ]; then echo "$*" >> "$root/signals"; return 1; fi; builtin kill "$@"; }
  : > "$root/signals"
  printf 'since|1\nproc|d|%s|1|%s\n' "$pid" "$1" > "$rec"
  _osrc_disk_resume_rec "$rec"
  [ ! -s "$root/signals" ]
)
check 'different start never authorizes group resume' refusal 'Mon Jan 1 00:00:00 2001'
check 'missing start never authorizes group resume' refusal ''
wrong_zone() (
  pause || return 1
  _osrc_disk_ident() { return 1; }
  export TZ=UTC0
  [ "$(_osrc_disk_resume_all)" = 0 ] && stopped
)
check 'unreadable UTC identity cannot fall back to a wall clock' wrong_zone
interrupted() {
  local resumer i
  pause || return 1
  bash -c '. ./outsourcerer.sh >/dev/null
    kill() { if [ "$1" = -CONT ]; then echo ready > "$HOME/ready"; while :; do sleep 0.1; done; fi; builtin kill "$@"; }
    _osrc_disk_resume_rec "$OSRC_JOBS/unit/disk-paused"' &
  resumer=$!
  for ((i=0;i<200;i++)); do [ ! -f "$root/ready" ] || break; sleep 0.05; done
  kill -9 "$resumer" || return 1
  wait "$resumer" 2>/dev/null || :
  [ -f "$root/ready" ] && [ -s "$copy" ] && [ "$(_osrc_disk_resume_all)" = 1 ] &&
    ! stopped && [ "$(_osrc_disk_resume_all)" = 0 ]
}
check 'killed resumer leaves a recoverable pause' interrupted
# A build forks between the reading of the list and the STOP. That child must freeze and thaw too.
late_child() (
  apart bash -c 'sleep 181 & echo $! > "$HOME/kid"; wait' & lead=$!
  trap 'kill -9 -- "-$lead" 2>/dev/null' EXIT
  for ((i=0;i<200;i++)); do [ ! -s "$root/kid" ] || break; sleep 0.05; done
  kid="$(cat "$root/kid")"; at() { case "$(ps -o stat= -p "$1")" in *T*) return 0 ;; *) return 1 ;; esac; }
  jl="$OSRC_JOBS/late"; mkdir -p "$jl"; echo running > "$jl/status"; echo "$lead" > "$jl/pid"; echo "$lead" > "$jl/pgid"
  _pid_start_identity "$lead" > "$jl/pid_start"
  _osrc_disk_tree() { echo "$1"; }
  _osrc_disk_pause_job "$jl" && at "$lead" && at "$kid" || return 1
  grep -q "|$kid|" "$jl/disk-paused" && return 1
  case "$(_osrc_disk_cmd status)" in *"stopped pid=$kid "*) return 1 ;; esac
  [ "$(_osrc_disk_resume_all)" = 1 ] && ! at "$lead" && ! at "$kid"
)
check 'a child started after the list was read freezes and thaws with its group' late_child
# Short commands come and go inside a lane. One that ended after the list was read must not cancel the pause.
ended_child() (
  apart sleep 182 & work=$!; apart sleep 183 & brief=$!
  trap 'kill -9 "$work" 2>/dev/null' EXIT
  settled "$work" && settled "$brief" || return 1
  je="$OSRC_JOBS/ended"; mkdir -p "$je"; rec="$je/disk-paused"
  list="since|$(date +%s)"$'\n'"proc|d|$work|0|$(_osrc_disk_ident "$work")"$'\n'"proc|d|$brief|0|$(_osrc_disk_ident "$brief")"$'\n'
  kill -9 "$brief"; wait "$brief" 2>/dev/null
  _osrc_disk_pair_locked "$rec" _osrc_disk_publish "$list" || return 1
  case "$(ps -o stat= -p "$work")" in *T*) ;; *) return 1 ;; esac
  grep -q "|$brief|" "$rec" && return 1
  [ "$(_osrc_disk_resume_all)" = 1 ] || return 1
  # Alive but unreadable is no proof that it ended.
  _osrc_disk_ident() { return 1; }
  ! _osrc_disk_pair_locked "$rec" _osrc_disk_publish "$list" && [ ! -e "$rec" ]
)
check 'a command that ended meanwhile does not cancel the pause' ended_child
exit "$fail"
