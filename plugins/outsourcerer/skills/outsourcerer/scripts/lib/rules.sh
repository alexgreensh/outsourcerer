# Answer provenance and local review guard commands. Sourced by the CLI and task store.
_RULES_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rules.py"
. "${_RULES_PY%/*}/rules-relay.sh"
_rules() { python3 -I "$_RULES_PY" "$OSRC_HOME" "$@"; }

# Older tasks cached guesses here. Clear them on read so existing deadlines wake up too.
_RULES_READ='def explicit_risk:
  if .hold.person_only and ((.hold.risk // "") as $r | $r=="" or $r=="safe" or $r=="reversible")
  then .hold.person_only = false else . end;'

_rules_terminal() {
  [ -t 0 ] && [ -t 2 ] && [ -z "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${OSRC_LANE:-}${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CI:-}" ]
}

_rules_confirm() {
  local typed=""
  _rules_terminal || { echo "This needs a person in a local terminal." >&2; return 1; }
  printf 'Type %s to confirm: ' "$1" >&2
  IFS= read -r typed && [ "$typed" = "$1" ] || { echo "Canceled." >&2; return 1; }
}

_rules_undo() {
  local plan="$1" tid="$2" receipt="$3" relay="$4" current rid
  _plan_name_ok "$plan" && _task_id_ok "$tid" && [ -n "$receipt" ] || return 1
  current="$(_task_get "$plan" "$tid")" || return 1
  rid="$(printf '%s' "$current" | _ft_jq -er --arg r "$receipt" '
    select(.state=="todo" and .hold.receipt==$r and .hold.applied_at_attempt==.attempts) | .hold.rule_id // empty')" ||
    { echo "Cannot undo. The task moved on or the receipt no longer matches." >&2; return 1; }
  _rules undo "$rid" "" "$relay" || return 1
  FACTORY_EVENT_NOTE="undid rule $rid ($receipt)" _task_update "$plan" "$tid" '
    if .state!="todo" or .hold.receipt!=$r or .hold.applied_at_attempt!=.attempts then error("task moved")
    else .state = "held" | .hold.answer="" | .hold.until_epoch=0 | .hold.default="" | .hold.until=""
      | del(.hold.applied_at_attempt)
      | if $relay.relayed_by then .hold.undo_receipt=$relay else . end end' --arg r "$receipt" --argjson relay "$relay" ||
    { echo "Rule paused, but the task moved on. Check task show." >&2; return 1; }
  printf '%s/%s is held again. Its deadline default is off.\n' "$plan" "$tid"
}

_rules_history() {
  local action="$1" text="${2:-}" value="${4:-}" relay='{}' plan
  case "$action:$#:${3:-}" in
    find:2:|find:3:--json) value="${3:-}" ;;
    decide:4:--said)
      _rules_scan "$text" || return 1
      if _rules_terminal; then _rules_scan "$value" || return 1
      else relay="$(_rules_relay "$value")" || return $?; fi ;;
    forget:2:) ;;
    forget:4:--said) relay="$(_rules_relay "$value")" || return $? ;;
    *) _rules_help >&2; return 2 ;;
  esac
  [ -n "${text//[[:space:]]/}" ] || { _rules_help >&2; return 2; }
  plan="$(_plan_resolve)" || return 1
  _rules "$action" "$plan" "$text" "$value" "$relay"
}

cmd_rules() {
  local action="${1:-list}" rid="${2:-}" literal="" tid="" receipt="" relay='{}'
  shift || true
  case "$action" in
    -h|--help|help) _rules_help; return 0 ;;
    decide|find|forget) _rules_history "$action" "$@"; return ;;
    list|ls) [ "$#" = 0 ] || { _rules_help >&2; return 2; }; _rules list; return ;;
    literal) literal="${2:-}"; shift 2 || { _rules_help >&2; return 2; } ;;
    accept|delete|enforce|observe|pause) shift || { _rules_help >&2; return 2; } ;;
    undo) tid="${2:-}"; receipt="${3:-}"; shift 3 || { _rules_help >&2; return 2; } ;;
    *) _rules_help >&2; return 2 ;;
  esac
  if [ "${1:-}" = --said ] && [ "$#" -le 2 ]; then
    relay="$(_rules_relay "${2:-}")" || return $?
  elif [ "$#" -ne 0 ]; then
    _rules_help >&2; return 2
  fi
  if [ "$action" = undo ]; then
    [ "$relay" != '{}' ] || _rules_terminal || { echo "Undo needs a person in a local terminal." >&2; return 1; }
    _rules_undo "$rid" "$tid" "$receipt" "$relay"
  else
    _rules "$action" "$rid" "$literal" "$relay"
  fi
}

_rules_learn() {
  local fields
  fields="$(printf '%s' "$1" | _ft_jq -r '[.title, .hold.reason, .hold.answer, .hold.said,
    .hold.options, .hold.choices, .options, .choices] | .. | strings')" || return 1
  _rules_scan "$fields" || return 1
  printf '%s' "$1" | _rules learn
}

