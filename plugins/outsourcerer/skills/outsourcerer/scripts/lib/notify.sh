# shellcheck shell=bash
# lib/notify.sh: tell the PERSON (not the orchestrator) when a lane needs them or is done.
#
# Every supervise/beacon event row goes through _sv_append (lib/supervise.sh), which calls
# osrc_notify_event <kind> <target>. A kind maps to a lane state and a fixed headline:
#   approval, approval-not-landed -> needs-you "approval held"
#   composer-blocked              -> needs-you "composer blocked" (D21: unsent text under a menu)
#   question                      -> needs-you "needs a decision"
#   limit                         -> needs-you "limit reached"
#   failed                        -> needs-you "failed"
#   done                          -> done      "finished"
#   cash-cap-warn / cash-cap-parked -> warning "cash cap 80% spent" / needs-you "cash cap reached,
#   parked" (lib/spend.sh _osrc_event rows notify too, via _osrc_notify_kind)
# The text is the lane id plus that headline, never lane output (no code or messages leave the box).
#
# Rules, all fail-quiet (a notifier can never break supervise):
#   Dedupe   one notification per lane+state. A kind that means the lane moved on (approved, idle,
#            stalled...: _osrc_notify_rearms) re-arms it, so the lane's next needs-you or done is
#            told again; informational rows (drift, unreviewed, mc-sync...) leave it alone.
#   Retry    a lane is marked sent only after the channel returns 0; a failed or timed-out send is
#            logged `failed` and the next reminder sends it again.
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
    composer-blocked) printf 'needs-you\tcomposer blocked' ;;
    question) printf 'needs-you\tneeds a decision' ;;
    limit)    printf 'needs-you\tlimit reached' ;;
    cash-cap-parked) printf 'needs-you\tcash cap reached, parked' ;;
    cash-cap-warn)   printf 'warning\tcash cap 80%% spent' ;;
    failed)   printf 'needs-you\tfailed' ;;
    done)     printf 'done\tfinished' ;;
    *) return 1 ;;
  esac
}

# Kinds that mean the lane moved on from what it was told about: they re-arm the dedupe. Every
# other unmapped kind (drift, unreviewed, mc-sync, card, watcher-lost...) is neutral, so a
# reminder cycle with an informational row in between never tells the person twice.
_osrc_notify_rearms() { case "$1" in approved|idle|stalled|nudged|working|resumed|unblocked) return 0 ;; esac; return 1; }

# _osrc_notify_kind <kind> <src> <detail> -> the kind to notify for an _osrc_event row (lib/spend.sh).
# The cash cap's two rows share kind `limit`; the person hears the 80% warning and the park apart.
_osrc_notify_kind() {
  case "$2" in cashcap) case "$3" in "cash-cap parked"*) printf cash-cap-parked ;; *) printf cash-cap-warn ;; esac ;;
    *) printf '%s' "$1" ;; esac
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

# The notify lock: a mkdir dir holding "<pid> <token>" in owner. A lock is stale only when its
# owner is dead, or it has no owner file and is older than 30 s (killed between mkdir and write).
# Breaking goes through a second mkdir (<lock>.break) and re-checks staleness under it, so two
# contenders that both saw a stale lock never both take it, and a fresh lock is never broken.
_osrc_notify_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
_osrc_notify_stale() { # <lockdir> -> 0 when it exists and its holder is gone
  local o p m
  [ -d "$1" ] || return 1
  o="$(cat "$1/owner" 2>/dev/null)"; p="${o%% *}"
  case "$p" in
    ''|*[!0-9]*) m="$(_osrc_notify_mtime "$1")"
                 case "$m" in ''|*[!0-9]*) return 1 ;; esac
                 [ -z "$o" ] && [ $(( $(date +%s) - m )) -ge 30 ] ;;
    *) ! kill -0 "$p" 2>/dev/null ;;
  esac
}
_osrc_notify_lock() { # <dir>: sets _OSRC_NOTIFY_TOK for _osrc_notify_unlock
  local l="$1/.lock" i=0 m
  # this (sub)shell's own pid: $$ names the parent script, which outlives a killed subshell holder
  _OSRC_NOTIFY_TOK="$(exec sh -c 'echo $PPID') $RANDOM$RANDOM"
  while :; do
    if _osrc_atomic_mkdir "$l"; then printf '%s\n' "$_OSRC_NOTIFY_TOK" > "$l/owner"; return 0; fi
    if _osrc_notify_stale "$l"; then
      if _osrc_atomic_mkdir "$l.break"; then
        _osrc_notify_stale "$l" && rm -rf "$l" 2>/dev/null
        rmdir "$l.break" 2>/dev/null; continue
      fi
      m="$(_osrc_notify_mtime "$l.break")"   # a breaker holds it for microseconds: 10 s means killed
      case "$m" in ''|*[!0-9]*) ;; *) [ $(( $(date +%s) - m )) -ge 10 ] && rmdir "$l.break" 2>/dev/null ;; esac
    fi
    i=$((i + 1)); [ "$i" -ge 20 ] && return 1
    sleep 0.1
  done
}
_osrc_notify_unlock() { # <dir>: removes the lock only while it is still ours
  local l="$1/.lock"
  [ -n "${_OSRC_NOTIFY_TOK:-}" ] && [ "$(cat "$l/owner" 2>/dev/null)" = "$_OSRC_NOTIFY_TOK" ] && rm -rf "$l" 2>/dev/null
  return 0
}

