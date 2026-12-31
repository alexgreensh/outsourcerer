# shellcheck shell=bash
# Only observed or dispatched models enter this comparison. A proposed
# replacement never becomes the reviewer's identity.
_swarm_fields() {
  local inputs="${1:-unknown}" reviewer
  reviewer="$(_swarm_known_family "${2:-}")" || reviewer=""
  jq -cn --arg b "$inputs" --arg r "$reviewer" --arg fact "$(_swarm_review_fact "$inputs" "$reviewer")" \
    '{builder_family:$b, reviewer_family:($r | if .=="" then "unknown" else . end), review_family:$fact}'
}

_swarm_enqueue_fields() {
  local builder reviewer
  builder="$(_swarm_builder_model "$1" "$2" "$3")" || builder=""
  reviewer="$(_swarm_session_model "$(_osrc_review_reviewer)")" || reviewer=""
  _swarm_fields "$(_swarm_known_family "$builder")" "$reviewer"
}

# The queue's only action remains sending to its configured reviewer.
# A copyable command is for the operator, never a request to the reviewer.
_swarm_review_line() {
  local fields="$1" model="${2:-}" b r fact alt name
  b="$(_osrc_jq_text -r '.builder_family // "unknown"' <<<"$fields")"
  r="$(_osrc_jq_text -r '.reviewer_family // "unknown"' <<<"$fields")"
  fact="$(_osrc_jq_text -r '.review_family // "unknown"' <<<"$fields")"
  printf 'Review family: %s (builder %s, reviewer %s)' "$fact" "$b" "$r"
  [ "$fact" != independent ] && [ "$b" != unknown ] && [ "${OSRC_REVIEW_OTHER_FAMILY:-1}" != 0 ] || return 0
  alt="$(_swarm_outside "$b" "$model")" && [ -n "$alt" ] || { printf '. No ready alternative at this strength.'; return 0; }
  name="review-${alt##*|}-$$"
  printf '. Operator only, for a fresh reviewer: OUTSOURCERER_TMUX=%s %s session start --provider %s -m %s' \
    "$name" "$(_osrc_self)" "${alt##*|}" "${alt%%|*}"
}

_swarm_review_next_line() {
  local item="$1" session="$2" model fields builder
  model="$(_swarm_session_model "$session")" || model=""
  builder="$(_osrc_jq_text -r '.builder_family // "unknown"' "$item")" || return 1
  fields="$(_swarm_fields "$builder" "$model")" || return 1
  if [ -n "$session" ]; then
    _osrc_jq_set "$item" --argjson fields "$fields" 'if .state=="queued" then . += $fields else error("moved") end' || return 1
  fi
  _swarm_review_line "$fields" "$model"
}

# Join a manual branch review back to the exact job on the board.
_swarm_job_review() {
  local job="$1" file="$OSRC_JOBS/$1/worktree.json" branch head item
  _osrc_id_ok "$job" && [ -d "$OSRC_HOME/review/items" ] && [ -f "$file" ] || return 1
  # One read: the board asks this for every job on every export.
  IFS=$'\037' read -r branch head < <(_osrc_jq_text -r '[.branch, .head_sha] | map(strings) | select(length==2) | join("\u001f")' "$file" 2>/dev/null) || return 1
  case "$head" in ''|*[!a-fA-F0-9]*) return 1 ;; esac
  item="$OSRC_HOME/review/items/${branch//\//-}-${head:0:7}.json"
  _osrc_review_current "$item" "${branch//\//-}" "$head" || return 1
  jq -ce --arg h "$head" --arg b "$branch" '
    select(.head==$h and .branch==$b and .source=="manual" and .stale!=true)
    | {builder_family,reviewer_family,review_family}' "$item"
}

# A running or finished review may have hopped since its initial pick.
_swarm_task_view() {
  local task="$1" job model fields inputs
  job="$(_osrc_jq_text -r '.job // empty' <<<"$task")"
  if _swarm_is_judge "$task"; then
    inputs="$(_osrc_jq_text -r '.builder_family // "unknown"' <<<"$task")"
    model="$(_swarm_lane_model "$job")" || model=""
    fields="$(_swarm_fields "$inputs" "$model")" || return 1
  else
    fields="$(_swarm_job_review "$job")" || { printf '%s' "$task"; return 0; }
  fi
  jq -c --argjson fields "$fields" '. += $fields' <<<"$task"
}

# Append to the existing Mission Control note without replacing progress.
_swarm_hub_note() {
  local id="$1" head="${2:-}" ref="${3:-}" item fact="" file
  _osrc_id_ok "$id" || return 0
  if [ -n "$head" ]; then
    item="$OSRC_HOME/review/items/$id-${head:0:7}.json"
    if _osrc_review_current "$item" "$id" "$head"; then
      fact="$(_osrc_jq_text -r --arg h "$head" --arg id "$id" 'select(.lane==$id and .head==$h and .stale!=true) | .review_family // "unknown"' "$item")"
    fi
  else
    if [[ "$ref" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/t[0-9]+$ ]]; then
      file="$OSRC_HOME/plans/${ref%/*}/tasks/${ref#*/}.json"
      item=""
      [ ! -f "$file" ] || IFS= read -r -d '' item < "$file" || :
      case "$item" in *'"builder_family"'*)
        if jq -e --arg id "$id" '.job==$id' <<<"$item" >/dev/null; then
          fact="$(_swarm_task_view "$item" | _osrc_jq_text -r '.review_family // empty')"
        fi ;;
      esac
    fi
    [ -n "$fact" ] || fact="$(_swarm_job_review "$id" | _osrc_jq_text -r '.review_family // empty')"
  fi
  case "$fact" in independent|'same family'|unknown) printf ' · Review family: %s' "$fact" ;; esac
}
