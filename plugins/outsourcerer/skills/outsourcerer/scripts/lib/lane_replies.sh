# Direct mail changes both lanes' reply expectations. Take tracking locks in byte
# order, each in its own shell because the state lock uses one file descriptor.
_ol_direct_write() {
  local LC_ALL=C first="$1" second="$2" rc=0 stopped_engine=""
  [ "$first" != "$second" ] || { _ol_msg_write "$@"; return; }
  # Renewal may wait for the registry. Never make either lane wait behind it.
  if [ ! -d "$OSRC_JOBS/$1" ] && [ ! -f "$OSRC_HOME/remote/$1.json" ]; then
    stopped_engine="$(_ol_stopped_engine "$1" 2>/dev/null)" || stopped_engine=""
  fi
  if [[ "$first" > "$second" ]]; then first="$2"; second="$1"; fi
  _mkdir_private "$OSRC_HOME/msgs" || return 1
  _state_lock_acquire "$OSRC_HOME/msgs/$first.tracking" || return 1
  (
    _state_lock_acquire "$OSRC_HOME/msgs/$second.tracking" || exit 1
    _ol_direct_locked "$@" || rc=$?
    _state_lock_release "$OSRC_HOME/msgs/$second.tracking"
    exit "$rc"
  ) || rc=$?
  _state_lock_release "$OSRC_HOME/msgs/$first.tracking"
  return "$rc"
}

# An id may be assigned to a new job while a question is outstanding.
_ol_run_key() {
  local d="$OSRC_JOBS/$1" key tmp
  if [ -d "$d" ]; then
    # Slot polling rewrites started_at. Mint once per directory, including for
    # older jobs, and never replace another writer's token.
    # Only direct senders hold the tracking lock for legacy repairs.
    if [ ! -s "$d/.reply-id" ] && [ ! -L "$d/.reply-id" ]; then
      tmp="$(mktemp "$d/.reply-id.XXXXXXXX")" || return 1
      if ( _heartbeat_token ) > "$tmp" && read -r key < "$tmp" && [[ "$key" =~ ^[0-9a-f-]+$ ]]; then
        # An older sender could leave an empty file. Repair it under the lock.
        if [ "${2:-}" = create ] && [ -f "$d/.reply-id" ] && [ ! -s "$d/.reply-id" ]; then
          mv -f "$tmp" "$d/.reply-id" || :
        else
          ln "$tmp" "$d/.reply-id" 2>/dev/null || :
        fi
      fi
      rm -f "$tmp"
    fi
    [ -f "$d/.reply-id" ] && [ ! -L "$d/.reply-id" ] &&
      read -r key < "$d/.reply-id" && [[ "$key" =~ ^[0-9a-f-]+$ ]] || return 1
    printf 'job-%s' "$key"
  elif [ -f "$OSRC_HOME/remote/$1.json" ]; then printf remote
  else
    local session generation status endpoint harness started engine engine_start
    if _ol_session_row "$1"; then printf '%s' "$generation"; else printf session; fi
  fi
}

_ol_direct_locked() {
  local to="$1" from="$2" dir="$OSRC_HOME/msgs" seq state sender peer file id
  local session_rows="" session_loaded=""
  for id in "$from" "$to"; do
    [ -d "$OSRC_JOBS/$id" ] || [ -f "$OSRC_HOME/remote/$id.json" ] || _ol_session_snapshot
  done
  sender="$(_ol_run_key "$from" create)" || sender=""
  peer="$(_ol_run_key "$to" create)" || peer=""
  state="$(_ol_reply_state "$to" "$stopped_engine" 2>/dev/null)" || state=""
  seq="$(_ol_msg_write "$@")" || return 1
  printf '%s' "$seq"
  case "$state" in
    '') ;;
    blocked|permission-blocked|parked|ready)
      printf 'lane msg: %s is waiting (%s) and may need help to resume\n' "$to" "$state" >&2 ;;
    *) printf 'lane msg: %s has ended (%s) and will not read this message unless resumed\n' "$to" "$state" >&2 ;;
  esac
  file="$dir/$from.await/p-$to.pending"
  if [ -z "$sender" ] || [ -z "$peer" ]; then
    rm -f "$dir/$to.await/p-$from.pending" "$file"
    printf 'lane msg: message delivered but could not identify the jobs for reply tracking\n' >&2
    return 0
  fi
  rm -f "$dir/$to.await/p-$from.pending" &&
    _mkdir_private "$dir/$from.await" &&
    ( umask 077; printf '%s %s %s %s %s\n' "$from" "$to" "$sender" "$peer" "$seq" > "$file.new" ) &&
    mv -f "$file.new" "$file" ||
    printf 'lane msg: message delivered but could not save reply tracking for %s\n' "$to" >&2
}

