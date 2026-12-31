# Both integration paths use the index as evidence. A failed inspection proves no conflict.
_merge_unmerged() {
  local paths
  paths="$(git -C "$1" diff --name-only --diff-filter=U --no-ext-diff 2>/dev/null)" || return 1
  [ -n "$paths" ] || return 1
  printf '%s\n' "$paths" | _osrc_jq_text -Rsc 'split("\n") | map(select(length>0))'
}

_merge_clean_message() {
  LC_ALL=C tr -d '\000-\010\013-\037\177' | _explain_redact
}

_merge_target() {
  local reason
  # Only the first checkout inspection under the landing lock can undo a
  # previous sync. Never recover during a preview, crew promotion or final move.
  if [ "${FUNCNAME[1]:-}" = _land_checkout_of ] && [ -n "${_LAND_LOCK:-}" ] &&
     [ -z "${_LAND_IWT:-}" ] && [ "${dry:-1}" = 0 ] && [ "${pr:-1}" = 0 ] &&
     [ -n "${intent:-}" ]; then
    set -- "$@" --recover "$intent"
  fi
  reason="$(python3 -I "$_OSRC_FACTORY_DIR/lib/git_target.py" "$@" 2>&1)" && {
    printf '%s' "$reason"; return 0
  }
  printf '%s\n' "$reason" | _merge_clean_message >&2
  return 1
}

# Uses the landing attempt's receipt, target and output directory from _land_run.
_land_merge_failure() {
  local files conf why event verdict advice
  if files="$(_merge_unmerged "$_LAND_IWT")"; then
    conf="$(_fl_jq -r '.[0:10] | join(" ")' <<<"$files")"
    verdict=conflict; event=land_conflict
    why="merge conflict with $into: $conf; rebase the task branch or retry"
    advice="Bring the branch up to date with $into, then land again."
    if [ "$mode" = task ]; then
      advice="Rebase the branch onto $into in $wt and commit, then run $retry_hint (flow reviews must approve the new revision first)."
    fi
    advice="${branch:-$label} conflicts with $into in: $conf. $advice"
  else
    files='[]'; verdict=merge_failed; event=land_failed
    why="merge failed with $into: ${1:-git returned no diagnostic}"
    advice="$why"
  fi
  git -C "$_LAND_IWT" merge --abort >/dev/null 2>&1 || true
  _land_record "$rec_evf" "$(_fl_jq -cn --arg into "$into" --arg before "$before" --arg head "$head" \
    --argjson files "$files" --arg ts "$(_fl_now)" --arg verdict "$verdict" --arg reason "$why" \
    --arg mode "$( [ "$dry" = 1 ] && echo dry-run || echo merge)" \
    '{into:$into,target_before:$before,head_sha:$head,verdict:$verdict,reason:$reason,mode:$mode,ts:$ts}
     + (if ($files|length)>0 then {conflicts:$files} else {} end)')"
  if [ "$mode" = task ] && [ "$dry" = 0 ]; then
    _land_error "$plan" "$tid" "$why"
    _task_event "$plan" "$tid" "$event" "${conf:-$why}" >/dev/null 2>&1
  elif [ "$mode" = job ] && [ "$dry" = 0 ]; then
    _land_wake "$label" "land $label: $why"
  fi
  die "land: not landed. $advice $into is untouched."
}
