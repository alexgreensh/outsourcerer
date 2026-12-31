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
#   Dedupe   one notification per lane+state (`failed` counts apart from a held approval). A kind that
#            means the lane moved on (approved, idle, stalled...: _osrc_notify_rearms) re-arms it, so the
#            lane's next needs-you or done is told again; informational rows (drift, unreviewed,
#            mc-sync...) leave it alone.
#   Queue    what is not told yet waits in notify/pending/<lane>, one file per lane, newest state wins.
#            It leaves the queue only after the channel returns 0, so a failed, timed-out, capped or
#            quiet-hour message is not lost when the lane itself is gone from the registry. Every event,
#            supervise poll and beacon tick sends what is due (_osrc_notify_drain); a failing notifier
#            is tried again after 1 to 20 min; after 24 h the row is dropped.
#   One      several waiting lanes share one notification ("Needs you: a, b. Finished: c").
#   Cap      at most OSRC_NOTIFY_MAX (default 5) per OSRC_NOTIFY_WINDOW seconds (default 600).
#   Quiet    OSRC_NOTIFY_QUIET="22-7" (local hours, start-end, may wrap midnight) sends nothing.
# Channel, first that exists: OSRC_NOTIFY_CMD (yours: gets title as $1, body as $2, and
# OSRC_NOTIFY_LANE / _STATE / _KIND in the environment; a phone push plugs in here), then, only after
# `outsourcerer notify on`, macOS `osascript display notification` or Linux `notify-send`. None -> off.
# Desktop notifications are OFF by default. The switch is a file ($OSRC_HOME/notify/desktop, "on" or
# "off") read on every send, here and by _ws_notify (lib/watchsvc.sh), so a beacon or watcher that is
# already running obeys a flip whatever its environment says. OSRC_NOTIFY=0 also silences this file's
# channels, the command included, for processes that have it set.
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
_osrc_notify_rearms() { case "$1" in approved|idle|stalled|nudged|limit-resumed) return 0 ;; esac; return 1; }

# _osrc_notify_kind <kind> <src> <detail> -> the kind to notify for an _osrc_event row (lib/spend.sh).
# The cash cap's two rows share kind `limit`; the person hears the 80% warning and the park apart.
_osrc_notify_kind() {
  case "$2" in cashcap) case "$3" in "cash-cap parked"*) printf cash-cap-parked ;; *) printf cash-cap-warn ;; esac ;;
    *) printf '%s' "$1" ;; esac
}

# 0 only when the user turned desktop notifications on. No file, an unreadable one or any other word: off.
_osrc_notify_desktop_on() {
  local v=""
  { IFS= read -r v < "${OSRC_HOME:-}/notify/desktop"; } 2>/dev/null
  [ "$v" = on ]
}

cmd_notify() { # on | off | status (default)
  local f t
  f="$(_osrc_notify_dir)/desktop"
  [ "$#" -le 1 ] || set -- usage
  case "${1:-status}" in
    on|off)
      t="$f.$$"
      { mkdir -p "${f%/*}" && printf '%s\n' "$1" > "$t" && mv -f "$t" "$f"; } 2>/dev/null \
        || { rm -f "$t" 2>/dev/null; echo "outsourcerer: notify $1: cannot write $f; nothing changed" >&2; return 1; } ;;
    status) ;;
    -h|--help|help) echo "usage: outsourcerer notify on|off|status   desktop notifications (default: off)"; return 0 ;;
    *) echo "usage: outsourcerer notify on|off|status" >&2; return 2 ;;
  esac
  if _osrc_notify_desktop_on; then echo "desktop notifications: on"
  else echo "desktop notifications: off (events still reach supervise, Mission Control and the log)"; fi
  [ -z "${OSRC_NOTIFY_CMD:-}" ] || [ "${OSRC_NOTIFY:-1}" = 0 ] || echo "OSRC_NOTIFY_CMD: set here; lane events go to your command, whatever this switch says"
  [ "${OSRC_NOTIFY:-1}" != 0 ] || echo "OSRC_NOTIFY=0: set here; lane notifications from this environment stay off, OSRC_NOTIFY_CMD included"
  return 0
}

