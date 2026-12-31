# Keep planning metadata outside task prompts and the positional task-file format.
_plan_records_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
unset _plan_options

_task_search() {
  local repo
  # A plan made in one checkout is found from the others.
  repo="$(git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')"
  python3 -I "$_plan_records_dir/plan_search.py" "$(_plans_root)" "$repo" "$@"
}

_plan_records() {
  python3 -I "$_plan_records_dir/plan_records.py" "$1" "$(_plan_dir "$2")"
}

_plan_status_records() {
  local details base
  if [ "$json" = 1 ]; then
    base="$(_finding_plan_status)" || return 1
    details="$(_plan_records json "$plan" <<<"$view")" || details='{"usage":null}'
    _ft_jq --argjson d "$details" '. + $d' <<<"$base"
  else
    _finding_plan_status || return 1
    _plan_records status "$plan" <<<"$view" || echo "Usage: jobs unknown, cash unknown, weekly plan limit unknown"
  fi
}

# The task store takes the lock before this read and records running before releasing
# it. A claim without a job id already reserves the remaining balance.
_plan_cash_stop() {
  local path reason
  path="$(_plan_dir "$1")/plan.json"
  if ! _ft_jq -e 'type=="object" and (has("cash_cap")|not)' "$path" >/dev/null 2>&1; then
    reason="$(_plan_records gate "$1")" || reason="Plan held: cannot verify cash. Check plan status $1 and its receipts."
    [ -z "$reason" ] || printf '%s\n' "$reason"
  fi
  return 0
}

_plan_can_claim() {
  local reason
  reason="$(_plan_cash_stop "$1")" || return 1
  [ -z "$reason" ] || { printf '%s\n' "$reason" >&2; return 1; }
}

# Existing plans keep their cap across runs. Apply explicit changes only after
# the normal start parser has accepted all rows and checked reused task specs.
_plan_save_options() {
  local path data rc=0
  [ -n "${_plan_options:-}" ] || return 0
  path="$(_plan_dir "$1")/plan.json"
  _plan_lock "$1" || return 1
  if ! _ft_jq -e --argjson opts "$_plan_options" '
      ($opts.covers == null) or all((.covers // {}) | to_entries[];
        . as $prior | ($opts.covers[$prior.key] // [] | sort) == ($prior.value | sort))' "$path" >/dev/null; then
    _plan_unlock "$1"
    echo "plan start: saved item assignments changed. Keep earlier assignments and append new rows, or start a new plan." >&2
    return 1
  elif ! _ft_jq -e --argjson opts "$_plan_options" '(. + $opts) == .' "$path" >/dev/null; then
    data="$(_ft_jq -ce --argjson opts "$_plan_options" '. + $opts' "$path")" &&
      _factory_write_json "$path" "$data" || rc=1
  fi
  _plan_unlock "$1"
  [ "$rc" = 0 ] || { echo "Could not save plan settings for $1. No workers started." >&2; return 1; }
}

_plan_brief_items() {
  [[ "$pj" == *'"covers"'* ]] || return 0
  _ft_jq -r --arg key "$title" '(.covers[$key] // []) | select(length > 0)
    | "Assigned items:\n" + (map("- " + .) | join("\n")) + "\n"' <<<"$pj" |
    _factory_trim 4096 "in $(_plan_dir "$plan")/plan.json"
}

_plan_start_checked() {
  # main consumes --cash-cap globally. Never pass the plan flag to a job supervisor.
  local cap="${OSRC_CASH_CAP:-}" _plan_options="" file="" plan="" index=0 input parsed parallel=""
  local -x OSRC_CASH_CAP=""
  local -a args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cash-cap|--cash-cap=*)
        if [ "$1" = --cash-cap ]; then _factory_optval "$1" "$#" || return 1; shift; cap="$1"
        else cap="${1#*=}"; fi
        _osrc_cashcap_num_ok "$cap" || die "plan start: --cash-cap needs a positive amount"
        shift; continue ;;
      --goal|--max-parallel)
        _factory_optval "$1" "$#" || return 1
        [ "$1" != --max-parallel ] || parallel="$2"
        args+=("$1"); shift ;;
      -h|--help) _osrc_fs_usage; echo '  Optional: items: a, b or items: @file, then covers=a,b per row. --cash-cap N limits plan launches.'; return 0 ;;
      -?*) ;;
      *) if [ -z "$plan" ]; then plan="$1"
         elif [ -z "$file" ]; then file="$1"; index=${#args[@]}; fi ;;
    esac
    args+=("$1"); shift
  done
  if [ -n "$cap" ]; then
    _osrc_cashcap_num_ok "$cap" || die "plan start: --cash-cap needs a positive amount"
    _plan_options="$(_ft_jq -cn --arg cap "$cap" '{cash_cap:$cap}')" || return 1
  elif _plan_name_ok "$plan" && [ -f "$(_plan_dir "$plan")/plan.json" ]; then
    cap="$(_ft_jq -r '.cash_cap // empty' "$(_plan_dir "$plan")/plan.json")" || return 1
  fi
  if [ -n "$cap" ]; then
    [ -z "$parallel" ] || _osrc_fp_max_parallel "$parallel" >/dev/null || return 1
    echo "Plan cash cap \$$cap. One worker at a time until its cash is known."
    args+=(--max-parallel 1)
  fi
  if [ "$file" = - ]; then input="$(cat)" || return 1
  elif [ -f "$file" ] && grep -q '^[[:space:]]*items:' "$file"; then input="$(cat < "$file")" || return 1
  else cmd_plan_start ${args[@]+"${args[@]}"}; return $?; fi
  if grep -q '^[[:space:]]*items:' <<<"$input"; then
    parsed="$(python3 -I "$_plan_records_dir/plan_items.py" "$file" <<<"$input")" || return 1
    _plan_options="$(_ft_jq -c --argjson items "${parsed%%$'\n'*}" '. + $items' <<<"${_plan_options:-null}")" || return 1
    input="${parsed#*$'\n'}"
  fi
  args[$index]=-
  cmd_plan_start "${args[@]}" <<<"$input"
}
