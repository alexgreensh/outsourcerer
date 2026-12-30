# shellcheck shell=bash
# The message itself is the claim. A single rename publishes both phase and
# owner, so a crash cannot leave new metadata paired with an old payload.

_sendq_locked() (
  local lock="$d/.flush"
  _state_lock_acquire "$lock" || exit 1
  trap '_state_lock_release "$lock"' EXIT
  "$@"
)

# An answer can reach a blocked composer before the first post-crash flush.
# Only an exact draft already held for this session can skip the normal put.
_sendq_find_draft() {
  local draft f
  for f in "$d"/*.msg.sending* "$d"/*.retry.msg "$d"/.review-*/uncertain; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    draft="$(cat "$f" && printf x)" || return 1
    [ "${draft%x}" != "$1" ] || return 0
  done
  return 2
}

_sendq_has_draft() {
  local d
  d="$(_osrc_sendq_dir "$1")"
  [ -d "$d" ] || return 2
  _sendq_locked _sendq_find_draft "$2"
}

_sendq_notice() {
  local review="$1" kind="$2" ticket event id summary command rows
  [ ! -d "$review/reported" ] || return 0
  ticket="${review##*.review-}"
  id="sendq.$sid.$ticket"
  if [ "$kind" = uncertain ]; then
    command="outsourcerer session queue $sid $ticket"
    summary="$sid needs manual review. Check delivery and the draft before choosing $command resend or $command drop. Saved at $review/uncertain"
  else
    summary="$sid needs manual review. Inspect the damaged claim at $review/damaged"
  fi
  # Supervision redirects stderr. Keep a durable wake, including both commands.
  # A crash after the wake write can leave the publication marker missing.
  rows="$(_wake_rows "$OSRC_WAKE_QUEUE")" || return 1
  if ! jq -se --arg id "$id" 'any(.[]; .event_id==$id)' <<<"$rows" >/dev/null; then
    event="$(jq -cn --arg id "$id" --arg sid "$sid" --arg text "$summary" \
      '{event_id:$id,kind:"send-queue",session_id:$sid,state:"unknown",task_summary:$text}')" || return 1
    ( _wake_append "$event" ) || return 1
    printf '[outsourcerer] %s\n' "$summary" >&2
  fi
  _osrc_atomic_mkdir "$review/reported"
}

_sendq_review() {
  local review="$d/.review-$(date +%s)-$$-$RANDOM"
  _osrc_atomic_mkdir "$review" || return 1
  mv "$1" "$review/$2" || return 1
  _sendq_notice "$review" "$2"
}

# A checksum covers the phase, owner and bytes. A truncated claim is never a retry.
_sendq_stamp() {
  local sum
  sum="$(set -o pipefail; { printf '%s\n' "$1"; cat "$2"; } | cksum)" || return 1
  printf '%s' "${sum%% *}"
}

_sendq_intact() {
  local suffix="${1##*.sending.}" sum
  [ -f "$1" ] && [ ! -L "$1" ] && sum="$(_sendq_stamp "${suffix%.*}" "$1")" && [ "$sum" = "${suffix##*.}" ]
}

_sendq_move() {
  local source="$1" target="$2"
  [ -f "$source" ] && [ ! -L "$source" ] && [ ! -e "$target" ] && [ ! -L "$target" ] || return 1
  mv "$source" "$target" && _state_sync "$target"
}

_sendq_return() {
  local f="${1%.sending.*}"
  # Keep the retry distinction through a second crash before the next claim.
  case "$f" in *.retry.msg) ;; *) f="${f%.msg}.retry.msg" ;; esac
  _sendq_move "$1" "$f"
}