_osrc_notify_channel() { # -> cmd | osascript | notify-send | none
  [ "${OSRC_NOTIFY:-1}" = 0 ] && { printf none; return; }
  [ -n "${OSRC_NOTIFY_CMD:-}" ] && { printf cmd; return; }
  _osrc_notify_desktop_on || { printf none; return; }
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

# The notify lock: a folder holding `pid` (line 1 the holder, line 2 its token). It is held for well under a
# second, so a dead holder or 60 s means it was left behind (a pid can be reused). Not named .lock: versions
# before 0.20 clear that name with rmdir and spin on one that holds a file.
_osrc_notify_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f%m "$1" 2>/dev/null; }
_osrc_notify_lock() { # <dir>: sets _OSRC_NOTIFY_TOK for _osrc_notify_unlock
  local l="$1/.turn" i=0 p m
  # this (sub)shell's own pid: $$ names the parent script, which outlives a killed subshell holder
  _OSRC_NOTIFY_TOK="$(exec sh -c 'echo $PPID') $RANDOM$RANDOM"
  while :; do
    # Never over another holder's record: one that lost the lock between the two steps tries again.
    if _osrc_atomic_mkdir "$l" && ( set -C; printf '%s\n%s\n' "${_OSRC_NOTIFY_TOK%% *}" "$_OSRC_NOTIFY_TOK" > "$l/pid" ) 2>/dev/null; then return 0; fi
    p=""; { IFS= read -r p < "$l/pid"; } 2>/dev/null
    m="$(_osrc_notify_mtime "$l")"
    case "$m" in ''|*[!0-9]*) ;; *)
      if [ -z "$p" ]; then [ $(( $(date +%s) - m )) -le 10 ] || _osrc_lock_break "$l" "" 10
      elif ! kill -0 "$p" 2>/dev/null || [ $(( $(date +%s) - m )) -gt 60 ]; then _osrc_lock_break "$l" "$p" 60; fi ;;
    esac
    i=$((i + 1)); [ "$i" -ge 30 ] && return 1
    sleep 0.1
  done
}
_osrc_notify_unlock() { # <dir>: removes the lock only while it is still ours
  local l="$1/.turn" p="" t=""
  { IFS= read -r p; IFS= read -r t; } 2>/dev/null < "$l/pid"
  [ -n "${_OSRC_NOTIFY_TOK:-}" ] && [ "$t" = "$_OSRC_NOTIFY_TOK" ] && rm -rf "$l" 2>/dev/null
  return 0
}

_osrc_notify_stale_send() { # <file> -> 0 when its sender is gone or overran its timeout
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
    cmd) OSRC_NOTIFY_LANE="$4" OSRC_NOTIFY_STATE="$5" OSRC_NOTIFY_KIND="$6" exec sh -c "$OSRC_NOTIFY_CMD" osrc-notify "$2" "$3" ;;
    osascript) exec osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' "$2" "$3" ;;
    notify-send) exec notify-send -a Outsourcerer -- "$2" "$3" ;;
    *) return 1 ;;
  esac </dev/null >/dev/null 2>&1 &
  np=$!
  # exec makes $np the notifier itself. At the limit KILL its whole tree at once, children first: after a
  # TERM, one that ignores it would outlive this timer.
  ( sleep "$(_osrc_notify_n "${OSRC_NOTIFY_TIMEOUT:-}" 5)"
    kids=""; ! type _descendants >/dev/null 2>&1 || kids="$(_descendants "$np")"
    kill -KILL $kids $np ) >/dev/null 2>&1 &
  kp=$!
  wait "$np" 2>/dev/null; rc=$?
  kill "$kp" 2>/dev/null; wait "$kp" 2>/dev/null
  return "$rc"   # non-zero: the channel failed or was cut off by the timeout
}

