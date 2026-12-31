# Shared by task add, flow expansion and the final worker claim.
# A read-only verb may still request isolation. A writer always needs it.
_TASK_RIGHTS='
def task_rights:
  if .shape == null or .shape == "" then
    .shape = (if (.verb | IN("edit","yolo")) then "ship" else "scout" end)
  else . end
  | if .verb == null or .verb == "" then
      .verb = (if .shape == "ship" then "edit" else "run" end)
    else . end
  | if (.shape | IN("ship","scout") | not) then error("shape must be scout or ship")
    elif (.verb | IN("run","research","edit","yolo") | not) then error("verb must be run, research, edit or yolo")
    elif .shape == "scout" and (.verb | IN("edit","yolo")) then
      error("scout is report-only. Use shape ship for verb " + .verb)
    else . end;
'

# A branch wins over a tag of the same name. A remote branch, a tag or a commit id also works.
_task_base_commit() {
  local repo="$1" base="$2"
  [ -n "$repo" ] || return 1
  case "$base" in
    '') base=HEAD ;;
    -*) return 1 ;;
    *) git -C "$repo" rev-parse --verify -q "refs/heads/$base^{commit}" 2>/dev/null && return 0 ;;
  esac
  git -C "$repo" rev-parse --verify -q "$base^{commit}" 2>/dev/null
}

# Caller holds a claim. Resolve a named branch once and pass its commit to the worker.
_task_dispatch_setup() {
  local pj rights
  pj="$(_ft_jq -ce 'select(type=="object" and ((.repo // "")|type=="string") and
       (.base_branch == null or (.base_branch|type=="string")))' "$(_plan_dir "$plan")/plan.json")" ||
    { problem="cannot read plan $plan"; return 1; }
  repo="$(printf '%s' "$pj" | _ft_jq -r '.repo // ""')" || return 1
  base="$(printf '%s' "$pj" | _ft_jq -r '.base_branch // ""')" || return 1
  rights="$(printf '%s' "$t" | _ft_jq -er "$_TASK_RIGHTS"'task_rights | .shape + " " + .verb' 2>&1)" ||
    { problem="$rights"; return 1; }
  shape="${rights% *}"; verb="${rights#* }"
  wd="$PWD"
  if [ -n "$repo" ]; then
    git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1 ||
      { problem="the plan's repo $repo is not a git repository any more"; return 1; }
    wd="$repo"
  fi
  if [ "$shape" = ship ]; then
    [ -n "$repo" ] || { problem="ship tasks need their own worktree, and this plan has no repo. Make the plan with --repo <path>"; return 1; }
    wt=1
  fi
  if [ "$wt" = 1 ] || [ -n "$base" ]; then
    [ -n "$repo" ] || { problem="base branch '$base' requires a repository"; return 1; }
    base_sha="$(_task_base_commit "$repo" "$base")" ||
      { problem="cannot find base branch '${base:-HEAD}' in $repo"; return 1; }
    [ "$wt" = 1 ] || base_sha=""
  fi
}