_osrc_notify_stale_send() { # <lane>.sending -> 0 when its sender is gone or overran its timeout
  local o p t
  o="$(cat "$1" 2>/dev/null)"; p="${o%% *}"; t="${o##* }"
  case "$p" in ''|*[!0-9]*) return 0 ;; esac
  kill -0 "$p" 2>/dev/null || return 0
  case "$t" in ''|*[!0-9]*) return 0 ;; esac
  [ $(( $(date +%s) - t )) -gt $(( $(_osrc_notify_n "${OSRC_NOTIFY_TIMEOUT:-}" 5) + 30 )) ]
}

_osrc_notify_send() { # <channel> <title> <body> <lane> <state> <kind>
  local np kp rc
  case "$1" in
    cmd) ( OSRC_NOTIFY_LANE="$4" OSRC_NOTIFY_STATE="$5" OSRC_NOTIFY_KIND="$6" sh -c "$OSRC_NOTIFY_CMD" osrc-notify "$2" "$3" ) ;;
    osascript) ( osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' "$2" "$3" ) ;;
    notify-send) ( notify-send -a Outsourcerer -- "$2" "$3" ) ;;
    *) return 1 ;;
  esac </dev/null >/dev/null 2>&1 &
  np=$!
  ( sleep "$(_osrc_notify_n "${OSRC_NOTIFY_TIMEOUT:-}" 5)"; kill "$np" 2>/dev/null ) >/dev/null 2>&1 &
  kp=$!
  wait "$np" 2>/dev/null; rc=$?
  kill "$kp" 2>/dev/null; wait "$kp" 2>/dev/null
  return "$rc"   # non-zero: the channel failed or was cut off by the timeout
}

# osrc_notify_event <kind> <target>: called for every logged event row. Always returns 0.
# The lane is marked sent (and counted against the cap) only after the channel returns 0; a send in
# flight holds <lane>.sending (owned like the lock) so a concurrent reminder does not send it twice.
# A failed or timed-out send is logged and left unmarked: the next reminder retries it.
osrc_notify_event() {
  local kind="${1:-}" tgt="${2:-}" d lane f m state head ch now win max sent n rc
  [ -n "${OSRC_HOME:-}" ] && [ -n "$tgt" ] || return 0
  case "$tgt" in all|supervise|card) return 0 ;; esac       # fleet-level rows, not a lane
  d="$(_osrc_notify_dir)"
  lane="$(printf '%s' "$tgt" | tr -cd '[:alnum:]._:-' | cut -c1-60)"; [ -n "$lane" ] || return 0
  f="$d/lanes/$lane"
  if ! m="$(_osrc_notify_map "$kind")"; then
    _osrc_notify_rearms "$kind" && [ -f "$f" ] && rm -f "$f" 2>/dev/null   # the lane moved on: re-arm
    return 0
  fi
  state="${m%%	*}"; head="${m#*	}"
  ch="$(_osrc_notify_channel)"; [ "$ch" = none ] && return 0
  mkdir -p "$d/lanes" 2>/dev/null || return 0
  _osrc_notify_lock "$d" || return 0
  now="$(_osrc_notify_now)"
  if [ "$(cat "$f" 2>/dev/null)" = "$state" ]; then _osrc_notify_unlock "$d"; return 0; fi
  if [ -f "$f.sending" ] && ! _osrc_notify_stale_send "$f.sending"; then _osrc_notify_unlock "$d"; return 0; fi
  if _osrc_notify_quiet "$now"; then
    printf '%s held-quiet %s %s\n' "$now" "$lane" "$state" >> "$d/log"; _osrc_notify_unlock "$d"; return 0
  fi
  win="$(_osrc_notify_n "${OSRC_NOTIFY_WINDOW:-}" 600)"; max="$(_osrc_notify_n "${OSRC_NOTIFY_MAX:-}" 5)"
  sent="$(awk -v c=$((now - win)) '$1 > c' "$d/sent" 2>/dev/null)"
  n="$(printf '%s' "$sent" | grep -c .)"
  if [ "$n" -ge "$max" ]; then
    printf '%s held-cap %s %s\n' "$now" "$lane" "$state" >> "$d/log"; _osrc_notify_unlock "$d"; return 0
  fi
  printf '%s %s\n' "$_OSRC_NOTIFY_TOK" "$(date +%s)" > "$f.sending"
  _osrc_notify_unlock "$d"
  rc=0
  if [ "$state" = "done" ]; then _osrc_notify_send "$ch" "Outsourcerer" "$lane: $head" "$lane" "$state" "$kind" || rc=$?
  else _osrc_notify_send "$ch" "Outsourcerer: needs you" "$lane: $head" "$lane" "$state" "$kind" || rc=$?; fi
  _osrc_notify_lock "$d" || { rm -f "$f.sending" 2>/dev/null; return 0; }
  if [ "$rc" = 0 ]; then
    sent="$(awk -v c=$((now - win)) '$1 > c' "$d/sent" 2>/dev/null)"
    { [ -n "$sent" ] && printf '%s\n' "$sent"; printf '%s\n' "$now"; } > "$d/sent.tmp" && mv -f "$d/sent.tmp" "$d/sent"
    printf '%s\n' "$state" > "$f"
    printf '%s sent %s %s %s via %s\n' "$now" "$lane" "$state" "$kind" "$ch" >> "$d/log"
  else
    printf '%s failed %s %s %s via %s rc=%s (retried by the next reminder)\n' "$now" "$lane" "$state" "$kind" "$ch" "$rc" >> "$d/log"
  fi
  rm -f "$f.sending" 2>/dev/null
  _osrc_notify_unlock "$d"
  return 0
}
