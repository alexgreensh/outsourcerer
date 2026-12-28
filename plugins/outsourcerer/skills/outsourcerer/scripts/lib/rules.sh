# Answer provenance and local review guard commands. Sourced by the CLI and task store.
_RULES_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rules.py"
_rules() { python3 -I "$_RULES_PY" "$OSRC_HOME" "$@"; }

_rules_terminal() {
  [ -t 0 ] && [ -t 2 ] && [ -z "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CI:-}" ]
}

_rules_confirm() {
  local typed=""
  _rules_terminal || { echo "This needs a person in a local terminal." >&2; return 1; }
  printf 'Type %s to confirm: ' "$1" >&2
  IFS= read -r typed && [ "$typed" = "$1" ] || { echo "Canceled." >&2; return 1; }
}

_rules_undo() {
  local plan="$1" tid="$2" receipt="$3" current rid
  _plan_name_ok "$plan" && _task_id_ok "$tid" && [ -n "$receipt" ] || return 1
  current="$(_task_get "$plan" "$tid")" || return 1
  rid="$(printf '%s' "$current" | _ft_jq -er --arg r "$receipt" '
    select(.state=="todo" and .hold.receipt==$r and .hold.applied_at_attempt==.attempts) | .hold.rule_id // empty')" ||
    { echo "Cannot undo. The task moved on or the receipt no longer matches." >&2; return 1; }
  _rules undo "$rid" || return 1
  FACTORY_EVENT_NOTE="undid rule $rid ($receipt)" _task_update "$plan" "$tid" '
    if .state!="todo" or .hold.receipt!=$r or .hold.applied_at_attempt!=.attempts then error("task moved")
    else .state = "held" | .hold.answer="" | .hold.until_epoch=0 | .hold.default="" | .hold.until=""
      | del(.hold.applied_at_attempt) end' --arg r "$receipt" ||
    { echo "Rule paused, but the task moved on. Check task show." >&2; return 1; }
  printf '%s/%s is held again. Its deadline default is off.\n' "$plan" "$tid"
}

cmd_rules() {
  local action="${1:-list}" rid="${2:-}"
  case "$action" in
    list|ls) _rules list ;;
    literal)
      [ "$#" = 3 ] || { echo "usage: outsourcerer rules literal ID TEXT" >&2; return 2; }
      _rules literal "$rid" "$3" ;;
    accept|delete|enforce|observe|pause)
      [ "$#" = 2 ] || { echo "usage: outsourcerer rules $action ID" >&2; return 2; }
      _rules "$action" "$rid" ;;
    undo)
      [ "$#" = 4 ] || { echo "usage: outsourcerer rules undo PLAN TASK RECEIPT" >&2; return 2; }
      _rules_terminal || { echo "Undo needs a person in a local terminal." >&2; return 1; }
      _rules_undo "$2" "$3" "$4" ;;
    *) echo "usage: outsourcerer rules list | accept|pause|delete|enforce|observe ID | literal ID TEXT | undo PLAN TASK RECEIPT" >&2
       case "$action" in -h|--help|help) return 0 ;; *) return 2 ;; esac ;;
  esac
}

# Uses the old/new task and state locals of _task_update_locked.
_rules_prepare() {
  case "$from:$to" in
    held:*|*:held|failed:todo|canceled:todo|failed:done|failed:verifying)
      new="$(_rules_transition "$cur" "$new")" || return 1
      if [ "$to" = held ]; then
        receipt="$(_rules_receipt "$new")"
        if [ -n "$receipt" ]; then to=todo; FACTORY_EVENT_NOTE="$receipt"; fi
      fi ;;
  esac
  return 0
}

_rules_transition() {
  printf '%s\n%s\n' "$1" "$2" | _ft_jq -cs '.' | _rules transition
}

_rules_record_receipt() {
  local note
  note="$(_rules_receipt "$3")" || return 1
  if [ -n "$note" ]; then
    _task_event "$1" "$2" rule "$note" || echo "Rule receipt saved only in the task." >&2
    printf '%s\n' "$note" >&2
  fi
}

_rules_receipt() {
  printf '%s' "$1" | _ft_jq -r '
    select(.hold.receipt) | "Rule \(.hold.rule_id) answered \(.plan)/\(.id) with \(.hold.answer|@json). Undo before work starts: outsourcerer rules undo \(.plan) \(.id) \(.hold.receipt)"'
}

_task_cli_release() {
  _task_cli_args "$@"; set -- ${_TASK_ARGV[@]+"${_TASK_ARGV[@]}"}
  local tid="" answer="" mkdone=false by="" hold
  while [ $# -gt 0 ]; do
    case "$1" in
      --answer) _factory_optval "$1" $#; answer="$2"; shift 2 ;;
      --by) _factory_optval "$1" $#; by="$2"; shift 2 ;;
      --done) mkdone=true; shift ;;
      -*) die "task release: unknown option '$1'" ;;
      *) tid="$1"; shift ;;
    esac
  done
  _task_id_ok "$tid" || die "task release needs a task id"
  [ -n "${answer//[[:space:]]/}" ] || die "task release needs --answer \"<your decision>\"."
  hold="$(_task_get "$_TASK_PLAN" "$tid" | _ft_jq -ce 'select(.state=="held") | .hold')" || die "$tid is not held."
  if [ -z "$by" ]; then if _rules_terminal; then by=person; else by=agent; fi; fi
  case "$by" in
    person)
      printf 'Answer %s/%s %s with %s\n' "$_TASK_PLAN" "$tid" "$(printf '%s' "$hold" | _ft_jq -ac '.reason')" \
        "$(printf '%s' "$answer" | _ft_jq -aRs '.')" >&2
      _rules_confirm "$tid" || return 1 ;;
    agent) ;;
    *) die "task release: --by must be person or agent. Only the scheduler can use a default." ;;
  esac
  FACTORY_EVENT_NOTE="$by answered: $answer" _task_update "$_TASK_PLAN" "$tid" '
    if .state!="held" or .hold!=$h then error("hold changed")
    else .hold.answer=$a | .hold.answered_by=$by | .hold.defaulted=false | .hold.until_epoch=0
      | if $done then .state = "done" | .result=$a else .state = "todo" end end' \
    --arg a "$answer" --argjson h "$hold" --arg by "$by" --argjson done "$mkdone" || return 1
  if [ "$mkdone" = true ]; then echo "$tid is done with the $by answer."
  else echo "$tid released with the $by answer. It goes back in line to run."; fi
}