# osrc_notify_event <kind> <target> [again-after-secs]: called for every logged event row. Always returns 0.
# It queues the lane's news, then sends what is due. With a third argument (a target that is no lane, so
# nothing ever re-arms it: a refused paid lane) the same news is told again after that long.
osrc_notify_event() {
  local kind="${1:-}" tgt="${2:-}" ttl="${3:-}" d lane f q m state mark now locked=1 had="" t
  [ -n "${OSRC_HOME:-}" ] && [ -n "$tgt" ] || return 0
  case "$tgt" in all|supervise|card) return 0 ;; esac       # fleet-level rows, not a lane
  d="$(_osrc_notify_dir)"
  lane="$(printf '%s' "$tgt" | tr -cd '[:alnum:]._:-' | cut -c1-60)"; case "$lane" in ''|.|..) return 0 ;; esac
  f="$d/lanes/$lane"; q="$d/pending/$lane"
  if ! m="$(_osrc_notify_map "$kind")"; then
    _osrc_notify_rearms "$kind" && { [ -f "$f" ] || [ -f "$q" ]; } || return 0
    _osrc_notify_lock "$d" || locked=0
    rm -f "$f" "$q" 2>/dev/null   # the lane moved on: re-arm, and what was not told yet is out of date
    [ "$locked" = 0 ] || _osrc_notify_unlock "$d"
    return 0
  fi
  state="${m%%	*}"; mark="$state"; [ "$kind" != failed ] || mark=failed
  [ "$(_osrc_notify_channel)" != none ] || return 0
  mkdir -p "$d/lanes" "$d/pending" 2>/dev/null || return 0
  now="$(_osrc_notify_now)"
  # Not free for 3 s: queue it anyway, a tick sends it.
  _osrc_notify_lock "$d" || { locked=0; printf '%s lock-busy %s %s\n' "$now" "$lane" "$state" >> "$d/log"; }
  if [ -n "$ttl" ] && [ -f "$f" ]; then
    t="$(_osrc_notify_mtime "$f")"; [ $(( $(date +%s) - $(_osrc_notify_n "$t" 0) )) -lt "$ttl" ] || rm -f "$f"
  fi
  # Told already. Not when other news waits: then the lane moved on since, and this is a new ask.
  if [ ! -f "$q" ] && [ "$(cat "$f" 2>/dev/null)" = "$mark" ]; then
    [ "$locked" = 0 ] || _osrc_notify_unlock "$d"; return 0
  fi
  { IFS=' ' read -r had t < "$q"; } 2>/dev/null
  # The same news already waits (maybe being sent right now): leave its row alone.
  [ "$had" = "$mark" ] || { printf '%s %s %s %s\n' "$mark" "$RANDOM$RANDOM" "$now" "$kind" > "$d/new.$lane" && mv -f "$d/new.$lane" "$q"; } 2>/dev/null
  [ "$locked" = 1 ] || return 0
  _osrc_notify_unlock "$d"
  _osrc_notify_drain event "$lane" "$state"
  return 0
}

_osrc_notify_more() { [ "$1" -le 5 ] || printf ' and %s more' "$(($1 - 5))"; }

# _osrc_notify_drain <event|tick> [<lane> <state>]: send what waits in notify/pending. One sender at a time
# (notify/sending); news that arrives meanwhile goes out in its next round. A tick (supervise poll, beacon)
# waits out notify/retry; an event only when the last send was cut off by its timeout (a notifier that hangs
# held supervise for that long at every event). Free when nothing waits.
_osrc_notify_drain() {
  local how="$1" elane="${2:-}" estate="${3:-}" d="${OSRC_HOME:-}/notify" ch now next=0 fails=0 hung="" i=0 f rc held
  local lane mark tok ts kind m state sent win max snap lanes n need nn warn wn fin fn title body st me
  set -- "$d"/pending/*; [ -f "$1" ] || return 0
  ch="$(_osrc_notify_channel)"; [ "$ch" != none ] || return 0
  now="$(_osrc_notify_now)"
  { IFS=' ' read -r next fails hung < "$d/retry"; } 2>/dev/null
  next="$(_osrc_notify_n "$next" 0)"; fails="$(_osrc_notify_n "$fails" 0)"
  { [ "$how" = event ] && [ -z "$hung" ]; } || [ "$now" -ge "$next" ] || return 0
  while [ "$i" -lt 3 ]; do
    i=$((i + 1))
    ch="$(_osrc_notify_channel)"; [ "$ch" != none ] || return 0   # turned off while the last round went out
    _osrc_notify_lock "$d" || return 0
    if [ -f "$d/sending" ] && ! _osrc_notify_stale_send "$d/sending"; then _osrc_notify_unlock "$d"; return 0; fi
    snap=""; lanes=""; n=0; need=""; nn=0; warn=""; wn=0; fin=""; fn=0
    for f in "$d"/pending/*; do
      [ -f "$f" ] || continue
      mark=""; tok=""; ts=""; kind=""; { IFS=' ' read -r mark tok ts kind < "$f"; } 2>/dev/null
      m="$(_osrc_notify_map "$kind")" || { rm -f "$f"; continue; }
      if [ $((now - $(_osrc_notify_n "$ts" 0))) -gt 86400 ]; then
        printf '%s dropped-old %s %s\n' "$now" "${f##*/}" "$kind" >> "$d/log"; rm -f "$f"; continue
      fi
      lane="${f##*/}"; state="${m%%	*}"; n=$((n + 1)); lanes="${lanes:+$lanes }$lane"
      title="$lane: ${m#*	}"; st="$state $kind"   # what a single one says
      snap="$snap$lane $tok $mark $state $kind
