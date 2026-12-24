#!/usr/bin/env bash
# lib/events_rotate.sh -- lanes/events.jsonl becomes events.jsonl.1 once it passes OSRC_LANES_LOG_MAX
# bytes, and events.gen counts the rotations; a reader's cursor from the previous generation finishes
# .1 first (lib/supervise.sh, lib/watchsvc.sh).

_osrc_events_full() { # <file> -> rc 0 when it is past the limit
  local n max="${OSRC_LANES_LOG_MAX:-}"
  case "$max" in ''|*[!0-9]*) max=5000000 ;; esac
  n="$(wc -c 2>/dev/null < "$1" | tr -d ' ')"
  [ "${n:-0}" -gt "$max" ] 2>/dev/null
}

# _osrc_events_rotate <events.jsonl> -> rotate it when it is full. One process rotates at a time and
# measures again once it holds the lock: a second rotation right behind the first would replace .1, and
# every event nobody had read yet, with an almost empty file. Without the lock the log just grows until
# the next append tries again.
_osrc_events_rotate() {
  local f="$1" lk="$1.rotate" g gen
  _osrc_events_full "$f" || return 0
  _osrc_lock "$lk" || return 0
  if _osrc_events_full "$f"; then
    g="${f%/*}/events.gen"
    gen="$(cat "$g" 2>/dev/null)"; case "$gen" in ''|*[!0-9]*) gen=0 ;; esac
    mv -f "$f" "$f.1" 2>/dev/null && printf '%s\n' "$((gen + 1))" > "$g"
  fi
  _osrc_unlock "$lk"
  return 0
}