_rules_hints() {
  if [ ! -e "$OSRC_HOME/rules.sqlite" ]; then printf '{}'
  else printf '%s' "$1" | _rules hints view "$2" || printf '{"unavailable":["Decisions are unavailable."]}'; fi
}

# Send the view and its private display lines through stdin, even for a large plan.
_rules_view() {
  printf '%s\n' "$1"
  _rules_hints "$1" "$2"
}

# Resolve the lead held task at delivery, keeping private history out of replay logs.
_rules_event() {
  local plan="${1#plan.}" tid task
  _plan_name_ok "$plan" || return 0
  case "$2" in *" task release "*" --plan $plan --answer '<your answer>'") ;; *) return 0 ;; esac
  tid="${2##* task release }"; tid="${tid%% *}"
  _task_id_ok "$tid" || return 0
  task="$(_task_get "$plan" "$tid" 2>/dev/null)" || return 0
  printf '%s' "$task" | _rules hints event "$plan" "$3" || printf ' | Decisions are unavailable.'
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
  local note details
  note="$(_rules_receipt "$3")" || return 1
  if [ -n "$note" ]; then
    details="$(printf '%s' "$3" | _ft_jq -c '.hold | if .rule_receipt then {rule_receipt} else null end')" || return 1
    _task_event_full "$1" "$2" rule "" "" "$note" "$details" || echo "Rule receipt saved only in the task." >&2
    printf '%s\n' "$note" >&2
  fi
}

_rules_receipt() {
  printf '%s' "$1" | _ft_jq -r '
    select(.hold.receipt) | "Rule \(.hold.rule_id) answered \(.plan)/\(.id) with \(.hold.answer|@json). "
    + (if .hold.rule_receipt then "Acceptance relayed by \(.hold.rule_receipt.relayed_by): \(.hold.rule_receipt.said|@json). " else "" end)
    + "Undo before work starts: outsourcerer rules undo \(.plan) \(.id) \(.hold.receipt)"'
}

_task_cli_release() {
  local tid="" answer="" mkdone=false by="" hold plan="" relay='{}' who
  while [ $# -gt 0 ]; do
    case "$1" in
      --plan) _factory_optval "$1" $#; [ -n "$2" ] || die "--plan needs a plan name"; plan="$2"; shift 2 ;;
      --plan=*) plan="${1#--plan=}"; shift ;;
      --said)
        [ "$relay" = '{}' ] || die "Pass --said once."
        relay="$(_rules_relay "${2:-}")" || return $?
        shift 2 ;;
      --answer) _factory_optval "$1" $#; answer="$2"; shift 2 ;;
      --by) _factory_optval "$1" $#; by="$2"; shift 2 ;;
      --done) mkdone=true; shift ;;
      -*) die "task release: unknown option '$1'" ;;
      *) [ -z "$tid" ] || die "task release needs one task id"; tid="$1"; shift ;;
    esac
  done
  _task_id_ok "$tid" || die "task release needs a task id"
  [ -n "${answer//[[:space:]]/}" ] || die "task release needs --answer \"<your decision>\"."
  plan="$(_plan_resolve "$plan")" || return 1
  hold="$(_task_get "$plan" "$tid" | _ft_jq -ce 'select(.state=="held") | .hold')" || die "$tid is not held."
  [ "$relay" = '{}' ] || [ "$by" = person ] || die "--said requires --by person."
  if [ -z "$by" ]; then if _rules_terminal; then by=person; else by=agent; fi; fi
  who="$by"
  case "$by" in
    person)
      _rules_scan "$answer" || return 1
      if [ "$relay" != '{}' ]; then
        who="person (relayed by $(printf '%s' "$relay" | _ft_jq -r .relayed_by))"
      else
        printf 'Answer %s/%s %s with %s\n' "$plan" "$tid" "$(printf '%s' "$hold" | _ft_jq -ac '.reason')" \
          "$(printf '%s' "$answer" | _ft_jq -aRs '.')" >&2
        _rules_confirm "$tid" || return 1
      fi ;;
    agent) ;;
    *) die "task release: --by must be person or agent. Only the scheduler can use a default." ;;
  esac
  FACTORY_EVENT_NOTE="$who answered: $answer" _task_update "$plan" "$tid" '
    if .state!="held" or .hold!=$h then error("hold changed")
    else .hold += $relay | .hold.answer=$a | .hold.answered_by=$by | .hold.defaulted=false | .hold.until_epoch=0
      | if $done then .state = "done" | .result=$a else .state = "todo" end end' \
    --arg a "$answer" --argjson h "$hold" --arg by "$by" --argjson done "$mkdone" --argjson relay "$relay" || return 1
  if [ "$mkdone" = true ]; then echo "$tid is done with the $who answer."
  else echo "$tid released with the $who answer. It goes back in line to run."; fi
}