_sendq_recover() {
  local c suffix tag pid start item busy=0
  for item in "$d"/.review-*/uncertain "$d"/.review-*/damaged; do
    [ -f "$item" ] || continue
    _sendq_notice "${item%/*}" "${item##*/}" || return 1
  done
  for c in "$d"/*.msg.sending*; do
    [ -f "$c" ] || continue
    suffix="${c##*.sending.}"
    if [[ "$suffix" =~ ^[1-9][0-9]*$ ]]; then
      # A pid-only claim predates the Enter boundary and could already have landed.
      if _devin_pid_gone "$suffix"; then _sendq_review "$c" uncertain || return 1
      else busy=1; fi
      continue
    fi
    tag="${suffix%.*}"
    pid="${tag#*.}"; pid="${pid%%.*}"
    start="${tag##*.}"; start="${start//_/ }"; start="${start//-/:}"
    if [ ! -L "$c" ] && [[ "$suffix" =~ ^(claimed|submitting)\.[1-9][0-9]*\.[A-Za-z0-9_-]+\.[0-9]+$ ]] &&
       { [ "$start" = unknown ] || _pid_start_valid "$start"; } && _sendq_intact "$c"; then
      if [ "$start" = unknown ]; then _devin_pid_gone "$pid"; else _delivery_owner_dead "$pid" "$start"; fi || { busy=1; continue; }
      case "$tag" in
        claimed.*) _sendq_return "$c" || return 1 ;;
        submitting.*) _sendq_review "$c" uncertain || return 1 ;;
      esac
    else
      _sendq_review "$c" damaged || return 1
    fi
  done
  [ "$busy" = 0 ]
}

_sendq_take() {
  local f tag sum c start
  _sendq_recover || return 1
  for f in "$d"/*.msg; do
    [ -f "$f" ] || continue
    [ ! -L "$f" ] || return 1
    start="${delivery_start// /_}"; start="${start//:/-}"
    tag="claimed.$delivery_pid.$start"
    sum="$(_sendq_stamp "$tag" "$f")" || return 1
    c="$f.sending.$tag.$sum"
    if ! _sendq_move "$f" "$c"; then
      [ -e "$f" ] || _sendq_move "$c" "$f"
      return 1
    fi
    printf '%s' "$c"
    break
  done
  return 0
}

_sendq_submitting() {
  local tag sum next
  tag="${_sendq_claim##*.sending.}"
  _sendq_intact "$_sendq_claim" || return 1
  tag="${tag%.*}"; tag="submitting.${tag#*.}"
  sum="$(_sendq_stamp "$tag" "$_sendq_claim")" || return 1
  next="${_sendq_claim%.sending.*}.sending.$tag.$sum"
  if ! _sendq_locked _sendq_move "$_sendq_claim" "$next"; then
    [ -f "$_sendq_claim" ] || _sendq_claim="$next"
    return 1
  fi
  _sendq_claim="$next"
}

_sendq_finish() {
  local c="$1"
  if ! _sendq_intact "$c"; then
    _sendq_review "$c" damaged
    return 1
  fi
  case "$2" in
    0|2) rm -f "$c" ;;
    *)
      case "$c" in
        *.sending.submitting.*) _sendq_review "$c" uncertain ;;
        *) _sendq_return "$c" || return 1
           printf '[outsourcerer] %s: queued message waiting (%s)\n' "$sid" "${OSRC_SEND_EVIDENCE:-not delivered}" >&2 ;;
      esac
      return 1 ;;
  esac
}

osrc_sendq_flush() {
  local sid="$1" d delivery_pid delivery_start _sendq_claim msg rc
  _ff_name_ok "$sid" || return 1
  d="$(_osrc_sendq_dir "$sid")"; [ -d "$d" ] || return 0
  _delivery_identity || delivery_start=unknown
  [ -n "$delivery_pid" ] || return 1
  while :; do
    _sendq_claim="$(_sendq_locked _sendq_take)" || return 1
    [ -n "$_sendq_claim" ] || return 0
    rc=1
    if msg="$(cat "$_sendq_claim" && printf x)" && _sendq_intact "$_sendq_claim"; then
      rc=0
      OSRC_SEND_REQUEUE=0 _managed_session_send "$sid" "${msg%x}" || rc=$?
    fi
    _sendq_locked _sendq_finish "$_sendq_claim" "$rc" || return 1
    if [ "$rc" = 0 ]; then printf '[outsourcerer] %s: queued message delivered\n' "$sid" >&2
    else printf '[outsourcerer] %s: queued message submitted, delivery unverified (%s)\n' "$sid" "${OSRC_SEND_EVIDENCE:-no reaction yet}" >&2; fi
  done
}

_sendq_decide() {
  local review="$d/.review-$1"
  [ ! -L "$review" ] && [ -f "$review/uncertain" ] && [ ! -L "$review/uncertain" ] || return 1
  case "$2" in
    resend) _sendq_move "$review/uncertain" "$d/$(date +%s)-review-$1.retry.msg" ;;
    drop) _sendq_move "$review/uncertain" "$review/dropped" ;;
    *) return 1 ;;
  esac
}

_osrc_session_queue() {
  local sid="${1:-}" d
  [ "$#" = 3 ] && _ff_name_ok "$sid" && [[ "$2" =~ ^[0-9]+-[0-9]+-[0-9]+$ ]] || return 1
  d="$(_osrc_sendq_dir "$sid")"
  [ -d "$d" ] && [ ! -L "$d" ] && _sendq_locked _sendq_decide "$2" "$3" || {
    printf 'No matching unresolved queue message for %s.\n' "$sid" >&2; return 1
  }
  if [ "$3" = resend ]; then
    printf 'Queued for resend to %s.\n' "$sid"
    osrc_sendq_flush "$sid"
  else printf 'Dropped queued message %s for %s.\n' "$2" "$sid"; fi
}
