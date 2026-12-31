# Direct mail changes both lanes' reply expectations. Take cursor locks in byte
# order, each in its own shell because the state lock uses one file descriptor.
_ol_direct_write() {
  local LC_ALL=C first="$1" second="$2" rc=0
  [ "$first" != "$second" ] || { _ol_msg_write "$@"; return; }
  if [[ "$first" > "$second" ]]; then first="$2"; second="$1"; fi
  _mkdir_private "$OSRC_HOME/msgs" || return 1
  _state_lock_acquire "$OSRC_HOME/msgs/$first.read" || return 1
  (
    _state_lock_acquire "$OSRC_HOME/msgs/$second.read" || exit 1
    _ol_direct_locked "$@" || rc=$?
    _state_lock_release "$OSRC_HOME/msgs/$second.read"
    exit "$rc"
  ) || rc=$?
  _state_lock_release "$OSRC_HOME/msgs/$first.read"
  return "$rc"
}

# An id may be assigned to a new job while a question is outstanding.
_ol_run_key() {
  local d="$OSRC_JOBS/$1" started
  if [ -d "$d" ]; then
    started="$(cat "$d/started_at" 2>/dev/null)"
    case "$started" in *[!0-9]*) started="" ;; esac
    printf 'job%s' "$started"
  elif [ -f "$OSRC_HOME/remote/$1.json" ]; then printf remote
  else printf session
  fi
}

_ol_direct_locked() {
  local to="$1" from="$2" dir="$OSRC_HOME/msgs" seq state sender peer file
  sender="$(_ol_run_key "$from")"; peer="$(_ol_run_key "$to")"
  state="$(_ol_reply_state "$to" 2>/dev/null)" || state=""
  seq="$(_ol_msg_write "$@")" || return 1
  printf '%s' "$seq"
  case "$state" in
    '') ;;
    blocked|permission-blocked|parked|ready)
      printf 'lane msg: %s is waiting (%s) and may need help to resume\n' "$to" "$state" >&2 ;;
    *) printf 'lane msg: %s has ended (%s) and will not read this message unless resumed\n' "$to" "$state" >&2 ;;
  esac
  file="$dir/$from.await/p-$to.pending"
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
    _ol_session_reply_state "$id"
  fi
}

_ol_session_reply_state() {
  local id="$1" pid row gone="" lane key
  # An owner may have resumed with a new pid. A live row wins over stale rows.
  if [ -d "$OSRC_HOME/owners/$id" ]; then
    while read -r pid; do
      [ -n "$pid" ] || continue
      _devin_pid_gone "$pid" || return 1
      gone=stopped
    done < <(_osrc_hub_cc_rows | awk -F'|' -v id="$id" '$1==id {print $5}')
  fi
  if [ -f "$OSRC_SESSION_REGISTRY" ]; then
    row="$(jq -rs --arg id "$id" '
      [ .[] | objects | select(.session_id==$id or .cc_session_id==$id) ] | last |
      if .event=="end" then
        if .receipt=="crash-reap" then "failed" else "stopped" end
      elif .state=="parked" or .state=="blocked" then .state
      elif .event=="start" or .event=="effort" then
        [.engine_pid,.harness_pid] | map(select(.!=null) | tostring) |
        if length>0 and all(test("^[1-9][0-9]*$")) then join(" ") else "unknown" end
      elif .!=null then "unknown" else empty end' "$OSRC_SESSION_REGISTRY")" || return 1
    case "$row" in
      stopped|failed|parked|blocked) printf '%s' "$row"; return ;;
      '') ;;
      unknown) gone="" ;;
      *)
        gone=stopped
        for pid in $row; do _devin_pid_gone "$pid" || gone=""; done ;;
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

# Called under the reader lock. Only this renderer emits a nonnumeric prefix.
# Queue acknowledgments for after printing, like the mailbox cursor.
_ol_notices() {
  local self="$1" file from to sender peer seq state why current seen pause
  for file in "$OSRC_HOME/msgs/$self.await/"*.pending; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    read -r from to sender peer seq seen < "$file" || continue
    [ "$from" = "$self" ] && _osrc_lane_id_ok "$to" &&
      [ "$file" = "$OSRC_HOME/msgs/$self.await/p-$to.pending" ] || continue
    [[ "$seq" =~ ^[1-9][0-9]*$ && "$peer" =~ ^(job[0-9]*|remote|session)$ ]] || continue
    [ "$sender" = "$(_ol_run_key "$self")" ] || continue
    current="$(_ol_run_key "$to")"
    pause=""
    if [[ "$peer" =~ ^job[0-9]+$ && "$current" =~ ^job[0-9]+$ && "$peer" != "$current" ]]; then
      state="job id reused"; why="was replaced before replying"
    else
      [ "$peer" = "$current" ] || [[ "$peer" = job && "$current" = job* ]] || continue
      state="$(_ol_reply_state "$to" 2>/dev/null)" || continue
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
    out="$out[tool notice] $to $why ($state)"$'\n'
    notice_updates[${#notice_files[@]}]="$pause"
    notice_files[${#notice_files[@]}]="$file"
  done
}

_ol_ack_notices() {
  local i=0 file
  while [ "$i" -lt "${#notice_files[@]}" ]; do
    file="${notice_files[i]}"
    if [ -n "${notice_updates[i]}" ]; then
      ( umask 077; printf '%s\n' "${notice_updates[i]}" > "$file.new" ) &&
        mv -f "$file.new" "$file" || return 1
    else
      rm -f "$file" || return 1
    fi
    i=$((i+1))
  done
}
