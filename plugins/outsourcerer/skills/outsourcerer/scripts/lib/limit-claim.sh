# Keep the handoff decision independent of lane timers and registry compaction.
# The pid of the supervising shell owns the decision, never the lock subshell
# or the launcher (which exits while the new pane is still working).
_osrc_limit_locked() (
  local sid="$1" c lock data=""
  shift
  SESSION_NAME="$sid" _validate_session_name
  c="$(_sv_lanes)/state/$sid.limithop.d"
  mkdir -p "${c%/*}" || return 1
  lock="$c.guard"
  _state_lock_acquire "$lock" || return 1
  trap '_state_lock_release "$lock"' EXIT
  if [ -d "$c" ]; then
    data="$(cat "$c/claim" 2>/dev/null)" || data=""
    # Releases before 0.22.1 kept one word in `owner`.
    [ -e "$c/claim" ] || [ "$(cat "$c/owner" 2>/dev/null)" != watcher ] || data='{"step":"watcher"}'
  fi
  "$@"
)

_osrc_limit_save() {
  local tmp="$c/.claim.$$.$RANDOM"
  [ -n "$1" ] || return 1
  ( umask 077; printf '%s\n' "$1" > "$tmp" ) && mv -f "$tmp" "$c/claim"
}

# Capture a single start event. Never mix fields from successive uses of a name.
_osrc_limit_identity() {
  local row="${2:-}" pid start engine es
  [ -n "$row" ] || row="$(_session_registry_last_event "$1")"
  IFS='|' read -r pid start engine es <<<"$(jq -r '
    [ .harness_pid, .pid_start, .engine_pid, .engine_pid_start ] | join("|")' <<<"$row")"
  # Registry times are local. Save UTC only after matching the recorded process.
  if [ -n "$pid" ] && _osrc_disk_same "$pid" "$start"; then start="$(_osrc_disk_ident "$pid")"; else start=""; fi
  if [ -n "$engine" ] && _osrc_disk_same "$engine" "$es"; then es="$(_osrc_disk_ident "$engine")"; else es=""; fi
  jq -cn --arg id "$1" --arg pid "$pid" --arg start "$start" --arg engine "$engine" --arg es "$es" \
    '{id:$id,pid:$pid,start:$start,engine:$engine,engine_start:$es}'
}

_osrc_limit_gone() {
  local pid="$1" start="$2" now rc=0
  case "$pid" in ''|0*|*[!0-9]*) return 1 ;; esac
  _pid_start_valid "$start" || return 1
  now="$(_osrc_disk_ident "$pid")" || rc=$?
  case "$rc" in
    0) [ "$now" != "$start" ] ;;
    2) ! kill -0 "$pid" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

_osrc_limit_abandoned() {
  local pid start
  [ -n "$1" ] || return 1
  IFS='|' read -r pid start <<<"$(jq -er 'select((.step=="hop" or .step=="pending") and
    (has("replacement")|not)) | [.pid,.start] | join("|")' 2>/dev/null <<<"$1")"
  _osrc_limit_gone "$pid" "$start"
}

_osrc_limit_take() {
  local who="$1" me="$2" start old step tmp
  if [ -d "$c" ]; then
    step="$(jq -r '.step' 2>/dev/null <<<"$data")"
    if [ "$step" = watcher ]; then
      [ "$who" = pending ] && return 0
      printf watcher; return 1
    fi
    if [ "$step:$who" = pending:pending ] && jq -e --arg pid "$me" --arg start "$(_osrc_disk_ident "$me")" \
      '.pid==$pid and .start==$start' >/dev/null <<<"$data"; then return 0; fi
    # A dead owner is actionable only before intent. Recheck under the lock.
    [ "$3" = yes ] && _osrc_limit_abandoned "$data" || { printf hop; return 1; }
  fi
  start="$(_osrc_disk_ident "$me")" || start=""   # no readable start time: claimed, but never taken over
  old="$(_osrc_limit_identity "$sid")" || return 1
  data="$(jq -cn --arg who "$who" --arg pid "$me" --arg start "$start" --argjson old "$old" \
    '{step:$who,pid:$pid,start:$start,old:$old}')" || return 1
  if [ -d "$c" ]; then _osrc_limit_save "$data"; return; fi
  # Publish the first identity together with the directory, even on SIGKILL.
  tmp="$c.$$.$RANDOM"
  _osrc_atomic_mkdir "$tmp" && ( c="$tmp"; _osrc_limit_save "$data" ) && mv "$tmp" "$c"
}

_osrc_limit_claim() {
  local me="${3:-${BASHPID:-$(exec sh -c 'echo "$PPID"')}}" f retry=no
  f="$(_sv_lanes)/state/$1.limithop.d/claim"
  if [ -f "$f" ] && _osrc_limit_abandoned "$(cat "$f")"; then retry=yes; fi
  case "$2" in
    hop) _osrc_limit_locked "$1" _osrc_limit_take hop "$me" "$retry" ;;
    watcher) _osrc_limit_locked "$1" _osrc_limit_take pending "$me" "$retry" ;;
    *) return 1 ;;
  esac
}

_osrc_limit_continue() {
  local next
  next="$(jq -ec --arg me "$1" --arg start "$(_osrc_disk_ident "$1")" '
    select(.step=="watcher" or (.step=="pending" and .pid==$me and .start==$start))
    | .step="watcher"' <<<"$data")" && _osrc_limit_save "$next"
}

_osrc_limit_intent() {
  local next
  next="$(jq -ec --arg me "$1" --arg start "$(_osrc_disk_ident "$1")" --arg id "$2" '
    select(.step=="hop" and .pid==$me and .start==$start)
    | .step="starting" | .replacement={id:$id}' <<<"$data")" && _osrc_limit_save "$next"
}

