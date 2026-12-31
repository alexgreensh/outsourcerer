# shellcheck shell=bash
# Reads see one atomic snapshot. All writers share the waiter's receipt lock.
_sv_pending() { # <dir> <operation> [args]
  local file="$1/pending.json"; shift
  OSRC_JOBS="$OSRC_JOBS" python3 -I -X utf8 "$_OSRC_FACTORY_DIR/lib/pending_results.py" "$file" "$@"
}

# A takeover brings the old session's unread results along, and has the new one's waiter reread the
# log: what the lanes said before the takeover was never delivered to it.
_sv_pending_adopt() { # <old session> <new session> [only this target]
  local from="$OSRC_HOME/supervise/$1" to="$OSRC_HOME/supervise/$2" rc=0 i=0
  mkdir -p "$to" && : > "$to/replay" || return 1
  [ -s "$from/pending.json" ] || return 0
  until _sv_lock_try "$to/delivered.lock" 30; do i=$((i+1)); [ "$i" -lt 50 ] || return 1; sleep 0.1; done
  i=0
  until _sv_lock_try "$from/delivered.lock" 30; do
    i=$((i+1)); [ "$i" -lt 50 ] || { _sv_lock_rel "$to/delivered.lock"; return 1; }
    sleep 0.1
  done
  _sv_pending "$to" adopt "$from/pending.json" "${3:-}" || rc=1
  _sv_lock_rel "$from/delivered.lock"; _sv_lock_rel "$to/delivered.lock"
  return "$rc"
}

_sv_pending_update() {
  local dir="$1" rc=0 i=0; shift
  [ -s "$dir/pending.json" ] || { echo "No pending results for this session." >&2; return 1; }
  until _sv_lock_try "$dir/delivered.lock" 30; do
    i=$((i+1)); [ "$i" -lt 50 ] || { echo "Result delivery is busy." >&2; return 1; }
    sleep 0.1
  done
  _sv_pending "$dir" "$@" || rc=$?
  _sv_lock_rel "$dir/delivered.lock"
  return "$rc"
}

_sv_waiter_key() { # <session> <explicit ids>
  if [ "${_sv_all:-0}" = 1 ]; then printf '@all'
  else printf '%s' "${_SV_SIDE_KEY:-${1:-ids-$(printf '%s' "$2" | cksum | awk '{print $1}')}}"; fi
}

# Resolve a task before retry removes its job. Help, previews and inspection
# commands never count as actions on a result.
_sv_result_target() {
  local op="$1" target="" plan="" item; shift
  case "$op" in
    result|cancel) printf '%s' "${1:-}"; return ;;
    review)
      case "${1:-}:${2:-}" in
        queue:add|next:--exact) printf '%s' "${3:-}" ;;
        ack:*|requeue:*|sendback:*)
          item="$(_osrc_review_resolve "${2:-}")" || return 1
          jq -r '.lane // empty' "$(_osrc_rv_item "$item")" ;;
      esac
      return ;;
    task) case "${1:-}" in retry|cancel) shift ;; *) return ;; esac ;;
    land) ;;
    *) return ;;
  esac
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run|--help|-h) return ;;
      --plan) plan="${2:-}"; shift ;;
      --plan=*) plan="${1#--plan=}" ;;
      --into|--check|--setup) shift ;;
      -*) ;;
      *) target="$1" ;;
    esac
    shift
  done
  case "$target" in
    t[0-9]*) plan="$(_plan_resolve "$plan")" || return 1
      _task_get "$plan" "$target" | jq -r '.job // empty' ;;
    *) printf '%s' "$target" ;;
  esac
}

_sv_result_command() { # <operation> <command> [args]
  local op="$1" command="$2" sid dir target key="" action=handled candidates=""; shift 2
  sid="$(_owner_sid)"; dir="$OSRC_HOME/supervise/$sid"
  if [ -n "$sid" ] && [ -s "$dir/pending.json" ]; then
    target="$(_sv_result_target "$op" "$@" 2>/dev/null)"
    if [ -n "$target" ]; then key="$(_sv_pending "$dir" latest "$target")"
    elif [ "$op" = review ] && [ "${1:-}" = next ]; then
      # Plain review next chooses under its own queue lock. Only the item
      # actually sent can settle a revision that was read, or that has no result to open.
      candidates="$(_osrc_review_items json | jq -cs --slurpfile pending "$dir/pending.json" '
        ($pending[0] | to_entries | map(select(.value.current and (.value.state=="read" or .value.direct))
          | {key:.value.target,value:.key}) | from_entries) as $read |
        map(select(.state=="queued" and $read[.lane])
          | {key:([.id,.lane,.head,.registration]|tojson),value:$read[.lane]}) | from_entries')"
    fi
  fi
  # Snapshot before the command. A new revision may arrive while it runs.
  "$command" "$@" || return $?
  if [ -n "$candidates" ] && [ "$candidates" != '{}' ]; then
    key="$(_osrc_review_items json | jq -rs --argjson keys "$candidates" '
      [.[] | select(.state=="inflight" and .stale!=true) | $keys[[.id,.lane,.head,.registration]|tojson] // empty]
      | if length==1 then .[0] else empty end')"
  fi
  [ -n "$key" ] || return 0
  [ "$op" != result ] || action=read
  _sv_pending_update "$dir" "$action" "$key" || echo "Could not update pending result $key." >&2
}

_sv_cancel() {
  if _machine_exists "${1:-}"; then _machine_show cancel "$1"; else cmd_cancel "$@"; fi
}
