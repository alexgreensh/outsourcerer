# shellcheck shell=bash
# Job metadata starts with the parent's proposed route. Only the child knows
# which model made it through the gates, including on a second attempt.
_swarm_record_route() {
  local jd="${OSRC_JOB_DIR:-}" model
  [ "${_job_child:-0}" = 1 ] && [ -n "$jd" ] && [ "${jd%/*}" = "$OSRC_JOBS" ] || return 0
  _osrc_id_ok "${jd##*/}" && [ -f "$jd/meta.json" ] || return 0
  if [ "$#" -gt 0 ]; then model="$1"; else model="$(_osrc_route_launched_model)" || model=""; fi
  _osrc_jq_set "$jd/meta.json" --arg m "$model" '.actual_model=$m |
    del(.observed_model,.model_check,.model_target,.model_source)' ||
    printf 'Could not record the dispatched model for %s\n' "${jd##*/}" >&2
}

# A known hosted model is the one passed to the vehicle. Codex cloud exec
# accepts no model argument here. A label like "claude default" is not an id.
_swarm_lane_model() {
  local id="$1" head="${2:-}" remote="$OSRC_HOME/remote/$1.json" jd="$OSRC_JOBS/$1"
  _osrc_id_ok "$id" || return 1
  if [ -f "$remote" ]; then
    _osrc_jq_text -er --arg h "$head" '
      select($h=="" or .head==$h)
      | .actual_model // .resolved_model // (if .vehicle!="codex" then .model else null end)
      | strings | select(endswith(" default")|not)' "$remote"
  elif [ -f "$jd/meta.json" ]; then
    if [ -n "$head" ] && [ -f "$jd/worktree.json" ]; then
      jq -e --arg h "$head" '.head_sha==$h' "$jd/worktree.json" >/dev/null || return 1
    fi
    _osrc_jq_text -er 'if .model_check=="mixed" then "mixed:" + (.observed_model | strings) else
      ((.observed_model | strings | select(.!="unknown" and .!="")) // .actual_model // .resolved_model) | strings end' "$jd/meta.json"
  else
    return 1
  fi
}

# A manual queue entry can name a branch instead of a job. Require both
# branch and full head to identify exactly one job, never just its slug.
_swarm_builder_model() {
  local lane="$1" head="$2" branch="$3" id
  if [ -z "${_OSRC_RV_BRANCH:-}" ]; then
    _swarm_lane_model "$lane" "$head"
    return
  fi
  set -- "$OSRC_JOBS"/*/worktree.json
  [ -f "$1" ] || return 1
  id="$(_osrc_jq_text -rn --arg b "$branch" --arg h "$head" '
    [inputs | select(.branch==$b and .head_sha==$h) | input_filename | gsub("\\\\";"/") | split("/")[-2]]
    | select(length==1) | .[0]' "$@")" || return 1
  [ -n "$id" ] && _swarm_lane_model "$id" "$head"
}

_swarm_session_model() {
  local s="$1" event provider observed
  [ -n "$s" ] || return 1
  event="$(_session_registry_last_event "$s")" || return 1
  provider="$(_osrc_jq_text -er 'select(.event!="end") | .provider // empty' <<<"$event")" || return 1
  _managed_endpoint_live "$s" "$s" || return 1
  observed="$(_session_model_observe "$provider" "tmux:$s" "$s")" || observed=""
  case "$observed" in
    ''|unknown) _osrc_jq_text -er '((.observed_model | select(. != "unknown" and . != "")) // .resolved_model // .model) | strings' <<<"$event" ;;
    *) printf '%s' "$observed" ;;
  esac
}

# Include every dependency, even a missing record. A legacy plan's requested
# model may guide its explicit candidate order but cannot prove independence.
_swarm_inputs() {
  local plan="$1" task="$2" mode="${3:-}" rows dep id model family result=""
  rows="$(_task_list "$plan" | jq -c --argjson t "$task" '
    INDEX(.[]; .id) as $byid | $t.deps[]? | $byid[.] // {}')" || return 1
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    id="$(_osrc_jq_text -r '(.job | select(.!="")) // .lane // empty' <<<"$dep")"
    model=""
    if [ -n "$id" ]; then model="$(_swarm_lane_model "$id" "$(_osrc_jq_text -r '.head_sha // ""' <<<"$dep")")" || model=""
    else model="$(_osrc_jq_text -r '.actual_model // .resolved_model // empty' <<<"$dep")"; fi
    if [ -z "$model" ] && [ "$mode" = legacy ]; then model="$(_osrc_jq_text -r '.model // empty' <<<"$dep")"; fi
    family="$(_swarm_known_family "$model")" || family=unknown
    case " $result " in *" $family "*) ;; *) result="${result:+$result }$family" ;; esac
  done <<<"$rows"
  printf '%s' "${result:-unknown}"
}