_osrc_limit_starting() {
  local me="${BASHPID:-$(exec sh -c 'echo "$PPID"')}"
  _osrc_limit_locked "$1" _osrc_limit_intent "$me" "$2"
}

_osrc_limit_record() {
  local identity next
  identity="$(_osrc_limit_identity "$1" "${2:-}")" || return 1
  next="$(jq -ec --argjson new "$identity" '
    select(.step=="starting" and .replacement.id==$new.id and $new.start!="")
    | .step="started" | .replacement=$new' <<<"$data")" && _osrc_limit_save "$next"
}

_osrc_limit_started() { _osrc_limit_locked "$1" _osrc_limit_record "$2" "${3:-}"; }

_osrc_limit_session_gone() {
  local pid start engine es
  IFS='|' read -r pid start engine es <<<"$(jq -r --arg key "$1" '
    .[$key] | [.pid,.start,.engine,.engine_start] | join("|")' <<<"$data")"
  _osrc_limit_gone "$pid" "$start" || return 1
  [ -z "$engine$es" ] || _osrc_limit_gone "$engine" "$es"
}

_osrc_limit_drop() { mv "$c" "$c.recovered.$$.$RANDOM"; }

# A different banner on this session is a new stop. The claim goes only when nobody else can hold the
# checkout: the watcher had continued this same session, the replacement is proven gone, or the claim
# comes from a release that recorded no identities.
_osrc_limit_renew() {
  [ -d "$c" ] || return 0
  if [ -e "$c/claim" ]; then
    case "$(jq -r '.step' 2>/dev/null <<<"$data")" in
      watcher) ;;
      started) _osrc_limit_session_gone replacement || return 0 ;;
      *) return 0 ;;
    esac
  fi
  _osrc_limit_drop
}
_osrc_limit_new_stop() { _osrc_limit_locked "$1" _osrc_limit_renew; }

_osrc_limit_replacement_live() {
  local id pid start
  IFS='|' read -r id pid start <<<"$(jq -r '.replacement | [.id,.pid,.start] | join("|")' 2>/dev/null <<<"$data")"
  if [ -n "$pid" ] && ! _osrc_limit_gone "$pid" "$start" && kill -0 "$pid" 2>/dev/null; then return 0; fi
  [ -n "$id" ] && have tmux && tmux has-session -t "=$id" 2>/dev/null
}

_osrc_limit_release() { # [--checked]: a person looked, and the replacement is not running
  local key verdict ok=1
  [ -d "$c" ] || { echo "No handoff claim for $sid."; return 1; }
  for key in old replacement; do
    verdict="live or unverified"
    if _osrc_limit_session_gone "$key"; then verdict=gone; else ok=0; fi
    printf '%s %s (%s)\n' "$key" "$(jq -c --arg key "$key" '.[$key] // "unknown"' <<<"$data")" "$verdict"
  done
  if [ "$ok" != 1 ] || ! jq -e '.step=="started"' >/dev/null <<<"$data"; then
    if [ "${1:-}" != --checked ]; then
      echo "Refused. Both sessions must be proven gone. If you checked that the replacement is not running: session recover $sid --checked" >&2; return 1
    elif _osrc_limit_replacement_live; then
      echo "Refused. The replacement is still running." >&2; return 1
    fi
  fi
  _osrc_limit_drop || return 1
  echo "Released handoff for $sid."
}

_osrc_limit_recover() { _osrc_limit_locked "${1:-}" _osrc_limit_release "${2:-}"; }

_osrc_limit_manual() {
  unset OSRC_HOP_FROM
  [ "$1" = start ] && [ -n "${OSRC_MOVE_FROM:-}" ] || return 0
  _hop_from="$OSRC_MOVE_FROM"
  unset OSRC_MOVE_FROM
  _osrc_limit_claim "$_hop_from" hop && _osrc_limit_starting "$_hop_from" "$SESSION_NAME" ||
    { echo "Handoff held. No second launch." >&2; return 1; }
}

_osrc_limit_report() {
  local step pid start replacement next event log
  [ ! -e "$c/reported" ] || return 1
  IFS='|' read -r step pid start replacement <<<"$(jq -r '
    [.step,.pid,.start,.replacement.id] | join("|")' <<<"$data")"
  case "$step" in
    starting) [ "${1:-}" = finished ] || _osrc_limit_gone "$pid" "$start" || return 1 ;;
    started) _osrc_limit_session_gone replacement || return 1 ;;
    *) return 1 ;;
  esac
  # If the notifier died after appending, the event itself is the receipt.
  event="handoff-$sid-$replacement"
  log="$(_sv_lanes)/events.jsonl"
  if grep -Fq "\"id\":\"$event\"" "$log" "$log.1" 2>/dev/null; then
    _osrc_atomic_mkdir "$c/reported"; return
  fi
  next="$(_session_shell_command "$SCRIPT_PATH" session recover "$sid")"
  _sv_append approval "$sid" "Handoff from $sid to $replacement has no confirmed running replacement. Claim held. Check both sessions." "$next" supervisor "${2:-}" "$event" &&
    _osrc_atomic_mkdir "$c/reported"
}

_osrc_limit_warn() { _osrc_limit_locked "$1" _osrc_limit_report "${2:-}" "${3:-}"; }

_osrc_limit_sweep() {
  local c id
  for c in "$(_sv_lanes)"/state/*.limithop.d; do
    [ -s "$c/claim" ] && [ ! -e "$c/reported" ] || continue
    grep -q '"step":"start' "$c/claim" || continue
    id="${c##*/}"; _osrc_limit_warn "${id%.limithop.d}" || :
  done
}
