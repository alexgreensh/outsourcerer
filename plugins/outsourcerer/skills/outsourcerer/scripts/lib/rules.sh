# Answer provenance and local review guard commands. Sourced by the CLI and task store.
_RULES_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rules.py"
. "${_RULES_PY%/*}/rules-relay.sh"
_rules() { python3 -I "$_RULES_PY" "$OSRC_HOME" "$@"; }

# Older tasks cached guesses here. Clear them on read so existing deadlines wake up too.
_RULES_READ='def explicit_risk:
  if .hold.person_only and ((.hold.risk // "") as $r | $r=="" or $r=="safe" or $r=="reversible")
  then .hold.person_only = false else . end;'

_rules_unmanaged() (
  local _OL_SELF="" _OL_SELF_KIND="" OSRC_JOBS="$OSRC_HOME/jobs"
  # Reuse the checked process tree for both tmux panes and job PIDs.
  local chain="$1"
  [ -n "$chain" ] || return 1
  _osrc_lane_ancestors() { printf '%s\n' "$chain"; }
  [ -z "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${OSRC_LANE:-}${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CI:-}${CLAUDE_CODE_SESSION_ID:-}" ] &&
    declare -F _osrc_proof_in_lane >/dev/null && ! _osrc_proof_in_lane &&
    declare -F _osrc_lane_self >/dev/null && ! _osrc_lane_self && [ -z "$_OL_SELF_KIND" ]
)

_rules_terminal() {
  local chain
  [ -t 0 ] && [ -t 2 ] && chain="$(_rules terminal-ancestors)" && _rules_unmanaged "$chain"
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
    fix)
      [ "$#" = 3 ] || { echo "Use rules fix ID COMMIT CHECK (guard or test file)." >&2; return 2; }
      _rules fix "$@"; return ;;
    list|ls)
      if [ "$#" = 1 ] && [ "$1" = --risk-report ]; then _rules risk-report; return; fi
      [ "$#" = 0 ] || { [ "$#" = 1 ] && [ "$1" = --json ]; } || { _rules_help >&2; return 2; }
      local rows
      rows="$(_rules list)" || return $?
      [ -n "$rows" ] || echo 'No rules to review. Try outsourcerer rules decide --help.' >&2
      if [ "$#" = 1 ]; then printf '%s' "$rows" | jq -Rs 'split("\n")'
      elif [ -n "$rows" ]; then printf '%s\n' "$rows"; fi
      return ;;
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
  else printf '%s' "$1" | _rules hints "${3:-hold}" "$2" || printf '{"unavailable":["Decisions are unavailable."]}'; fi
}

# Send the view and its private display lines through stdin, even for a large plan.
_rules_view() {
  printf '%s\n' "$1"
  _rules_hints "$1" "$2" view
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
    held:*|*:held|failed:*|canceled:*)
      new="$(_rules_transition "$cur" "$new" "$1")" || return 1
      if [ "$to" = held ]; then
        receipt="$(_rules_receipt "$new")"
        if [ -n "$receipt" ]; then to=todo; FACTORY_EVENT_NOTE="$receipt"; fi
      fi ;;
  esac
  return 0
}

_rules_transition() {
  # Keep the terminal available for the independent person check under the lock.
  _rules transition "${3:-}" 3<<<"[$1,$2]"
}

_rules_hold() {
  local intent="$1"; shift
  _task_cli_args "$@"; set -- ${_TASK_ARGV[@]+"${_TASK_ARGV[@]}"}
  local tid="" reason="" until="" def="" risk="" dl="" ue=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) _factory_optval "$1" $#; reason="$2"; shift 2 ;;
      --until) _factory_optval "$1" $#; until="$2"; shift 2 ;;
      --default) _factory_optval "$1" $#; def="$2"; shift 2 ;;
      --risk) _factory_optval "$1" $#; risk="$2"; shift 2 ;;
      -*) die "task hold: unknown option '$1'" ;;
      *) tid="$1"; shift ;;
    esac
  done
  [ "$intent" = initial ] || _task_id_ok "$tid" || die "task hold needs a task id."
  [ -n "$reason" ] || die "task hold needs --reason \"<the question for the captain>\"."
  case "$risk" in ''|reversible|safe|irreversible|paid|publish|money|delete|access|public) ;;
    *) die "task hold: --risk must be reversible, irreversible, paid, money, delete, access, publish or public." ;; esac
  if [ -n "$until" ]; then
    if dl="$(_task_deadline "$until")"; then ue="${dl%% *}"; until="${dl#* }"
    elif [ -n "$def" ]; then die "task hold: --until '$until' is not a time. Use +30m, +2h, +1d, or an ISO time like 2026-10-24T09:00Z."
    fi
  fi
  if [ -n "$def" ] && [ "$ue" -eq 0 ]; then
    die "task hold: --default needs --until, so the captain knows when the default kicks in (e.g. --until +2h)."
  fi
  local fields
  fields="$(_ft_jq -cn --arg r "$reason" --arg u "$until" --argjson ue "$ue" --arg d "$def" --arg k "$risk" \
    '{reason:$r, until:$u, until_epoch:$ue, default:$d, answer:"", risk:$k, learn:true}')" || return 1
  if [ "$intent" = initial ]; then printf '%s\n' "$fields"; return 0; fi
  FACTORY_EVENT_NOTE="$reason" _task_update "$_TASK_PLAN" "$tid" \
    'if (.state == "todo" or .state == "failed" or .state == "verifying" or .state == "held") | not
       then error("bad state") else .state = "held" | .hold = $fields end' --argjson fields "$fields" \
    || die "$tid can be held only while it waits, is being checked, or has failed. If it is running, cancel it first."
  local saved; saved="$(_task_get "$_TASK_PLAN" "$tid")" || return 1
  [ "$(printf '%s' "$saved" | _ft_jq -r .state)" = held ] || return 0
  if printf '%s' "$saved" | _ft_jq -e '.hold.person_only' >/dev/null; then risk="person only"; fi
  printf '%s\n' "$tid is held for a decision ($reason).$(_rules_hints "$saved" "$_TASK_PLAN" | _ft_jq -r '.[][] | " " + .') Answer with: outsourcerer task release $tid --plan $_TASK_PLAN --answer \"...\""
  if [ -n "$def" ]; then
    case "$risk" in
      ''|reversible|safe) echo "With no answer by $until, plan run goes ahead with the default: $def" ;;
      *) echo "NOTE: risk=$risk. The plan run NEVER applies the default by itself; only your answer releases it." ;;
    esac
  fi
  return 0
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
  FACTORY_EVENT_NOTE="$who answered: $answer" _task_update "$plan" "$tid" "@release-$by" '
    if .state!="held" or .hold!=$h then error("hold changed")
    else .hold += $relay | .hold.answer=$a | .hold.answered_by=$by | .hold.defaulted=false | .hold.until_epoch=0
      | if $done then .state = "done" | .result=$a else .state = "todo" end end' \
    --arg a "$answer" --argjson h "$hold" --arg by "$by" --argjson done "$mkdone" --argjson relay "$relay" || return 1
  if [ "$mkdone" = true ]; then echo "$tid is done with the $who answer."
  else echo "$tid released with the $who answer. It goes back in line to run."; fi
}
