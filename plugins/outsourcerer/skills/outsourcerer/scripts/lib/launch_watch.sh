# shellcheck shell=bash
# Says so when a background launch is slow before its job has a record. Until then `status` and
# `supervise` cannot see it. This only prints: it never stops, retries or changes a launch.
# OSRC_LAUNCH_WARN_SECS: seconds before the first warning (default 60, 0 turns it off).

# One empty file per watch, .launch.<pid>.<random>. The watch ends when the file or that process is gone.
_OSRC_LAUNCH_WATCH=""

_launch_watch_state() { # <pid>: its one-letter process state, nothing when this machine will not say
  local line=""
  { IFS= read -r line < "/proc/$1/stat"; } 2>/dev/null
  case "$line" in *') '?*) line="${line##*) }"; printf '%s' "${line%% *}"; return 0 ;; esac
  ps -o stat= -p "$1" 2>/dev/null
}

_launch_watch_live() { # <token>: the launching process still runs and its job has no record yet
  local pid="${1%%.*}"
  [ -e "$OSRC_HOME/.launch.$1" ] && kill -0 "$pid" 2>/dev/null || return 1
  # An ended process that its parent has not collected still answers kill -0. A parent reading our
  # output collects it only after the output closes, so waiting for that would hang both. No answer
  # (a sandbox can forbid ps) counts as ended: a lost warning is fine, a hung caller is not.
  case "$(_launch_watch_state "$pid")" in ''|*Z*|*X*) return 1 ;; esac
}

_launch_watch_busy() { # <pid>: name of the newest process the launch waits for, never its arguments
  _timeout 3 ps -axo pid=,ppid=,comm= 2>/dev/null | awk -v p="$1" '
    $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ { next }
    { pid=$1; up=$2; $1=$2=""; sub(/^ +/, ""); sub(/.*\//, ""); kid[up]=pid; name[pid]=$0 }
    END { while ((p in kid) && n++ < 50) { p=kid[p]; last=name[p] } if (last != "") printf " It is waiting for %s.", last }'
}

_launch_watch_loop() { # <token> <seconds>
  local born=$SECONDS next="$2" age busy
  while _launch_watch_live "$1"; do
    age=$((SECONDS-born))
    if [ "$age" -ge "$next" ]; then
      busy="$(_launch_watch_busy "${1%%.*}")" || busy=""
      _launch_watch_live "$1" || break
      printf '!! Still starting after %ss. This job has no record yet, so status and supervise cannot see it.%s Nothing was stopped. If it is asking you something, answer it. Do not start it again, it could run twice. To give up, end process %s first.\n' \
        "$age" "$busy" "${1%%.*}" >&2
      next=$((age+300))
    fi
    if [ "$age" -lt 5 ]; then sleep 0.2; else sleep 0.5; fi 2>/dev/null
  done
  rm -f "$OSRC_HOME/.launch.$1" 2>/dev/null
}

_launch_watch_start() {
  local secs="${OSRC_LAUNCH_WARN_SECS:-60}" pid
  case "$secs" in ''|*[!0-9]*|??????*) secs=60 ;; esac
  secs=$((10#$secs)); [ "$secs" -gt 0 ] && [ -n "${OSRC_HOME:-}" ] && [ -d "$OSRC_HOME" ] || return 0
  [ -z "${_OSRC_LAUNCH_WATCH:-}" ] || ! _launch_watch_live "$_OSRC_LAUNCH_WATCH" || return 0
  # The process running this line, which is a subshell inside `id="$(_bg_launch ...)"`. `$$` would name
  # the whole command, which outlives a failed launch.
  pid="$(exec sh -c 'echo "$PPID"' 2>/dev/null)"; case "$pid" in ''|*[!0-9]*) return 0 ;; esac
  [ -n "$(_launch_watch_state "$pid")" ] || return 0
  _OSRC_LAUNCH_WATCH="$pid.$RANDOM$RANDOM"
  { : >| "$OSRC_HOME/.launch.$_OSRC_LAUNCH_WATCH"; } 2>/dev/null || { _OSRC_LAUNCH_WATCH=""; return 0; }
  # The outer subshell ends at once, so a plain `wait` in the launcher never waits for this.
  ( ( ! type _osrc_disk_close_fds >/dev/null 2>&1 || _osrc_disk_close_fds
      _launch_watch_loop "$_OSRC_LAUNCH_WATCH" "$secs" ) </dev/null >/dev/null & )
  return 0
}

_launch_watch_stop() { # safe to call twice, or from a subshell of the process that started it
  [ -z "${_OSRC_LAUNCH_WATCH:-}" ] || rm -f "$OSRC_HOME/.launch.$_OSRC_LAUNCH_WATCH" 2>/dev/null || :
}
