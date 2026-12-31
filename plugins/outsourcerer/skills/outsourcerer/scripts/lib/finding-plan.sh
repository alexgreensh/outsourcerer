# The choice lives with the plan, outside the worker-writable mailbox.
cmd_plan_share() {
  local plan path data rc=0
  [ "$#" = 2 ] && [ -n "$1" ] || die "Use plan share <plan> on|off|auto."
  case "$2" in on|off|auto) ;; *) die "Use plan share <plan> on|off|auto." ;; esac
  plan="$(_plan_resolve "$1")" || return 1
  path="$(_plan_dir "$plan")/plan.json"
  _plan_lock "$plan" || return 1
  data="$(_ft_jq -ce --arg mode "$2" --arg group "plan-$(_new_job_id)" '
    .share = $mode | .finding_group //= $group' "$path")" &&
    _factory_write_json "$path" "$data" || rc=1
  _plan_unlock "$plan"
  [ "$rc" = 0 ] || die "Cannot save sharing choice for $plan."
  echo "Sharing findings: $2 for $plan (applies to future launches)."
}

_finding_plan_launch() {
  local gid mode override decision reason pj
  # Re-read after the claim. A restart must not replay a stale launch decision.
  pj="$(_ft_jq -ce . "$(_plan_dir "$plan")/plan.json")" || pj='{}'
  gid="$(_ft_jq -r '.finding_group // ""' <<<"$pj")"
  mode="$(_ft_jq -r '.share // "off"' <<<"$pj")"
  override="$(_ft_jq -r '.share // ""' <<<"$t")"
  if [ "$override" = off ] || [ "$mode" = off ] || [ -z "$gid" ]; then mode=off
  elif [ "$override" = on ]; then mode=on; fi
  _finding_decide plan "$mode"
  _finding_prepare plan
  _finding_announce "$plan"
  if [ "$decision" = on ]; then prompt="$prompt$(_finding_instructions)"; fi
}

_finding_plan_status() {
  local gid mode clashes
  clashes="$(_plan_clashes "$(_plan_dir "$plan")" "$view")"
  gid="$(_ft_jq -r '.finding_group // ""' <<<"$pj")"
  mode="$(_ft_jq -r '.share // "off"' <<<"$pj")"
  if [ "$json" = 1 ]; then
    _ft_jq -n --argjson p "$pj" --argjson t "$view" --argjson counts "$(_finding_counts "$gid")" \
      --argjson clashes "$clashes" '{plan:$p,tasks:$t,findings:$counts,clashes:$clashes}'
  else
    _plan_clash_lines status <<<"$clashes"
    printf 'Sharing findings: %s. ' "$mode"
    _finding_summary "$gid"
  fi
}
