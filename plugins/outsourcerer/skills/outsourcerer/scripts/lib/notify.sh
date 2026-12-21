# shellcheck shell=bash
# lib/notify.sh: tell the PERSON (not the orchestrator) when a lane needs them or is done.
#
# Every supervise/beacon event row goes through _sv_append (lib/supervise.sh), which calls
# osrc_notify_event <kind> <target>. A kind maps to a lane state and a fixed headline:
#   approval, approval-not-landed -> needs-you "approval held"
#   question                      -> needs-you "needs a decision"
#   limit                         -> needs-you "limit reached"
#   failed                        -> needs-you "failed"
#   done                          -> done      "finished"
# The text is the lane id plus that headline, never lane output (no code or messages leave the box).
#
# Rules, all fail-quiet (a notifier can never break supervise):
#   Dedupe   one notification per lane+state. Any other event kind for the lane (approved, idle,
#            stalled...) re-arms it, so the lane's next needs-you or done is told again.
#   Cap      at most OSRC_NOTIFY_MAX (default 5) per OSRC_NOTIFY_WINDOW seconds (default 600).
#   Quiet    OSRC_NOTIFY_QUIET="22-7" (local hours, start-end, may wrap midnight) sends nothing.
#            Capped or quiet events are HELD, not marked sent: supervise re-logs an unresolved
#            event every 5-20 min, and that reminder notifies once the window or the quiet ends.
# Channel, first that exists: OSRC_NOTIFY_CMD (yours: gets title as $1, body as $2, and
# OSRC_NOTIFY_LANE / _STATE / _KIND in the environment; a phone push plugs in here), macOS
# `osascript display notification`, Linux `notify-send`. None -> off. OSRC_NOTIFY=0 turns it off.
# Each send is bounded by OSRC_NOTIFY_TIMEOUT seconds (default 5). Log: $OSRC_HOME/notify/log.

_osrc_notify_dir() { printf '%s/notify' "$OSRC_HOME"; }
_osrc_notify_now() { if [ -n "${OSRC_NOW:-}" ]; then printf '%s' "$OSRC_NOW"; else date +%s; fi; }
_osrc_notify_n() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }

_osrc_notify_map() { # <kind> -> "state<TAB>headline", rc 1 when the kind is not a notify state
  case "$1" in
    approval|approval-not-landed) printf 'needs-you\tapproval held' ;;
    question) printf 'needs-you\tneeds a decision' ;;
    limit)    printf 'needs-you\tlimit reached' ;;
    failed)   printf 'needs-you\tfailed' ;;
    done)     printf 'done\tfinished' ;;
    *) return 1 ;;
  esac
}

_osrc_notify_channel() { # -> cmd | osascript | notify-send | none
  [ "${OSRC_NOTIFY:-1}" = 0 ] && { printf none; return; }
  [ -n "${OSRC_NOTIFY_CMD:-}" ] && { printf cmd; return; }
  if [ "$(uname -s 2>/dev/null)" = Darwin ] && command -v osascript >/dev/null 2>&1; then printf osascript; return; fi
  command -v notify-send >/dev/null 2>&1 && { printf notify-send; return; }
  printf none
}

_osrc_notify_hour() { # <epoch> -> local hour 0-23
  local h
  h="$(date -r "$1" +%H 2>/dev/null || date -d "@$1" +%H 2>/dev/null)"
  h="${h#0}"; _osrc_notify_n "$h" 0
}

