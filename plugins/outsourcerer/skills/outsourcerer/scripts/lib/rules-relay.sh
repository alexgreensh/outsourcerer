# The lane registry identifies the speaker's relay. It cannot verify what the person said.
_RULES_SHOW='def show_relay:
  def via($action): "  \($action) relayed by \(.relayed_by): \(.said|@json)";
  if .relayed_by then via("answer")
  elif .rule_receipt then .rule_receipt | via("rule acceptance")
  elif .undo_receipt then .undo_receipt | via("undo")
  else empty end;'

# Check the whole reply before the relay clips it. Never honor a cloud override here.
# _rules_scan <text> -> 0 when it holds no secret and names none. A value beside a name cannot be told
# from ordinary words, so the name alone is enough to refuse. Callers point to the full review instead.
_rules_scan() {
  (
    local OSRC_SECRET_ALLOW_VALUE=0 OSRC_SECRET_HIT_COUNT=0
    declare -F _secret_scan_text >/dev/null || . "${_RULES_PY%/*}/cloudgate.sh" || exit 1
    die() { exit 1; }
    _secret_scan_text "$1" && [ "$OSRC_SECRET_HIT_COUNT" = 0 ]
  ) || { echo "Possible secret. Decision not saved." >&2; return 1; }
}

_rules_relay_help() {
  cat <<'EOF'
Registered orchestrators can relay a chat reply with --said "exact words".
Pass only words the user really wrote about this question.
Silence, or an earlier answer to something else, is not an answer.
EOF
}

# CLAUDE_CODE_CHILD_SESSION proves nothing here: Claude Code sets it in every shell, the orchestrator's included.
_rules_relay_session() {
  local _OL_SELF="" _OL_SELF_KIND=""
  if [ -n "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${CI:-}" ] ||
      ! declare -F _osrc_proof_in_lane >/dev/null || _osrc_proof_in_lane ||
      ! declare -F _osrc_lane_self >/dev/null || ! _osrc_lane_self ||
      [ "$_OL_SELF_KIND" != orchestrator ] || [ -z "$_OL_SELF" ]; then
    echo "Only a registered orchestrator outside a lane, job or CI can relay --said." >&2
    return 1
  fi
  printf '%s' "$_OL_SELF"
}

_rules_relay() {
  local session quote
  _rules_scan "${1:-}" || return 1
  quote="$(printf '%s' "${1:-}" | _ft_jq -Rsec '.[0:500] | select(test("\\S"))')" || {
    echo "--said needs the user's exact words about this question." >&2
    return 2
  }
  session="$(_rules_relay_session)" || return 1
  _ft_jq -cn --arg session "$session" --argjson words "$quote" --arg full "$1" \
    '{answered_by:"person",relayed_by:$session,said:$words}
      + (if ($full|length)>500 then {said_truncated:true} else {} end)'
}

_rules_help() {
  cat <<'EOF'
outsourcerer rules list [--risk-report]
outsourcerer rules fix ID COMMIT guard|TEST_PATH
outsourcerer rules decide "QUESTION" --said "exact words"
outsourcerer rules find "QUESTION" [--json]
outsourcerer rules forget ID [--said "exact words"]
outsourcerer rules accept|pause|delete|enforce|observe ID [--said "exact words"]
outsourcerer rules literal ID TEXT [--said "exact words"]
outsourcerer rules undo PLAN TASK RECEIPT [--said "exact words"]
EOF
  _rules_relay_help
}

# Copy only the decision that caused this transition. Later job events have no speaker.
_rules_state_event() {
  local details=null
  case "$3:$4" in
    held:todo|held:done|todo:held)
      details="$(printf '%s' "$6" | _ft_jq -c --arg to "$4" '
        .hold | if $to=="held" then .undo_receipt
        elif .relayed_by then {answered_by,relayed_by,said}
        elif .rule_receipt then {rule_receipt}
        else null end')" || return 1 ;;
  esac
  _task_event_full "$1" "$2" state "$3" "$4" "$5" "$details"
}
