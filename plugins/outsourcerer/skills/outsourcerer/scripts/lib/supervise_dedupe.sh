# shellcheck shell=bash
# lib/supervise_dedupe.sh: one event per change, delivered once, to the newest waiter.
#
# Two supervise processes armed for the same orchestrator (a re-arm while an older background one
# still runs) used to both log the same idle (two rows, same second) and both deliver it, because
# each keeps its own in-memory cursor (2026-11-17 live log: osrc-auto-S2 at 1794879921, S2b at
# 1794888272). A missed wake is worse than a duplicate, so every guard here fails toward delivery.
#   1. Per-target lock around observe+emit: one process reads and logs a target at a time. A process
#      that finds it held skips the target for that poll (it stays pending). A lock whose owner died,
#      or older than OSRC_SUPERVISE_LOCK_STALE seconds (default 120), is broken. Work under it is
#      bounded well under that limit (the watch scan, lib/supervise_watch.sh); the honesty guard runs
#      after it is released.
#   2. Delivered ledger per orchestrator key ($OSRC_HOME/supervise/<sid or ids-hash>/delivered),
#      keyed on each row's own id: a row printed by one supervise is never printed by another.
#      Delivery is a claim under the ledger's lock. If that lock cannot be had, _sv_deliver says so
#      (rc 2) and the caller keeps its cursor and batch for the next poll: nothing is dropped. A
#      ledger lock older than OSRC_SUPERVISE_LEDGER_STALE seconds (default 30) is broken.
#   3. Newest waiter wins: each armed supervise takes an arm sequence number. A supervise that sees a
#      LIVE supervise armed after it for the same key prints one "superseded" line and exits without
#      delivering, so an event never goes to an older, unread waiter.
# Every lock this run holds is listed in _SV_HELD and released by the EXIT trap (TERM/INT/HUP exit
# through it), so a killed supervise leaves no lock behind for the next one to wait out.

_sv_held_add() { _SV_HELD="${_SV_HELD:-}$1
"; }
_sv_held_del() { _SV_HELD="$(printf '%s' "${_SV_HELD:-}" | grep -vxF -- "$1")
"; }
_sv_main_exit() {
  local l
  [ -z "${_SV_MAIN_DIR:-}" ] || rm -f -- "$_SV_MAIN_DIR/armed.$$" "$_SV_MAIN_DIR/armseq.$$" 2>/dev/null
  while IFS= read -r l; do [ -n "$l" ] && _sv_lock_rel "$l"; done <<< "${_SV_HELD:-}"
  return 0
}

_sv_lock_dir() { printf '%s/state/%s.lock' "$(_sv_lanes)" "$1"; }

# Locks are directories (mkdir is atomic) holding an `owner` file: "<pid> <nonce>" of the holder.
#   Stale: the owner pid is dead, or the lock is older than <stale-seconds> (legacy or ownerless).
#   Break: one breaker at a time (<lock>.brk, mkdir), which re-checks staleness under it, so a breaker
#     that judged an old lock stale never deletes the fresh lock another breaker just took (H6: six
#     processes breaking one stale lock had 2-6 holders in 26/30 trials).
#   Release: only by the owner, so a holder that ran past the stale limit never frees its successor.
# bash 3.2 has no BASHPID; a ( subshell ) is a different holder from its parent, so ask the kernel.
_sv_lock_me() { # sets _SV_ME to "<real pid> <nonce>" for this (sub)shell
  _SV_ME_AT="${_SV_ME_AT:-}"   # set -u on bash 4+ aborts on the ${var#pat} reads below while it is unset
  if [ "${BASH_SUBSHELL:-0}" = 0 ]; then _SV_ME_AT="0:$$"
  elif [ "${_SV_ME_AT:-x}" = "${_SV_ME_AT#*:}" ] || [ "${_SV_ME_AT%%:*}" != "$BASH_SUBSHELL" ]; then
    _SV_ME_AT="$BASH_SUBSHELL:$(exec /bin/sh -c 'echo $PPID')"
  fi
  case "${_SV_ME:-}" in "${_SV_ME_AT#*:} "*) ;; *) _SV_ME="${_SV_ME_AT#*:} $RANDOM$RANDOM" ;; esac
}
_sv_lock_take() { # <lock-dir>: mkdir it and stamp this process as owner
  _osrc_atomic_mkdir "$1" || return 1
  printf '%s\n' "$_SV_ME" > "$1/owner" 2>/dev/null; _sv_held_add "$1"; return 0
}
_sv_lock_stale() { # <lock-dir> <stale-seconds>
  local o="" m
  [ -r "$1/owner" ] && read -r o _ 2>/dev/null < "$1/owner"
  case "$o" in ''|*[!0-9]*) ;; *) kill -0 "$o" 2>/dev/null || return 0 ;; esac
  m="$(stat -c %Y "$1" 2>/dev/null || stat -f%m "$1" 2>/dev/null)"
  case "$m" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(_sv_now) - m )) -ge "$2" ]
}
_sv_lock_try() { # <lock-dir> <stale-seconds> -> 0 when this process now holds it
  local l="$1" rc=1
  _sv_lock_me
  _sv_lock_take "$l" && return 0
  [ -d "$l" ] || return 1
  _sv_lock_stale "$l" "$2" || return 1
  if ! _osrc_atomic_mkdir "$l.brk"; then
    _sv_lock_stale "$l.brk" 10 && rmdir "$l.brk" 2>/dev/null   # a breaker killed mid-break (milliseconds of work)
    return 1
  fi
  if _sv_lock_stale "$l" "$2"; then rm -rf -- "$l" 2>/dev/null; _sv_lock_take "$l" && rc=0; fi
  rmdir "$l.brk" 2>/dev/null
  return "$rc"
}
_sv_lock_rel() { # <lock-dir>: release only a lock this process owns
  local o=""
  _sv_lock_me; _sv_held_del "$1"
  [ -d "$1" ] || return 0
  [ -r "$1/owner" ] && IFS= read -r o 2>/dev/null < "$1/owner"
  [ "$o" = "${_SV_ME:-}" ] || return 0
  rm -f -- "$1/owner"; rmdir "$1" 2>/dev/null
  return 0
}

