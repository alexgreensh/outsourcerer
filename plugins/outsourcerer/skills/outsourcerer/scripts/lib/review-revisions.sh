# shellcheck shell=bash
# The plan lock covers both the input snapshot and the transition that uses it.
# Only the claim writes review fields. The scalar fields keep single-build readers working.
_review_revisions() {
  local plan="$1" reviewer="$2" mode="$3" target="${4:-}" verified="${5:-}" data rows row id old now wt br live repo
  data="$(_ft_jq -ces --arg r "$reviewer" '
    INDEX(.id) as $by | $by[$r] | select(.require_verdict == true)
    | [(.deps // [])[] as $id | $by[$id]
       | select(.shape == "ship" or . == null)
       | {key:$id, value:(.head_sha // ""), worktree, branch, landed}] as $inputs
    | ($inputs | from_entries) as $heads
    | (if has("reviewed_heads") then (.reviewed_heads | if type == "object" then . else {} end)
       elif ($heads | length) == 1 and has("reviewed_head") then
         {(.review_target // ($heads | keys[0])): .reviewed_head}
       else {} end) as $old
    | {heads:$heads, old:$old, finished:(.state=="done"), inputs:($inputs | INDEX(.key))}' "$(_plan_dir "$plan")"/tasks/t*.json)" || {
    echo "Cannot read the build commits for review $reviewer in plan $plan."; return 2; }
  rows="$(_ft_jq -c --arg mode "$mode" '
    . as $d | (if $mode == "claim" then .heads else .old end) as $old
    | (($old + .heads) | keys[]) as $id
    | {id:$id, old:$old[$id], now:$d.heads[$id]} + $d.inputs[$id]' <<<"$data")" || return 2
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    { IFS= read -r id; IFS= read -r old; IFS= read -r now; } <<<"$(_ft_jq -r '
      .id, (.old,.now | if type == "string" and test("^[^[:space:]]+$") then . else "" end)' <<<"$row")"
    # Older plans recorded no commit. Work that already landed needs no second review.
    if [ -z "$old" ] && [ "$mode" = check ] && [ "$id" != "$target" ] && _ft_jq -e '.landed == true' <<<"$row" >/dev/null; then continue; fi
    if [ "$id" = "$target" ] && [ "$old" != "$verified" ]; then now="$verified"; fi
    # A sibling can move in git before another done check updates its task file.
    if [ -n "$now" ] && [ "$old" = "$now" ] && declare -F _land_worker_head >/dev/null; then
      wt="$(_ft_jq -r '.worktree // ""' <<<"$row")"
      br="$(_ft_jq -r '.branch // ""' <<<"$row")"
      if [ -n "$wt$br" ]; then
        repo="$(_ft_jq -r '.repo // ""' "$(_plan_dir "$plan")/plan.json")"
        live="$(_land_worker_head "$repo" "$wt" "$br")"
        # Cleanup can remove both sources of a completed review's commit.
        if [ -n "$live" ]; then now="$live"
        elif [ "$mode" = check ] && [ ! -e "$wt/.git" ] && _ft_jq -e '.finished' <<<"$data" >/dev/null; then :
        elif ! _ft_jq -e '.landed' <<<"$row" >/dev/null; then now=""; fi
      fi
    fi
    if [ -z "$old" ] || [ "$old" != "$now" ]; then
      printf 'review %s does not approve revision of %s (reviewed %s, current %s). Get a fresh review with outsourcerer plan run --plan %s\n' \
        "$reviewer" "$id" "${old:-missing}" "${now:-missing}" "$(_osrc_q "$plan")"
      return 1
    fi
  done <<<"$rows"
  if [ "$mode" = claim ]; then
    _ft_jq -ce '.heads | {reviewed_heads:.} + (if length == 1 then
      {review_target:keys[0],reviewed_head:.[keys[0]]} else {} end)' <<<"$data"
  fi
}

# A stale verdict consumes no retry or review round. Keep the last snapshot until
# the next claim so even forced landing knows this review already started.
_REVIEW_RESET='.state = "todo" | .job = "" | .evidence = "" | .result = $why
  | del(.verdict_failed, .verifying_at, .verifying_pid, .verifying_start, .verifying_token)
  | .attempt_base = ([(.attempts // 0), ((.jobs // []) | length)] | max)'

_review_current_locked() {
  local plan="$1" tid="$2" why rc=0
  why="$(_review_revisions "$plan" "$tid" check)" || rc=$?
  [ "$rc" = 0 ] && return 0
  echo "$why" >&2
  [ "$rc" = 1 ] || return 2
  FACTORY_EVENT_NOTE="$why" _task_update "$plan" "$tid" "$_REVIEW_RESET" --arg why "$why" || return 2
  return 1
}

_review_reconcile_locked() {
  local plan="$1" ids tid rc
  ids="$(_task_list "$plan" | _ft_jq -r '.[] | select(.state == "done" and .require_verdict == true) | .id')" || return 1
  for tid in $ids; do
    rc=0; _review_current_locked "$plan" "$tid" || rc=$?
    [ "$rc" -lt 2 ] || return 1
  done
  return 0
}

_review_hold_claim() {
  local plan="$1" tid="$2" why="$3"
  why="$why Check the build first, then run outsourcerer task release $tid --plan $(_osrc_q "$plan") --answer 'review again'."
  echo "$why" >&2
  FACTORY_EVENT_NOTE="$why" _task_update_locked "$plan" "$tid" \
    '.state="held" | .hold.reason=$why | .hold.answer="" | .hold.until_epoch=0' --arg why "$why"
}

# Manual completion owns a particular verifying claim. Only its checker may undo it.
_review_manual_current() {
  local why rc=0
  _ft_jq -e '.require_verdict == true' <<<"$3" >/dev/null || return 0
  why="$(_review_revisions "$1" "$2" check)" || rc=$?
  [ "$rc" = 0 ] && return 0
  echo "$why" >&2
  if [ "$rc" = 1 ]; then
    FACTORY_EVENT_NOTE="$why" _task_done_update "$_REVIEW_RESET" --arg why "$why"
  else
    _task_done_update '.state = $prev' --arg prev "$_TASK_DONE_PREV"
  fi
  return 1
}

_review_done_current() {
  _ft_jq -e '.require_verdict == true' <<<"$3" >/dev/null || return 0
  _review_revisions "$1" "$2" check >&2
}

# Force can override a verdict, but cannot approve work the reviewer never saw.
_review_force_done() (
  local plan="$1" tid="$2" result="$3" t repo head=""
  _plan_lock "$plan" || return 1
  trap '_plan_unlock "$plan"' EXIT
  t="$(_task_get "$plan" "$tid")" || return 1
  _review_done_current "$plan" "$tid" "$t" || return 1
  if _ft_jq -e '.shape=="ship"' <<<"$t" >/dev/null; then
    repo="$(_ft_jq -r '.repo // ""' "$(_plan_dir "$plan")/plan.json")" || return 1
    head="$(_land_worker_head "$repo" "$(_ft_jq -r '.worktree // ""' <<<"$t")" "$(_ft_jq -r '.branch // ""' <<<"$t")")"
  fi
  _OSRC_FORCED_DONE=1 FACTORY_EVENT_NOTE="marked done by hand${result:+: $result}" _task_update "$plan" "$tid" \
    'if .state == "canceled" then error("canceled") else .state = "done"
     | if .shape == "ship" then .evidence="" else . end
     | if $head != "" then .head_sha=$head else . end
     | if $r != "" then .result=$r else . end end' --arg r "$result" --arg head "$head" \
    || die "$tid could not be marked done (it was canceled meanwhile?). See: outsourcerer task show $tid --plan $plan"
  echo "$tid marked done by hand (no check was run)."
)