_osrc_notify_quiet() { # <epoch> -> 0 inside OSRC_NOTIFY_QUIET
  local q="${OSRC_NOTIFY_QUIET:-}" s e h
  case "$q" in *-*) ;; *) return 1 ;; esac
  s="$(_osrc_notify_n "${q%%-*}" x)"; e="$(_osrc_notify_n "${q#*-}" x)"
  case "$s$e" in *x*) return 1 ;; esac
  s=$((10#$s)); e=$((10#$e)); [ "$s" = "$e" ] && return 1
  h="$(_osrc_notify_hour "$1")"
  if [ "$s" -lt "$e" ]; then [ "$h" -ge "$s" ] && [ "$h" -lt "$e" ]
  else [ "$h" -ge "$s" ] || [ "$h" -lt "$e" ]; fi
}

_osrc_notify_lock() { # <dir>: mkdir lock, a lock older than 30 s is from a killed run
  local l="$1/.lock" i=0 m
  while ! _osrc_atomic_mkdir "$l"; do
    m="$(stat -c %Y "$l" 2>/dev/null || stat -f %m "$l" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) ;; *) [ $(( $(date +%s) - m )) -ge 30 ] && { rmdir "$l" 2>/dev/null; continue; } ;; esac
    i=$((i + 1)); [ "$i" -ge 20 ] && return 1
    sleep 0.1
  done
}

_osrc_notify_send() { # <channel> <title> <body> <lane> <state> <kind>
  local np kp
  case "$1" in
    cmd) ( OSRC_NOTIFY_LANE="$4" OSRC_NOTIFY_STATE="$5" OSRC_NOTIFY_KIND="$6" sh -c "$OSRC_NOTIFY_CMD" osrc-notify "$2" "$3" ) ;;
    osascript) ( osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' "$2" "$3" ) ;;
    notify-send) ( notify-send -a Outsourcerer -- "$2" "$3" ) ;;
    *) return 1 ;;
  esac </dev/null >/dev/null 2>&1 &
  np=$!
  ( sleep "$(_osrc_notify_n "${OSRC_NOTIFY_TIMEOUT:-}" 5)"; kill "$np" 2>/dev/null ) >/dev/null 2>&1 &
  kp=$!
  wait "$np" 2>/dev/null
  kill "$kp" 2>/dev/null; wait "$kp" 2>/dev/null
  return 0
}

# osrc_notify_event <kind> <target>: called for every logged event row. Always returns 0.
osrc_notify_event() {
  local kind="${1:-}" tgt="${2:-}" d lane f m state head ch now win max sent n
  [ -n "${OSRC_HOME:-}" ] && [ -n "$tgt" ] || return 0
  case "$tgt" in all|supervise|card) return 0 ;; esac       # fleet-level rows, not a lane
  d="$(_osrc_notify_dir)"
  lane="$(printf '%s' "$tgt" | tr -cd '[:alnum:]._:-' | cut -c1-60)"; [ -n "$lane" ] || return 0
  f="$d/lanes/$lane"
  if ! m="$(_osrc_notify_map "$kind")"; then
    [ -f "$f" ] && rm -f "$f" 2>/dev/null                    # the lane moved on: re-arm
    return 0
  fi
  state="${m%%	*}"; head="${m#*	}"
  ch="$(_osrc_notify_channel)"; [ "$ch" = none ] && return 0
  mkdir -p "$d/lanes" 2>/dev/null || return 0
  _osrc_notify_lock "$d" || return 0
  now="$(_osrc_notify_now)"
  if [ "$(cat "$f" 2>/dev/null)" = "$state" ]; then rmdir "$d/.lock" 2>/dev/null; return 0; fi
  if _osrc_notify_quiet "$now"; then
    printf '%s held-quiet %s %s\n' "$now" "$lane" "$state" >> "$d/log"; rmdir "$d/.lock" 2>/dev/null; return 0
  fi
  win="$(_osrc_notify_n "${OSRC_NOTIFY_WINDOW:-}" 600)"; max="$(_osrc_notify_n "${OSRC_NOTIFY_MAX:-}" 5)"
  sent="$(awk -v c=$((now - win)) '$1 > c' "$d/sent" 2>/dev/null)"
  n="$(printf '%s' "$sent" | grep -c .)"
  if [ "$n" -ge "$max" ]; then
    printf '%s held-cap %s %s\n' "$now" "$lane" "$state" >> "$d/log"; rmdir "$d/.lock" 2>/dev/null; return 0
  fi
  { [ -n "$sent" ] && printf '%s\n' "$sent"; printf '%s\n' "$now"; } > "$d/sent.tmp" && mv -f "$d/sent.tmp" "$d/sent"
  printf '%s\n' "$state" > "$f"
  printf '%s sent %s %s %s via %s\n' "$now" "$lane" "$state" "$kind" "$ch" >> "$d/log"
  rmdir "$d/.lock" 2>/dev/null
  if [ "$state" = "done" ]; then _osrc_notify_send "$ch" "Outsourcerer" "$lane: $head" "$lane" "$state" "$kind"
  else _osrc_notify_send "$ch" "Outsourcerer: needs you" "$lane: $head" "$lane" "$state" "$kind"; fi
  return 0
}
