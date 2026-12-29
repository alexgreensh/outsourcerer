# shellcheck shell=bash
# lib/wake_log.sh: the durable wake queue and its acknowledgments (delivery: _wake_consume, outsourcerer.sh).
#
# One damaged line must cost one line. Readers skip it, so every other wake is still delivered, and a
# rewrite moves it to <file>.damaged first, so nothing is discarded unseen. A file that cannot be read
# at all is an error, never an empty queue: no rewrite follows it.

_wake_append() {
  local event="$1" now
  have jq || return 1
  printf '%s' "$event" | jq -e '.event_id | type == "string" and test("^[A-Za-z0-9._-]+$")' >/dev/null 2>&1 || return 1
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  event="$(printf '%s' "$event" | jq -c --arg created_at "$now" '. + {schema_version:"1",created_at:$created_at}')" || return 1
  _state_append "$OSRC_WAKE_QUEUE" "$event"
}

_wake_ack() {
  local event_id="$1" now record
  case "$event_id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  record="$(jq -cn --arg id "$event_id" --arg acked_at "$now" '{schema_version:"1",event_id:$id,acked_at:$acked_at}')" || return 1
  _state_append "$OSRC_WAKE_ACK" "$record"
}

# _wake_rows <file> [damaged]: its usable lines, or only the damaged ones. rc 1 = cannot be read.
_wake_rows() {
  local raw
  [ -e "$1" ] || [ -L "$1" ] || return 0
  [ ! -L "$1" ] && have jq || return 1
  raw="$(cat "$1" 2>/dev/null && printf x)" || return 1
  printf '%s' "${raw%x}" | jq -Rr --arg want "${2:-usable}" '. as $line | select(length > 0)
    | (try (fromjson | type == "object" and (.event_id | type == "string" and length > 0)) catch false) as $ok
    | select($ok == ($want == "usable")) | $line'
}

# Caller holds the lock on <file> and is about to rewrite it.
_wake_set_aside() { # <file>
  local bad f="$1.damaged"
  bad="$(_wake_rows "$1" damaged)" || return 1
  [ -n "$bad" ] || return 0
  [ ! -L "$f" ] && ( umask 077; printf '%s\n' "$bad" >> "$f" ) 2>/dev/null || return 1
  echo "outsourcerer: damaged wake records moved to $f" >&2
}

# Every wake not acknowledged yet, one per line.
_wake_drain() {
  local acks queue
  acks="$(_wake_rows "$OSRC_WAKE_ACK")" && queue="$(_wake_rows "$OSRC_WAKE_QUEUE")" || return 1
  [ -n "$queue" ] || return 0
  # Acknowledgments, a blank line, then the queue.
  printf '%s\n\n%s\n' "$acks" "$queue" | jq -Rrn 'foreach inputs as $l ({acked: {}};
    if .queue then .out = $l elif $l == "" then .queue = true else .acked[$l | fromjson.event_id] = true end;
    if (.out // "") == "" or .acked[.out | fromjson.event_id] then empty else .out end)'
}

# _wake_pending <event_id> -> 0 if an UNACKED event with this id is already in the wake queue.
# Used by the stale-signature wake pass (generation-independent event ids): one pending alarm per
# (session, state) -- the event stays queued until delivered, and re-fires after ack if the session
# is still stale on a later generation.
_wake_pending() {
  local rows
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  rows="$(_wake_drain)" && [ -n "$rows" ] || return 1
  jq -sre --arg id "$1" 'any(.[]; .event_id == $id)' <<<"$rows" >/dev/null
}

_wake_drop_id() { # <file> <event_id>: rewrite the file without that id, read and written under its lock
  local kept rc=0
  [ -f "$1" ] || return 0
  _state_lock_acquire "$1" || return 1
  kept="$(_wake_rows "$1")" &&
    { [ -z "$kept" ] || kept="$(jq -Rr --arg id "$2" '. as $l | select(fromjson.event_id != $id) | $l' <<<"$kept")"; } &&
    _wake_set_aside "$1" && _state_file_rewrite_locked "$1" "$kept" || rc=1
  _state_lock_release "$1" || rc=1
  return "$rc"
}

# _wake_rearm_id <event_id>: retire the delivered (acked) traces of a generation-independent stale
# event id so a fresh alarm under the SAME id is deliverable. Acks are per id: without this the drain
# suppresses the fresh event for as long as the delivered copies linger, and every tick appends another
# undeliverable copy. The ack goes BEFORE the queue lines, so an interrupted re-arm can only lose an ack
# (delivered again), never trap an event behind a dead ack. Reading under the lock keeps a wake that is
# appended meanwhile.
_wake_rearm_id() {
  have jq || return 1
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ ! -L "$OSRC_WAKE_QUEUE" ] && [ ! -L "$OSRC_WAKE_ACK" ] || return 1
  _wake_drop_id "$OSRC_WAKE_ACK" "$1" && _wake_drop_id "$OSRC_WAKE_QUEUE" "$1"
}

# Rewrite the queue to only UNACKNOWLEDGED wakes, then clear the acks (every acked event is consumed).
# The queue lock is held across read and rewrite, so a concurrent _wake_append lands before (included)
# or after (appended to the new file). A lost ack only delivers its wake again.
_wake_queue_compact() {
  have jq || return 1
  [ -f "$OSRC_WAKE_QUEUE" ] || return 0
  [ ! -L "$OSRC_WAKE_QUEUE" ] && [ ! -L "$OSRC_WAKE_ACK" ] || return 1
  local count pending rc=0 threshold="${OSRC_WAKE_COMPACT_LINES:-200}"
  case "$threshold" in ''|*[!0-9]*|0) threshold=200 ;; esac
  count="$(wc -l < "$OSRC_WAKE_QUEUE" 2>/dev/null | tr -d ' ')"
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -gt "$threshold" ] || return 0
  _state_lock_acquire "$OSRC_WAKE_QUEUE" || return 1
  pending="$(_wake_drain)" && _wake_set_aside "$OSRC_WAKE_QUEUE" &&
    _state_file_rewrite_locked "$OSRC_WAKE_QUEUE" "$pending" || rc=1
  _state_lock_release "$OSRC_WAKE_QUEUE"
  [ "$rc" = 0 ] || return 1
  [ -f "$OSRC_WAKE_ACK" ] || return 0
  _state_lock_acquire "$OSRC_WAKE_ACK" || return 1
  _wake_set_aside "$OSRC_WAKE_ACK" && _state_file_rewrite_locked "$OSRC_WAKE_ACK" "" || rc=1
  _state_lock_release "$OSRC_WAKE_ACK"
  [ "$rc" = 0 ]
}