# The planner still exposes depth order for dependency traversal. A free worker
# slot uses reachability instead. Sets count a diamond descendant only once.
_task_queue() {
  _task_view "$1" | _ft_jq -r --arg mode "$2" '
    now as $now
    | map(select(.state != "done" and .state != "canceled" and .state != "failed")) as $open
    | (reduce $open[] as $t ({};
         reduce ($t.deps // [])[] as $d (.; .[$d] += [$t.id]))) as $children
    | def descendants($root):
        {seen:{}, todo:[$root]}
        | until(.todo == [];
            .todo[-1] as $id | .todo |= .[:-1]
            | if .seen[$id] then . else .seen[$id]=true | .todo += ($children[$id] // []) end)
        | (.seen | length) - 1;
    map(select(.derived == "ready" and (.launch_after // 0) <= $now)
      | .unblocks = descendants(.id)
      | .since = ((try (.created | fromdateiso8601) catch null) // $now)
      | .aged = ($now - .since >= 1800))
    | sort_by([(.aged | not), (if .aged then 0 else -.unblocks end), .since, (.id[1:] | tonumber)])
    | .[] | if $mode == "dispatch" then .id else
       "\(.id)\t\(.title)\t\(if .aged then "waiting 30m or more, " else "" end)unblocks \(.unblocks), oldest first on ties"
      end'
}

_task_launch_due() {
  case "$1" in *'"launch_after"'*) ;; *) return 0 ;; esac
  local wait
  wait="$(printf '%s' "$1" | _ft_jq -er '((.launch_after // 0) - now) | ceil')" || return 1
  [ "$wait" -le 0 ] && return 0
  echo "Waiting ${wait}s before trying the worker again after a resource refusal." >&2
  return 1
}

# A missing pid, a timeout or a worker reporting memory pressure proves nothing.
# Accept a failed spawn syscall or an explicit preflight refusal only.
_task_resource_refusal() {
  local file="$1" resource syscall
  resource='resource temporarily unavailable|cannot allocate memory|not enough memory|too many open files( in system)?|EAGAIN|ENOMEM|EMFILE|ENFILE'
  syscall='(fork|vfork|posix_spawn|spawn|exec(ve)?)( failed)?'
  # Ignore intermediate shell retries and diagnostics quoted by a failed worker.
  tail -1 "$file" | grep -Eiq "^((bash|sh|[^:]+\.sh)(: line [0-9]+)?: )?$syscall: ($resource)$" && return 0
  grep -Fq 'the route preflight returned non-zero' "$file" &&
    grep -Eiq "(: |^)($resource)$" "$file"
}

_task_refund_launch() {
  local reason="no worker started, the system ran out of process slots, memory or file descriptors"
  FACTORY_EVENT_NOTE="$reason" _task_update "$1" "$2" '
    if .state != "running" or (.job // "") != "" or .attempt_token != $tok then error("claim lost") else
      .attempts = ([.attempts - 1, 0] | max) | .claimed_at = 0 | .claimed_by = ""
      | .launch_failed = false | .launch_refusals = ((.launch_refusals // 0) + 1)
      | if .launch_refusals >= 3 then
          .state = "held" | del(.launch_after,.launch_refusals)
          | .hold = ((.hold // {}) + {generated:true,learn:false,answer:"",until:"",until_epoch:0,default:"",
              reason:("Three launch refusals, " + $reason + ". Free resources and release this task.")})
        else .state = "todo" | .launch_after = ((now | floor) + (30 * .launch_refusals))
        end
    end' --arg tok "$3" --arg reason "$reason" >/dev/null || return 1
  _task_get "$1" "$2" | _ft_jq -r --arg why "$reason" '
    if .state=="held" then .hold.reason else
      "\(.id) kept its try, \($why). Next launch after \(.launch_after|todate)." end' >&2
}

_task_launch_error() {
  local plan="$1" tid="$2" tok="$3" log="$4" rc="$5" out="$6" t="$7" linked missing why
  why="$(grep -a -m 3 -E 'ERROR|refus|cannot|could not' "$log" 2>/dev/null)"
  missing="$(grep -aiEm1 'command not found|no such file or directory|supervisor not executable|executable not found' "$log" | cut -c1-240)"
  if [ "$rc" = 127 ] || [ -n "$missing" ]; then
    _task_dispatch_fail "$plan" "$tid" "missing program: ${missing:-command not found} (details: $log)" "$tok" false
    return
  fi
  if [ "$rc" != 0 ] && [ -z "$out" ]; then
    # Whoever started the task sees why the disk refused it, then the retry line.
    if _osrc_disk_refused_in "$log"; then echo "$why" >&2; why=""; fi
    _task_disk_unclaim "$plan" "$tid" "$tok" "$log" && return
    if _task_resource_refusal "$log" && linked="$(_task_find_job_by_ref "$plan" "$tid" "$t")" && [ -z "$linked" ]; then
      _task_refund_launch "$plan" "$tid" "$tok"
      return
    fi
  fi
  [ -z "$why" ] || echo "$why" >&2
  _task_dispatch_fail "$plan" "$tid" "the worker did not launch (details: $log)" "$tok"
}

_task_fixed_input() {
  case "$1" in *conversation*|*history*|*compaction*|*"after "*" turns"*) return 1 ;; esac
  printf '%s' "$1" | grep -Eq 'context_length_exceeded|(prompt|input|request)_too_(long|large)|(input|prompt|request|messages).{0,45}(too (long|large|many tokens)|exceed(s|ed)? .{0,25}(context|token|length)|longer than|does not fit)|maximum context length is .+tokens.+requested'
}

# Exclusions and review routing can change between retry selection and launch.
_task_context_choice() {
  case "$1" in *'"fixed_input"'*) ;; *) return 0 ;; esac
  printf '%s' "$1" | _ft_jq -e --arg m "$2" '.last_fail_class != "fixed_input" or (.model == $m and $m != "")' >/dev/null
}

# Use the same alias table, provider routing and consent checks as an explicit -m.
# Unknown sizes cannot prove an improvement. Only the stored fallback list is eligible.
_task_larger_model() {
  local t="$1" cur provider candidate row id lane size current="" needed
  [ -s "${OSRC_MODELS_JSON:-}" ] || return 1
  cur="$(printf '%s' "$t" | _ff_jq -r '.model // ""')"
  [ -n "$cur" ] || return 1
  provider="$(printf '%s' "$t" | _ff_jq -r '.provider // ""')"
  provider="${provider:-${PROVIDER:-devin}}"
  needed="$(printf '%s' "$2" | sed -nE 's/.*(requested |too long: |input[: ]+)([0-9]+) tokens.*/\2/p' | head -1)"
  while IFS= read -r candidate; do
    row="$(resolve_model_row "$candidate")"
    id="${row%%|*}"; id="${id:-$candidate}"
    size="$(_ff_jq -er --arg id "$id" --arg alias "$candidate" '
      [.data[] | select(.id==$id or .id==$alias) | .context_length | tonumber | select(.>0)] | unique
      | select(length==1) | .[0]' "$OSRC_MODELS_JSON" 2>/dev/null)" || size=""
    if [ -z "$current" ]; then
      [ -n "$size" ] || return 1
      current="$size"; continue
    fi
    [ "$size" -gt "$current" ] 2>/dev/null && [ "$size" -ge "${needed:-0}" ] || continue
    _ff_excluded "$candidate" && continue
    _ff_excluded "$id" && continue
    lane="${row#*|}"; lane="${lane%%|*}"
    [ -n "$lane" ] || lane="$(lane_from_name "$id" 2>/dev/null)" || lane=""
    lane="$(_effective_lane "$lane" "$provider" "$candidate" 1)" || continue
    _osrc_task_spend_own "$t" "$candidate" || _osrc_lane_spendable "$lane" "$id" || continue
    printf '%s' "$candidate"
    return 0
  done < <(printf '%s' "$t" | _ff_jq -r '.model, ((.fallback // [])[] | strings | select(length>0))')
  return 1
}