# Missing evidence is not an ending. In particular, the remote status display
# folds unreadable records into failed and an owner directory proves no liveness.
_ol_reply_state() {
  local id="$1" jd="$OSRC_JOBS/$1" remote="$OSRC_HOME/remote/$1.json" st pid file row
  if [ -d "$jd" ]; then
    st="$(cat "$jd/status")" || return 1
    case "$st" in
      running|'stalled?'|'exploring?'|no-progress-writes)
        # Do not turn a missing or damaged pid record into a dead process.
        for file in "$jd/pid" "$jd/supervisor_pid"; do
          [ -e "$file" ] || continue
          pid="$(cat "$file")" || return 1
          case "$pid" in ''|0*|*[!0-9]*) return 1 ;; esac
          kill -0 "$pid" 2>/dev/null || _devin_pid_gone "$pid" || return 1
        done
        [ -n "${pid:-}" ] || return 1 ;;
      launching) return 1 ;;
      parked) printf parked; return ;;
      *) _osrc_job_ended "$st" || return 1 ;;
    esac
    st="$(OSRC_RECONCILE_READ_ONLY=1 _reconcile_status "$id")" || return 1
    _osrc_job_ended "$st" && printf '%s' "$st"
  elif [ -f "$remote" ]; then
    row="$(jq -ers "$_OSRC_RR_DEF"'select(length==1) | .[0] | select(type=="object" and
      ((.branch_deleted // false) | type=="boolean") and
      ((.head_ready // false) | type=="boolean") and
      ((.result_rc // "") | tostring | test("^([1-9][0-9]*)?$")) and
      (.check.state!="done" or (.check.rc | type=="number"))) | '"$_OSRC_RR_ROW" "$remote")" || return 1
    _osrc_remote_rec_set "$row"
    st="$(_osrc_remote_state_rec "$id")"
    case "$st" in done|failed|ready) printf '%s' "$st" ;; esac
  else
    _ol_session_reply_state "$@"
  fi
}

# One snapshot for all pending sessions. Keep the harness identity across
# engine renewals. Never feed record delimiters from the registry to read.
_ol_session_snapshot() {
  [ -z "${session_loaded:-}" ] || return 0
  session_loaded=1
  [ -f "$OSRC_SESSION_REGISTRY" ] || return 0
  session_rows="$(_ol_session_rows "$OSRC_SESSION_REGISTRY" 2>/dev/null)" || session_loaded=error
}

_ol_session_rows() {
  jq -rs '
    def field: if .==null then "" else tostring end;
    def pid: field | if test("^([1-9][0-9]*)?$") then . else "invalid" end;
    map(objects | select(.session_id | type=="string"))
    | sort_by(.ts // "") | reverse[]
    | (.session_id, (.cc_session_id | strings)) as $id |
      [ $id, .session_id,
        (if (.harness_pid|pid|test("^[1-9]")) then
           "session-" + (.harness_pid|tostring|@base64) + "-" + (.pid_start|field|@base64)
         else "session" end),
        (if .event=="end" then (if .receipt=="crash-reap" then "failed" else "stopped" end)
         elif .state=="parked" or .state=="blocked" then .state
         elif any(.pid_start, .engine_pid_start; .!=null and type!="string") then "unknown"
         elif .event=="start" or .event=="effort" then "probe" else "unknown" end),
        (.endpoint // ("tmux:"+.session_id)), (.harness_pid|pid), (.pid_start|field),
        (.engine_pid|pid), (.engine_pid_start|field) ]
      | select(all(.[]; type=="string" and (test("[[:cntrl:]]")|not)))
      | join("\u001f")' "$@"
}

_ol_session_row() {
  local alias
  [ "$session_loaded" != error ] || return 1
  while IFS=$'\x1f' read -r alias session generation status endpoint harness started engine engine_start; do
    [ "$alias" = "$1" ] || continue
    [ -z "${2:-}" ] || [ "$generation" = "$2" ] || continue
    return 0
  done <<< "$session_rows"
  return 1
}

# Look back only for a specific run. An archived ending can never establish
# the current identity of a sender or recipient.
_ol_session_ending() {
  local session generation status endpoint harness started engine engine_start
  local archive="$OSRC_HOME/msgs/session-ends.json"
  if ! _ol_session_row "$1" "$2"; then
    [ -f "$archive" ] && [ ! -L "$archive" ] || return 1
    session_rows="$(jq -c '.[]' "$archive" | _ol_session_rows)" || return 1
    _ol_session_row "$1" "$2" || return 1
  fi
  case "$status" in stopped|failed) printf '%s' "$status" ;; *) return 1 ;; esac
}

_ol_engine_key() {
  printf '%s\037' "$session" "$endpoint" "$harness" "$started" "$engine" "$engine_start"
}

_ol_stopped_engine() {
  local session_rows="" session_loaded="" session generation status endpoint harness started engine engine_start
  _ol_session_snapshot
  _ol_session_row "$1" && [ "$status" = probe ] || return 1
  [ "$(_ol_session_reply_state "$1")" = stopped ] && _ol_engine_key
}

_ol_session_reply_state() {
  local id="$1" pid gone="" lane key session generation status endpoint harness started engine engine_start
  # An owner may have resumed with a new pid. A live row wins over stale rows.
  if [ -d "$OSRC_HOME/owners/$id" ]; then
    while read -r pid; do
      [ -n "$pid" ] || continue
      _devin_pid_gone "$pid" || return 1
      gone=stopped
    done < <(_osrc_hub_cc_rows | awk -F'|' -v id="$id" '$1==id {print $5}')
  fi
  [ "$session_loaded" != error ] || return 1
  if _ol_session_row "$id"; then
    case "$status" in
      stopped|failed|parked|blocked) printf '%s' "$status"; return ;;
      probe)
        pid="${engine:-$harness}"
        case "$pid" in ''|invalid) return 1 ;; esac
        gone=""
        if [ "$#" -gt 1 ]; then
          # A direct send has a fresh snapshot under lock. Discard stale probes.
          [ "$2" = "$(_ol_engine_key)" ] && gone=stopped
        else
          # A denied process probe is not proof of death.
          kill -0 "$pid" 2>/dev/null || _devin_pid_gone "$pid" || return 1
          _session_engine_stopped "$session" "$endpoint" "$harness" "$started" "$engine" "$engine_start" && gone=stopped
        fi ;;
      *) gone="" ;;
    esac
  fi
  if [ -n "$gone" ]; then printf stopped; return; fi
  if [ -f "$OSRC_HOME/lanes/state/$id.limitpark" ] &&
     read -r key lane < "$OSRC_HOME/lanes/state/$id.limitpark" &&
     _lane_down_active "$(_osrc_limit_tok "$lane")"; then printf parked; fi
}

