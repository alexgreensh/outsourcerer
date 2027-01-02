# shellcheck shell=bash
_declared_paths() {
  python3 -I "${_OSRC_FACTORY_DIR:-$(dirname "${BASH_SOURCE[0]}")/..}/lib/declared_files.py" --paths "$1"
}

_factory_declared_files() {
  local script="${_OSRC_FACTORY_DIR:-$(dirname "${BASH_SOURCE[0]}")/..}/lib/declared_files.py"
  local name="${2##*/}" result="" status rc=0 target="${4:-}"
  _FG_SCOPE=null; _FG_SCOPE_NOTE=""; _FG_BLOCKED=false
  _plan_lock "$name" || { _FG_REASON="Plan busy. Retry after the current change finishes"; return 1; }
  if [ -z "$target" ] && [ -f "$2/plan.json" ]; then
    target="$(_fl_jq -r '(.base_ref | select(. != "")) // .base_branch // ""' "$2/plan.json")" || rc=1
  fi
  if [ "$rc" = 0 ]; then
    result="$(python3 -I "$script" "$1" "${target:-$_FG_BASE}" "$_FG_HEAD" "$2" "$3" 2>&1)" || rc=1
  fi
  _plan_unlock "$name"
  if [ "$rc" != 0 ] || ! status="$(_fl_jq -er '.status | strings' <<<"$result")" ||
     ! _FG_SCOPE_NOTE="$(_fl_jq -er '.note | strings' <<<"$result")"; then
    _FG_SCOPE_NOTE=""
    _FG_REASON="Could not check declared files. Check the target and repair the plan or task records, then retry. ${result:-}"
    return 1
  fi
  _FG_SCOPE="$result"
  if [ "$status" = blocked ]; then
    _FG_BLOCKED=true
    _FG_REASON="$_FG_SCOPE_NOTE. Move outside changes off this branch or finish conflicting tasks, then retry"
    return 1
  fi
  return 0
}

# Successful checks show the note separately. Retries keep only the failure reason.
_scope_done_line() {
  local reason="$_FDC_REASON"
  if [ "$_FDC_RC" = 0 ] && [ "${_FDC_SUMMARY_ONLY:-0}" != 1 ]; then
    reason="${_FG_SCOPE_NOTE:+$_FG_SCOPE_NOTE. }$reason"
  fi
  if [ "$_FDC_RC" = 0 ]; then printf '%s done: %s' "$1" "$reason"; else printf '%s not done: %s' "$1" "$reason"; fi | _scope_line
}

# Only scheduler calls opt into exit 78. Public checks and land still fail with 1.
_scope_land_failure() {
  printf 'ERROR: land: %s' "$1" | _scope_line >&2
  if [ "$_FG_BLOCKED" = true ] && [ "${_scope_flow:-}" = 1 ]; then exit 78; fi
  exit 1
}

_scope_clean='gsub("[\u0000-\u001f\u007f-\u009f]"; " ")'
_scope_text() { _osrc_jq_text -Rr "$_scope_clean"; }
_scope_line() { _osrc_jq_text -Rrs "$_scope_clean"; }

# The caller owns out and _scope_block for this transition only, through the wake.
_scope_flow_summary() {
  _scope_block=false
  [ "$rc" != 78 ] || _scope_block=true
  out="$("_scope_$1_summary" "$out" "$rc")"
}

