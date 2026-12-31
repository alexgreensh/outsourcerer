# Manual retries and recovery of interrupted worker launches.
_task_cli_retry() {
  _task_cli_args "$@"; set -- ${_TASK_ARGV[@]+"${_TASK_ARGV[@]}"}
  local tid="" model="" t note tok job
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -m|--model)
        [ -z "$model" ] && [ -n "${2:-}" ] && [[ "$2" != -* ]] || die "task retry needs one model after -m"
        model="$2"; shift 2 ;;
      -*) die "task retry: unknown option '$1'" ;;
      *) [ -z "$tid" ] || die "task retry takes one task id"; tid="$1"; shift ;;
    esac
  done
  _task_id_ok "$tid" || die "task retry needs a task id, e.g. outsourcerer task retry t2 --plan $_TASK_PLAN"
  if [ -n "$model" ] && declare -F _exclude_refuse >/dev/null; then _exclude_refuse "$model" "task retry"; fi
  t="$(_task_get "$_TASK_PLAN" "$tid")" || exit 1
  tok="$(printf '%s' "$t" | _ft_jq -r '.attempt_token // ""')"
  # A manual choice releases the automatic fallback constraint. Keep the attempt history.
  local reset='def retry:
    .state = "todo" | .job = "" | .worktree = "" | .branch = "" | .base_sha = ""
    | .head_sha = "" | .evidence = "" | .claimed_by = "" | .launch_failed = false
    | del(.last_fail_class) | if $m != "" then .model = $m else . end;'
  # Recover an interrupted launch only when its claim is stale.
  if _task_claim_stale "$t"; then
    job="$(_task_find_job_by_ref "$_TASK_PLAN" "$tid" "$t")" || return 1
    if [ -n "$job" ]; then
      _task_adopt_job "$_TASK_PLAN" "$tid" "$job" "$tok" || return 1
      echo "$tid recovered its existing worker $job. See: outsourcerer task show $tid --plan $_TASK_PLAN"
      return 0
    fi
    FACTORY_EVENT_NOTE="recovered a launch that never finished" _task_update "$_TASK_PLAN" "$tid" \
      "$reset"'if .state != "running" or (.job // "") != "" or (.attempt_token // "") != $tok or (.claimed_at // 0) != $at then error("moved on")
       else retry end' \
      --arg m "$model" --arg tok "$tok" --argjson at "$(printf '%s' "$t" | _ft_jq -c '.claimed_at // 0')" \
      || die "$tid changed while recovering it. See: outsourcerer task show $tid --plan $_TASK_PLAN"
    echo "$tid was stuck starting (its launcher stopped before the worker began); it is back in line."
    return 0
  fi
  _att_task_record "$_TASK_PLAN" "$tid" "$(printf '%s' "$t" | _ft_jq -r '.result // ""')"; FACTORY_EVENT_NOTE="retry by hand" _task_update "$_TASK_PLAN" "$tid" \
    "$reset"'if (.attempt_token // "") != $tok or ((.state == "failed" or .state == "canceled") | not) then error("not retryable")
     elif (.hold.person_only or .hold.pending_risk) and .hold.answer=="" then .state = "held"
     else retry end' \
    --arg tok "$tok" --arg m "$model" \
    || die "only a failed or canceled task can be retried; $tid is $(_task_get "$_TASK_PLAN" "$tid" 2>/dev/null | _ft_jq -r '.state // "unknown"')."
  if [ "$_FACTORY_LAST_TO" = held ]; then echo "$tid still needs a personal answer. Use task release."; return 0; fi
  note="$(_task_release_worktree "$_TASK_PLAN" "$t")"
  [ -n "$note" ] && echo "$note"
  echo "$tid is back in line. It runs when its dependencies are done (start it now with: outsourcerer task start $tid --plan $_TASK_PLAN)."
}