_ol_pending() {
  local f
  for f in "$OSRC_HOME/msgs/$1.await/"*.pending; do [ ! -f "$f" ] || return 0; done
  return 1
}

# Probe outside both locks. The drain rechecks each pending record after
# obtaining the cursor, so two waiters cannot print the same notice.
_ol_notices() {
  local self="$1" file from to sender peer seq state why current seen pause original own=""
  local session_rows="" session_loaded=""
  for file in "$OSRC_HOME/msgs/$self.await/"*.pending; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    IFS= read -r original < "$file" || continue
    read -r from to sender peer seq seen <<< "$original" || continue
    [ "$from" = "$self" ] && _osrc_lane_id_ok "$to" &&
      [ "$file" = "$OSRC_HOME/msgs/$self.await/p-$to.pending" ] || continue
    # A timestamp from an older sender cannot identify either job reliably.
    if [[ "$sender" =~ ^job[0-9]*$ || "$peer" =~ ^job[0-9]*$ ]]; then
      _ol_change_pending "$self" "$file" "$original" ""
      continue
    fi
    [[ "$seq" =~ ^[1-9][0-9]*$ && "$peer" =~ ^(job-[0-9a-f-]+|remote|session[-A-Za-z0-9+/=]*)$ ]] || continue
    case "$sender:$peer" in session*|*:session*) _ol_session_snapshot ;; esac
    [ -n "$own" ] || own="$(_ol_run_key "$self")" || continue
    if [ "$sender" != "$own" ]; then
      case "$sender:$own" in
        job*:job-*|session-*:session-*) _ol_change_pending "$self" "$file" "$original" "" ;;
      esac
      continue
    fi
    current="$(_ol_run_key "$to")" || continue
    pause=""
    if [[ "$peer" =~ ^job-[0-9a-f-]+$ && "$current" =~ ^job-[0-9a-f-]+$ && "$peer" != "$current" ]]; then
      state="job id reused"; why="was replaced before replying"
    else
      if [ "$peer" = "$current" ]; then
        state="$(_ol_reply_state "$to" 2>/dev/null)" || continue
      elif [[ "$peer" = session-* ]]; then
        state="$(_ol_session_ending "$to" "$peer" 2>/dev/null)" || continue
      else
        continue
      fi
      case "$state" in
        done|'done?') why="ended without replying" ;;
        failed|timeout|wedged) why="failed" ;;
        stopped|interrupted|canceled) why="stopped" ;;
        parked|blocked|permission-blocked|ready)
          [ "$seen" != paused ] || continue
          why="is waiting for help and may resume"
          pause="$from $to $sender $peer $seq paused" ;;
        *) continue ;;
      esac
    fi
    notice_lines[${#notice_files[@]}]="[tool notice] $to $why ($state)"
    notice_originals[${#notice_files[@]}]="$original"
    notice_updates[${#notice_files[@]}]="$pause"
    notice_files[${#notice_files[@]}]="$file"
  done
}

# Compare and update under the same tracking lock as direct sends. A reply
# or a newer question during output must survive the old acknowledgment.
_ol_change_pending() (
  local lock="$OSRC_HOME/msgs/$1.tracking" file="$2" line rc=0
  _state_lock_acquire "$lock" || exit 1
  if [ -f "$file" ] && IFS= read -r line < "$file" && [ "$line" = "$3" ]; then
    if [ -n "$4" ]; then
      ( umask 077; printf '%s\n' "$4" > "$file.new" ) &&
        mv -f "$file.new" "$file" || rc=1
    else
      rm -f "$file" || rc=1
    fi
  fi
  _state_lock_release "$lock"
  exit "$rc"
)

_ol_render_notices() {
  local i=0 line lock="$OSRC_HOME/msgs/$self.tracking"
  [ "${#notice_files[@]}" -gt 0 ] || return 0
  # A reply already visible in the mailbox can still be clearing its
  # question. Let that writer finish before rechecking the pending files.
  # Keep the cursor descriptor in the parent and release before output.
  ( _state_lock_acquire "$lock" && _state_lock_release "$lock" ) || return 1
  while [ "$i" -lt "${#notice_files[@]}" ]; do
    if [ -f "${notice_files[i]}" ] && IFS= read -r line < "${notice_files[i]}" &&
       [ "$line" = "${notice_originals[i]}" ]; then
      out="$out${notice_lines[i]}"$'\n'
    else
      notice_files[i]=""
    fi
    i=$((i+1))
  done
}

_ol_ack_notices() {
  local i=0 rc=0
  while [ "$i" -lt "${#notice_files[@]}" ]; do
    [ -z "${notice_files[i]}" ] ||
      _ol_change_pending "$self" "${notice_files[i]}" "${notice_originals[i]}" "${notice_updates[i]}" || rc=1
    i=$((i+1))
  done
  return "$rc"
}