_scope_wake() {
  _wake_append "$(_osrc_jq_text -cn --arg id "$1" --arg kind "$2" --arg p "$3" --arg t "$4" \
    --arg s "$5" --arg st "$6" --argjson blocked "${_scope_block:-false}" '
    ($s | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")) as $line
    | {event_id:$id,kind:$kind,state:"blocked",plan:$p,task:$t}
    + (if $st != "" then {task_state:$st} else {} end)
    + (if $blocked then {scope_blocked:true,task_summary:$line}
       elif $st != "" then {task_summary:$line[:200]} else {task_summary:$line} end)')" >/dev/null 2>&1 || true
}

_scope_land_summary() {
  if [ "${2:-}" = 78 ]; then printf '%s' "$1" | _scope_line
  else printf '%s' "$1" | tail -3 | _scope_line | sed 's/^ERROR: //' | cut -c1-600; fi
}

_scope_check_summary() {
  if [ "${2:-}" = 78 ]; then printf '%s' "$1" | _scope_line
  else printf '%s' "$1" | _scope_line | sed 's/  */ /g; s/ $//' | cut -c1-200; fi
}

# Both ordinary updates and interrupted review transactions write through this point.
_scope_result_filter='
  if .result != $__old then
    if $__blocked then .scope_result=true else del(.scope_result) end
  else . end'
_scope_task_json() {
  _ft_jq -ce 'if (.evidence // "") == "" then del(.scope_note) else . end'
}

_scope_retry_result() {
  _ft_jq -r --arg file "$1" '
    (.result // "" | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")) as $text
    | if .scope_result == true or ($text|length) <= 2000 then $text
      else $text[:2000] + "\n[... trimmed; the full text is in \($file) (field result)]" end'
}

# Branch delivery has no scratch merge. Run its single comparison after the
# worker check, keeping the reentrant plan lock until the receipt is written.
_land_branch_gate() {
  _plan_lock "$plan" || die "land: plan busy. Retry after the current change finishes"
  trap '_plan_unlock "$plan"' EXIT
  _choice_gate "$plan" "$tid" "$jid" || exit 1
  _land_assert_current "$plan" "$tid" "$force" "$_FG_HEAD"
  if ! _factory_declared_files "$wt" "$pd" "$tid" "$_LAND_SCOPE_TARGET"; then
    _FDC_RC=1; _FDC_REASON="$_FG_REASON"
  fi
}

# Recheck the pinned head immediately before delivery.
_land_scope_current() {
  local prior="$_FG_SCOPE"
  _land_assert_current "$plan" "$tid" "$force" "$head"
  if ! _factory_declared_files "$wt" "$pd" "$tid" "$before"; then
    _FDC_RC=1; _FDC_REASON="$_FG_REASON"
  fi
  if [ "$dry" != 1 ] && [ "$prior" != "$_FG_SCOPE" ]; then
    _factory_done_record "$plan" "$tid" || die "land: $_FDC_REASON"
  fi
  [ "$_FDC_RC" = 0 ] || _scope_land_failure "$_FDC_REASON"
}

_land_job_task() {
  local ref
  ref="$(cat "$OSRC_JOBS/$target/task_ref")" && _plan_name_ok "${ref%/*}" && _task_id_ok "${ref##*/}" &&
    [ "$ref" = "${ref%/*}/${ref##*/}" ] || die "land: repair task_ref for $target or land by task ID"
  [ -z "$plan_arg" ] || [ "$plan_arg" = "${ref%/*}" ] || die "land: use --plan ${ref%/*} for $target"
  linked_job="$target"; plan_arg="${ref%/*}"; target="${ref##*/}"; mode=task
}

# Serialize the evidence replacement and its summary against retries and other checks.
_scope_save_evidence() {
  local plan="$1" tid="$2" rc=0 prior=""
  if _plan_lock "$plan"; then
    if ! _task_get "$plan" "$tid" | _fl_jq -e --arg j "$_FDC_JOB" '(.job // "") == $j' >/dev/null; then
      _plan_unlock "$plan"
      _FDC_RC=1; _FDC_REASON="Task changed during verification. Retry the current attempt"
      return 1
    fi
    if [ -f "$3" ] && [ ! -L "$3" ]; then prior="$(cat "$3")" || rc=1; fi
    if [ "$rc" != 0 ] || ! _fl_write_json "$3" "$4"; then
      rc=1
    elif ! _task_update "$plan" "$tid" '.evidence=$e | del(.scope_note)
         | if $h != "" then .head_sha=$h else . end
         | if $s != "" then .scope_note=$s else . end' \
         --arg e "$3" --arg h "${_FG_HEAD:-}" --arg s "${_FG_SCOPE_NOTE:-}"; then
      rc=1
      [ -z "$prior" ] || _fl_write_json "$3" "$prior" || echo "Could not restore $3. Run the check again." >&2
    fi
    _plan_unlock "$plan"
  else rc=1; fi
  if [ "$rc" != 0 ]; then
    _FDC_RC=1; _FDC_REASON="Could not save evidence to $3. Check permissions and retry"
    return 1
  fi
}