_sv_target_lock() { # <id>
  mkdir -p "$(_sv_lanes)/state" 2>/dev/null
  _sv_lock_try "$(_sv_lock_dir "$1")" "$(_sv_num "${OSRC_SUPERVISE_LOCK_STALE:-}" 120)"
}
_sv_target_unlock() { _sv_lock_rel "$(_sv_lock_dir "$1")"; }

# Observe and log one target under its lock. A held lock = another process is on it right now:
# report nothing for it this poll, but keep it pending and owed a waiter.
_sv_observe_emit() { # <id> <now> <src> [owner]
  local rc=0
  if _sv_target_lock "$1"; then
    _sv_observe "$1" "$2" "$3" "${4:-}"
    _sv_emit "$1" "$2" "$3" "${4:-}" || rc=$?
    _sv_target_unlock "$1"
    # lib/honesty_life.sh: up to OSRC_GUARDS_SECS of work, so it runs after the target lock (H6) under its own.
    ! type _osrc_honesty_midrun >/dev/null 2>&1 || _osrc_honesty_midrun "$1" "$2" "$3" "${4:-}"
    return "$rc"
  fi
  SV_K=""; SV_D=""; SV_OUT=1; SV_PEND=1; SV_DROP=0; SV_STOPPED=0; SV_WT=""
  return 0
}

# ---- newest waiter wins ------------------------------------------------------------------------
_sv_arm_seq() { # <dir>: give this supervise the next arm number for its key ($dir/armseq.<pid>)
  local d="$1" n i=0
  until _sv_lock_try "$d/armseq.lock" 30; do i=$((i + 1)); [ "$i" -lt 100 ] || return 1; sleep 0.1; done
  n=$(( $(_sv_num "$(cat "$d/armseq" 2>/dev/null)" 0) + 1 ))
  printf '%s\n' "$n" > "$d/armseq"; printf '%s\n' "$n" > "$d/armseq.$$"
  _sv_lock_rel "$d/armseq.lock"
}