"
      case "$state" in
        needs-you) nn=$((nn + 1)); [ "$nn" -gt 5 ] || need="${need:+$need, }$lane" ;;
        warning)   wn=$((wn + 1)); [ "$wn" -gt 5 ] || warn="${warn:+$warn, }$lane" ;;
        *)         fn=$((fn + 1)); [ "$fn" -gt 5 ] || fin="${fin:+$fin, }$lane" ;;
      esac
    done
    [ "$n" -gt 0 ] || { rm -f "$d/retry"; _osrc_notify_unlock "$d"; return 0; }
    held=""; win="$(_osrc_notify_n "${OSRC_NOTIFY_WINDOW:-}" 600)"; max="$(_osrc_notify_n "${OSRC_NOTIFY_MAX:-}" 5)"
    if _osrc_notify_quiet "$now"; then held=quiet
    elif [ "$(awk -v c=$((now - win)) '$1 > c { n++ } END { print n + 0 }' "$d/sent" 2>/dev/null || echo 0)" -ge "$max" ]; then held=cap; fi
    if [ -n "$held" ]; then
      [ "$how" != event ] || printf '%s held-%s %s %s\n' "$now" "$held" "$elane" "$estate" >> "$d/log"
      printf '%s %s %s\n' "$((now + 60))" "$fails" "$hung" > "$d/retry"; _osrc_notify_unlock "$d"; return 0
    fi
    if [ "$n" = 1 ]; then body="$title"
    else
      body="${need:+Needs you: $need$(_osrc_notify_more "$nn"). }${warn:+Cash cap 80% spent: $warn$(_osrc_notify_more "$wn"). }${fin:+Finished: $fin$(_osrc_notify_more "$fn").}"
      body="${body% }"; st="done digest"; [ "$wn" = 0 ] || st="warning digest"; [ "$nn" = 0 ] || st="needs-you digest"
    fi
    title="Outsourcerer: needs you"; [ "${st%% *}" != "done" ] || title="Outsourcerer"
    me="$_OSRC_NOTIFY_TOK $(date +%s)"; printf '%s\n' "$me" > "$d/sending"
    _osrc_notify_unlock "$d"
    rc=0; _osrc_notify_send "$ch" "$title" "$body" "$lanes" "${st%% *}" "${st#* }" || rc=$?
    _osrc_notify_lock "$d" || printf '%s lock-busy %s after the send\n' "$now" "$lanes" >> "$d/log"   # record the result anyway
    [ "$(cat "$d/sending" 2>/dev/null)" != "$me" ] || rm -f "$d/sending"
    if [ "$rc" != 0 ]; then
      fails=$((fails + 1)); next=$((60 * (1 << (fails > 5 ? 5 : fails - 1)))); [ "$next" -le 1200 ] || next=1200
      printf '%s failed %s via %s rc=%s (try %s, again in %s s)\n' "$now" "$lanes" "$ch" "$rc" "$fails" "$next" >> "$d/log"
      [ "$rc" -le 128 ] || hung=hung; printf '%s %s %s\n' "$((now + next))" "$fails" "$hung" > "$d/retry"; _osrc_notify_unlock "$d"; return 0
    fi
    fails=0; rm -f "$d/retry"
    sent="$(awk -v c=$((now - win)) '$1 > c' "$d/sent" 2>/dev/null)"
    { [ -n "$sent" ] && printf '%s\n' "$sent"; printf '%s\n' "$now"; } > "$d/sent.tmp" && mv -f "$d/sent.tmp" "$d/sent"
    while IFS=' ' read -r lane tok mark state kind; do
      [ -n "$lane" ] || continue
      m=""; { IFS=' ' read -r m ts st < "$d/pending/$lane"; } 2>/dev/null
      # Its row changed while the message went out: the lane moved on, or has newer news. Not told yet.
      [ "$ts" = "$tok" ] && [ -n "$m" ] || continue
      printf '%s\n' "$mark" > "$d/lanes/$lane"; rm -f "$d/pending/$lane"
      printf '%s sent %s %s %s via %s\n' "$now" "$lane" "$state" "$kind" "$ch" >> "$d/log"
    done <<<"$snap"
    [ "$({ wc -c < "$d/log" || echo 0; } 2>/dev/null)" -lt 262144 ] || { tail -n 1000 "$d/log" > "$d/log.tmp" && mv -f "$d/log.tmp" "$d/log"; }
    _osrc_notify_unlock "$d"
  done
  return 0
}