# A newer supervise supersedes this one only when its scope covers this one's: `*` covers all;
# an explicit list covers a list it contains. `supervise --session S i2` never silences a
# session-wide waiter, which still owes i1 its events.
_sv_scope_covers() { # <newer armed file> <mine armed file>
  local n m
  n="$(cat "$1" 2>/dev/null)"; m="$(cat "$2" 2>/dev/null)"
  [ -n "$n" ] || return 1
  grep -qxF '*' <<<"$n" && return 0
  grep -qxF '*' <<<"$m" && return 1
  [ -z "$(grep -vxF -f <(printf '%s\n' "$n") <<<"$m" | grep .)" ]
}

_sv_superseded() { # <dir> -> pid of a live supervise armed after this one whose scope covers it (rc 0), else rc 1
  local d="$1" mine f p n
  [ -f "$d/armseq.$$" ] || return 1   # --once: unranked, never superseded and never supersedes
  mine="$(_sv_num "$(cat "$d/armseq.$$" 2>/dev/null)" 0)"
  for f in "$d"/armseq.*; do
    p="${f##*.}"
    case "$p" in ''|*[!0-9]*|"$$") continue ;; esac
    n="$(_sv_num "$(cat "$f" 2>/dev/null)" 0)"
    [ "$n" -gt "$mine" ] || continue
    if kill -0 "$p" 2>/dev/null && case "$(ps -o command= -p "$p" 2>/dev/null)" in *supervise*) true ;; *) false ;; esac; then
      _sv_scope_covers "$d/armed.$p" "$d/armed.$$" || continue
      printf '%s' "$p"; return 0
    fi
    rm -f "$f" 2>/dev/null   # its supervise is gone
  done
  return 1
}

# Waiters are per session. `supervise --session X` run from session Y (a lane, another orchestrator)
# used to take X's arm sequence and silence X's own waiter, and `--stop --session X` from Y ended it:
# X then heard nothing. Y now gets its own key (X@from-Y) with its own cursor, ledger and arm numbers.
# A subagent or fork shares its parent's CLAUDE_CODE_SESSION_ID, so it cannot be told apart here.
_sv_side_key() { # <sid> -> "<sid>@from-<caller>" when the caller is a different Claude Code session
  local c; [ -n "$1" ] || return 1
  c="$(printf '%s' "${CLAUDE_CODE_SESSION_ID:-}" | tr -cd 'A-Za-z0-9._-' | cut -c1-128)"
  [ -n "$c" ] && [ "$c" != "$1" ] || return 1
  printf '%s@from-%s' "$1" "$c"
}

_sv_superseded_exit() { # <newer-pid>
  printf '[outsourcerer] supervise: superseded by a newer supervise for this session (pid %s); this one exits without delivering, the newer one reports.\n' "${1:-?}"
  exit 0
}

# ---- delivered ledger ("<ts>\t<row id>" lines) -------------------------------------------------
_sv_stall_id() { printf 'stall/%s/%s' "$1" "$2"; }

# One id per finished revision, the same for every reader: what it returned and when that run ended.
_sv_done_id() { # <id>, after _sv_observe set SV_H
  local f at=""
  for f in "$OSRC_JOBS/$1/exit" "$OSRC_HOME/autodetach/$1.rc"; do [ ! -f "$f" ] || at="$(_mtime "$f" 2>/dev/null)"; done
  [ ! -f "$OSRC_HOME/remote/$1.json" ] || at="$(jq -r '"\(.registration // "")-\(.head // "")"' "$OSRC_HOME/remote/$1.json" 2>/dev/null | tr -d '\n\t')"
  printf 'done/%s/%s/%s' "$1" "$SV_H" "$at"
}
# The shared log says a result exists; the reader's ledger says whether this reader got it. So a
# finished target always offers its row, and the ledger drops it when it was already delivered.
_sv_owed_row() { # <id> <now>
  printf '5\t%s\tdone\t%s\t%s\t%s\t%s' "$2" "$1" "$(printf '%s' "$SV_D" | tr '\t\n\r' '   ')" "$(_sv_next done "$1" | tr '\t\n\r' '   ')" "$(_sv_done_id "$1")"
}

_sv_owed_add() { # <id> <now>: add the row to the caller's batch once, however often it is polled
  local row; row="$(_sv_owed_row "$1" "$2")"
  case "$older"$'\n' in *$'\t'"${row##*$'\t'}"$'\n'*) ;; *) older="$older"$'\n'"$row" ;; esac
}
_sv_latest_done() { # <rows>: a result seen before and after its text was saved has two ids, show the newest
  printf '%s\n' "$1" | awk -F '\t' '
    { row[NR] = $0; key[NR] = $7 ~ /^done\// ? $4 : "" }
    key[NR] != "" && $2 + 0 >= at[$4] + 0 { at[$4] = $2; last[$4] = NR }
    END { for (i = 1; i <= NR; i++) if (key[i] == "" || last[key[i]] == i) print row[i] }'
}
# A folder's hand-ins count from when this reader began watching it. Saved once: re-arming never moves it.
_sv_watch_since() { # <state dir> <owner> <target>... -> {"watch.1": epoch}
  local d="$1" o="$2" id at sep="" out="{"; shift 2
  for id in "$@"; do
    case "$id" in watch.*) ;; *) continue ;; esac
    if [ ! -s "$d/$id.since" ]; then
      at="$(_mtime "$OSRC_HOME/owners/$o/$id" 2>/dev/null)"
      printf '%s\n' "$(_sv_num "$at" "$(_sv_now)")" > "$d/$id.since"
    fi
    out="$out$sep\"$id\":$(_sv_num "$(cat "$d/$id.since" 2>/dev/null)" 0)"; sep=,
  done
  printf '%s}' "$out"
}
_sv_drop_owned() { # <sid> <id>...: finished and delivered, so this session no longer owns them
  local sid="$1" id; shift
  for id in "$@"; do
    rm -f "$OSRC_HOME/owners/$sid/$id" 2>/dev/null
    ! type osrc_hub_seen_lane >/dev/null 2>&1 || osrc_hub_seen_lane "$sid" "$id"   # listed as finished
  done
}

_sv_ledger_filter() { # <ledger> <rows>: drop rows (prio ts kind target detail next id) already delivered
  [ -n "$2" ] || return 0
  if [ -s "$1" ]; then
    printf '%s\n' "$2" | awk -F '\t' 'NR == FNR { seen[$2] = 1; next } NF && !seen[$7]++' "$1" -
  else printf '%s\n' "$2" | awk -F '\t' 'NF && !seen[$7]++'; fi
}

_sv_ledger_add() { # <ledger> <rows>: record row ids, prune entries older than 24 h.
# The newest stall of each target and every finished result stay: an open session offers its result on each poll.
  local f="$1" since; [ -n "$2" ] || return 0
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  # Both the watcher and supervise commit here, under the same receipt lock.
  # A crash before this save leaves the event replayable from the original log.
  if [[ "$2" == *$'\tdone\t'* ]]; then
    _sv_ledger_filter "$f" "$2" | _sv_pending "${f%/*}" remember || return 1
  fi
  since=$(( $(_sv_now) - 86400 ))
  { [ ! -f "$f" ] || cat "$f"
    printf '%s\n' "$2" | awk -F '\t' 'NF { print $2 FS $7 }'
  } | awk -F '\t' -v since="$since" '
    $1 >= since { if (!seen[$2]++) print; next }
    $2 ~ /^done\// { key = $2; sub(/\/[^\/]*$/, "", key); if ($1 >= latest[key]) { previous[key]=$0; latest[key]=$1 }; next }
    $2 ~ /^stall\// { split($2, parts, "/"); if ($1 > latest[parts[2]]) { previous[parts[2]]=$0; latest[parts[2]]=$1 } }
    END { for (target in previous) print previous[target] }
  ' > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
}

# Deliver <rows> once: under the ledger's lock, drop what another supervise already printed, print
# $_SV_HEAD (if set) and the rest (batch merges replaceable progress only), then record the
# filtered batch. With $_SV_DIR set, a newer live supervise for that
# key takes the delivery instead.
#   rc 0 printed | 1 nothing left to print (delivered elsewhere) | 2 ledger lock busy: printed
#   nothing, the caller must keep its cursor | 3 superseded | 4 delivery failed, keep cursor
_sv_deliver() { # <ledger> <rows> <batch|all>
  _sv_check_stop
  local l="$1.lock" rows i=0 rc=0
  mkdir -p "${1%/*}" 2>/dev/null
  until _sv_lock_try "$l" "$(_sv_num "${OSRC_SUPERVISE_LEDGER_STALE:-}" 30)"; do i=$((i + 1)); [ "$i" -lt 50 ] || return 2; sleep 0.1; done
  if [ -n "${_SV_DIR:-}" ] && _sv_superseded "$_SV_DIR" >/dev/null; then _sv_lock_rel "$l"; return 3; fi
  # The answer file is its own permanent receipt. Don't replay private words through the shared log.
  if [ "$3" = answers ]; then
    _sv_check_stop
    _osrc_answer_deliver "$2" || rc=$?
    _sv_lock_rel "$l"
    return "$rc"
  fi
  rows="$(_sv_ledger_filter "$1" "$2")" || { _sv_lock_rel "$l"; return 4; }
  # batch: only a real (non-informational) row is worth a wake; `approved` rows ride along with one
  if [ -z "$rows" ] || { [ "$3" = batch ] && [ -z "$(printf '%s\n' "$rows" | awk -F '\t' 'NF && $3 != "approved"')" ]; }; then
    _sv_lock_rel "$l"; return 1
  fi
  _sv_check_stop
  _sv_print_rows "$rows" "$3" && _sv_ledger_add "$1" "$rows" || rc=4
  _sv_lock_rel "$l"
  return "$rc"
}

_sv_print_rows() {
  local rows="$1" tab _p ts kind tgt detail next _id; tab="$(printf '\t')"
  if [ "$2" = batch ]; then
    rows="$(printf '%s\n' "$rows" | sort -s -t "$tab" -k1,1n -k2,2nr |
      awk -F '\t' '{ d = $5; sub(/^still unresolved, waiting [0-9]+m: /, "", d) }
        $3 ~ /^(idle|drift|underused|nudged|approved)$/ { d = "" }   # only the newest matters
        $3 == "done" { d = $7 }                                      # every finished revision counts
        !seen[$4,$3,d]++')" || return 1
  fi
  [ -z "${_SV_HEAD:-}" ] || printf '%s\n' "$_SV_HEAD" || return 1
  while IFS="$tab" read -r _p ts kind tgt detail next _id; do
    if [ "$kind" = question ] && [ "${tgt#plan.}" != "$tgt" ] && [ -e "$OSRC_HOME/rules.sqlite" ] && declare -F _rules_event >/dev/null; then
      detail="$detail$(_rules_event "$tgt" "$next" "$detail")"
    fi
    printf 'EVENT %s %s %s %s\nNEXT %s\n' "$kind" "$tgt" "$ts" "$detail" "$next" || return 1
    case "$kind" in
      done|failed|approval|question|limit) ! declare -F _ol_ended_mail >/dev/null || _ol_ended_mail "$tgt" ;;
    esac
  done <<< "$rows"
}

_sv_check_stop() { [ ! -f "${stopmark:-}" ] || exit 0; }

_sv_birth() { TZ=UTC _pid_start_identity "$1"; }

# Older tickets contain the space-padded day printed by ps.
_sv_ticket_birth() {
  local value
  IFS= read -r value < "$1" || return 1
  printf '%s\n' "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]][[:space:]]*/ /g'
}

# Withdraw before reporting a stray signal. If rename won, let the worker
# finish cleanup without interrupting a delivery already in progress.
_sv_signal() {
  trap '' TERM INT HUP
  rm -f "$ticket"
  [ ! -f "$stopmark" ] || return 0
  signalled=1
  _sv_fail "killed by a signal" "$rearm"
  [ -z "$child" ] || kill -TERM "$child" 2>/dev/null
}

# Stop competes with retirement for the same directory entry. On one filesystem
# rename and unlink cannot both win. A delayed stopper never signals a PID or
# writes to a later waiter's ticket, even across --loop batches.
_sv_stop_waiters() {
  local dir="$1" ticket pid n=0 anc=" " p="$$" birth actual i marker known=" " pending=0 rc=0
  # A timed-out or interrupted stopper may never collect its acknowledgment.
  if [ -d "$dir" ]; then
    find "$dir" -maxdepth 1 -name 'done.ready.*.*' -type f -mmin +1 -exec rm -f {} + 2>/dev/null
  fi
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do anc="$anc$p "; p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"; done
  # Scan claimed tickets separately after ready ones. A concurrent rename
  # can win even between our read and mv, or during glob expansion.
  for ticket in "$dir"/ready.*.*; do
    [ -f "$ticket" ] || continue
    pid="${ticket##*/ready.}"; pid="${pid%%.*}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    case "$anc" in *" $pid "*) continue ;; esac
    actual="$(_sv_birth "$pid")" || actual=""
    birth="$(_sv_ticket_birth "$ticket" 2>/dev/null)" || continue
    if [ -z "$actual" ] || [ -z "$birth" ]; then
      if kill -0 "$pid" 2>/dev/null; then
        printf '[outsourcerer] supervise: waiter %s still running, cannot verify identity\n' "$pid" >&2
        known="$known$pid "; pending=1
      else rm -f "$ticket"; fi
      continue
    fi
    if [ "$actual" != "$birth" ]; then rm -f "$ticket"; continue; fi
    [ -f "$dir/armed.$pid" ] || [ -f "$dir/loop.$pid" ] || continue
    if ! ps -o command= -p "$pid" 2>/dev/null | grep -q 'outsourcerer.* supervise'; then
      printf '[outsourcerer] supervise: waiter %s cannot verify identity\n' "$pid" >&2
      pending=1; continue
    fi
    mv "$ticket" "$dir/stop.${ticket##*/}" 2>/dev/null || continue
    known="$known$pid "
    i=0
    while [ ! -f "$dir/done.${ticket##*/}" ] && [ "$i" -lt 100 ]; do
      sleep .1; i=$((i + 1))
    done
    if [ -f "$dir/done.${ticket##*/}" ]; then
      rm -f "$dir/done.${ticket##*/}"; n=$((n + 1))
    else
      printf '[outsourcerer] supervise: waiter %s has not confirmed stop\n' "$pid" >&2
      pending=1
    fi
  done
  for ticket in "$dir"/stop.ready.*.*; do
    [ -f "$ticket" ] || continue
    pid="${ticket##*/stop.ready.}"; pid="${pid%%.*}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    case "$anc$known" in *" $pid "*) continue ;; esac
    kill -0 "$pid" 2>/dev/null || { rm -f "$ticket"; continue; }
    actual="$(_sv_birth "$pid")" || actual=""
    birth="$(_sv_ticket_birth "$ticket" 2>/dev/null)" || continue
    if [ -z "$actual" ] || [ -z "$birth" ]; then
      printf '[outsourcerer] supervise: waiter %s has not confirmed stop, cannot verify identity\n' "$pid" >&2
    elif [ "$actual" != "$birth" ]; then
      rm -f "$ticket"; continue
    else
      printf '[outsourcerer] supervise: waiter %s has not confirmed stop\n' "$pid" >&2
    fi
    known="$known$pid "; pending=1
  done
  for marker in "$dir"/armed.* "$dir"/loop.*; do
    [ -f "$marker" ] || continue
    pid="${marker##*.}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    case "$anc$known" in *" $pid "*) continue ;; esac
    ps -o command= -p "$pid" 2>/dev/null | grep -q 'outsourcerer.* supervise' || continue
    for ticket in "$dir/ready.$pid".* "$dir/stop.ready.$pid".*; do
      [ ! -f "$ticket" ] || continue 2
    done
    [ -f "$marker" ] || continue
    known="$known$pid "; rc=1
    printf '[outsourcerer] supervise: waiter %s still running without a stop ticket (older version). Arm supervise again for this session to replace it.\n' "$pid" >&2
  done
  # A waiter still running is not a stop. Callers must see that in the exit code.
  [ "$pending" = 0 ] || rc=1
  [ "$pending" = 0 ] || [ "$n" -gt 0 ] || return "$rc"
  printf '[outsourcerer] supervise: stopped %s waiter(s) for %s\n' "$n" "${dir##*/}" >&2
  return "$rc"
}

# Keep the configured poll interval but notice a stop during long sleeps.
_sv_wait_poll() {
  local left=$1
  while [ "$left" -gt 0 ]; do
    _sv_check_stop
    sleep 1
    left=$((left - 1))
  done
}
