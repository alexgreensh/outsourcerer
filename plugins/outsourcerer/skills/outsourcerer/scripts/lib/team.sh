# shellcheck shell=bash
# Lead-only commands use the launcher record. OSRC_TEAM_JOB is only a lookup hint.
_team_record() {
  local op="$1"; shift
  python3 -I "$_OSRC_FACTORY_DIR/lib/team.py" "$op" "$OSRC_JOBS" "$@"
}

_team_boundary() {
  case "$1" in
    run|research|explore|edit|yolo|bg|__runjob|fanout|session|loop|crew|cloud|continue|cont|flow|task|plan|machine|room|resume|second-opinion|image)
      local cmd="$1"; shift
      case "$cmd" in
        task|plan|flow)
          while [ "$#" -gt 0 ]; do
            case "$1" in --provider) shift 2 || break ;; --cloud-ack) shift ;; *) break ;; esac
          done ;;
      esac
      case "$cmd:${1:-}" in
        *:--help|*:-h) [ "$#" = 1 ] && return 0 ;;
        task:|plan:|flow:|room:|task:help|plan:help|flow:help|room:help|\
        task:ls|task:list|task:show|task:ready|task:brief|plan:ls|plan:list|plan:show|\
        flow:ls|flow:list|flow:show|loop:status|machine:ls|machine:jobs|machine:doctor|room:ls|\
        cloud:where|cloud:ls|cloud:list|fanout:status|fanout:collect|fanout:wait|fanout:list|\
        session:read|session:state|session:ls) return 0 ;;
        cloud:consent) [ "${2:-}" = status ] && return 0 ;;
        session:approve-policy) case "$#" in
          1) return 0 ;; 2) case "$2" in --all|--session=*) return 0 ;; esac ;;
          3) [ "$2" = --session ] && return 0 ;;
        esac ;;
      esac
      [ ! -d "$OSRC_HOME/delegates" ] || _team_record boundary check || exit 1 ;;
  esac
}

_team_enter() {
  # exec makes the actual dispatch shell the Python process's parent, even on bash 3.2.
  _team_registered="$(exec python3 -I "$_OSRC_FACTORY_DIR/lib/team.py" boundary "$OSRC_JOBS" enter)" || exit 1
}

_team_leave() {
  case "${_team_registered:-}" in ''|*[!0-9]*) return 0 ;; esac
  rm -f "$OSRC_HOME/delegates/$_team_registered" 2>/dev/null || :
  unset _team_registered
}

_team_validate() {
  local verb="$1"
  [ -z "$_bg_on" ] && [ -z "${OSRC_ACCOUNT:-}" ] || die "team: use the current computer and account"
  have jq && have python3 || die "team: jq and python3 are required"
  case "$1" in edit|run|research) ;; *) die "team: use edit, run or research" ;; esac
  shift
  while [ "$#" -gt 1 ]; do
    case "$1" in
      -m|--model|--effort|--reasoning|--perm|--cap) shift 2 ;;
      --spend-ok) _team_consent=1; shift ;;
      --perm=*|--cap=*|--no-advise|--cloud-ack|--wait|--foreground) shift ;;
      *) die "team: give one quoted task after model and permission flags" ;;
    esac
  done
  [ "$#" = 1 ] && [ -n "$1" ] || die "team: give one quoted task"
  case "$1" in -*) die "team: task must start with a word" ;; esac
  case "$_OSRC_PIN_LANE:$_OSRC_PIN_DISP" in
    or:ccor|or:codexor)
      [ "${_team_consent:-0}" = 1 ] && [ "$_OSRC_PIN_AUTH" = 1 ] && [ -n "${OSRC_CASH_CAP:-}" ] && _osrc_cashcap_live_meter or \
        || die "team: OpenRouter requires --spend-ok and --cash-cap USD"
      _team_paid=1 ;;
    cc:ccnative|cx:cxnative|gm:gmnative)
      [ "${OSRC_SPEND_OK:-0}" != 1 ] || die "team: omit --spend-ok for subscription lanes"
      case "$(osrc_lane_billing "$_OSRC_PIN_LANE" "$_OSRC_PIN_MODEL" "$_OSRC_PIN_DISP")" in
        subscription|free) ;; *) die "team: cannot confirm a subscription for this lane" ;;
      esac ;;
    *) die "team: choose native Claude, Codex, Gemini or capped OpenRouter" ;;
  esac
  [ -n "$_team_old" ] || [ -n "$_team_limit" ] || die "team: --lead N is required"
  if [ -n "$_team_old" ]; then
    [ -z "$_team_limit$_team_total$_team_seconds" ] || die "team: resume keeps the original limits"
    case "$_team_old" in .*|*/*|*\\*) die "team: invalid previous job" ;; esac
    if [ "$_team_paid" = 1 ]; then
      [ "${OSRC_CASHCAP_RESUME_FROM:-}" = "$_team_old" ] || die "team: resume a paid team with resume ID --cash-cap USD --spend-ok"
    fi
  fi
}

_team_create() {
  local jd="$1" verb="$2"
  _exclude_load
  [ -z "$_OSRC_EXCL_BAD" ] || return 1
  OSRC_EXCLUDE_MODELS="$_OSRC_EXCL_LIST" _team_record create "${jd##*/}" "$_team_limit" \
    "${_team_total:-12}" "${_team_seconds:-1800}" "$_team_old" "$(_osrc_hub_sid)" \
    "$_OSRC_PIN_LANE" "$_OSRC_PIN_MODEL" "$_OSRC_PIN_DISP" "$verb" \
    "${OSRC_CASH_CAP:-0}" "${OSRC_CASHCAP_CARRY:-0}" "$_team_paid"
}

_team_arm() {
  local jd="$1"
  jq -e --arg model "${_OSRC_PIN_MODEL:-}" --arg disp "${_OSRC_PIN_DISP:-}" \
    --arg verb "${OSRC_JOB_VERB:-}" --arg lane "${OSRC_JOB_LANE:-}" \
    '.route == [$lane,$model,$disp,$verb] and .state == "active"' "$jd/team.json" >/dev/null || return 1
  if [ "$OSRC_JOB_LANE" = or ]; then
    jq -es '.[0].paid and .[1].applied and .[1].lane == "or" and
      (.[0].cap|tonumber) == .[1].cap and (.[0].carry|tonumber) == .[1].carry' \
      "$jd/team.json" "$jd/cashcap.json" >/dev/null || return 1
  fi
}

_team_cash() {
  local jd="$1" fn="$2" member value sum
  sum="$("$fn" "$jd")" || return 1
  for member in "$jd"/workers/*; do
    [ -f "$member/cashcap.json" ] || continue
    value="$("$fn" "$member" "${jd##*/}-${member##*/}")" || return 1
    sum="$(awk -v a="$sum" -v b="$value" 'BEGIN{printf "%.6f", a+b}')" || return 1
  done
  if [ "$fn" = _osrc_cashcap_one ]; then
    _team_record meter "${jd##*/}" "$sum"
  else
    printf '%s' "${sum%%.*}"
  fi
}

_team_view() {
  if [ -f "$OSRC_JOBS/$1/team.json" ]; then
    _team_record "${2:-show}" "$1" && return 0
    echo "team: cannot read $1" >&2
  fi
  [ "${2:-}" != json ] || printf null
}

_team_status_line() {
  local rc=0
  _status_line "$1" || rc=$?
  _team_view "$1"
  return "$rc"
}

_team_command() {
  local op="$1" id="${OSRC_TEAM_JOB:-}" scope risk="" kind
  shift
  [ -n "$id" ] || die "team: run this inside a lead or worker job"
  if [ "$op" != ask ]; then _team_record "$op" "$id" "$@"; return; fi
  [ "$#" = 2 ] || die "team ask work|money|delete|access|publish 'question'"
  kind="$1"
  scope="$(_team_record scope "$id")" || return 1
  case "$kind" in
    work)
      if printf '%s' "$2" | grep -Eiq 'pay|spend|cash|money|budget|cost|purchase|bill|paid|[$][0-9]'; then risk=paid
      elif printf '%s' "$2" | grep -Eiq 'publish|push|release|deploy|send|post'; then risk=publish
      elif printf '%s' "$2" | grep -Eiq 'delet|remov|erase|wipe|destroy|access|grant|permit|permission|credential|admin|approve|authori[sz]'; then risk=irreversible
      elif [ "${scope%% *}" != lead ]; then _team_record ask "$id" "$2"; return; fi ;;
    money) risk=paid ;;
    access|delete) risk=irreversible ;;
    publish) risk=publish ;;
    *) die "team ask work|money|delete|access|publish 'question'" ;;
  esac
  local -a flags=()
  [ -z "$risk" ] || flags=(--risk "$risk")
  CLAUDE_CODE_SESSION_ID="${scope#* }" cmd_hub_report --ask "$2" \
    --why "Team $id needs a $kind decision before ${scope%% *} can continue with this part of the assignment." \
    --rec "Keep this step paused until you have checked the request." \
    --option "Keep paused" --option "Discuss with me" ${flags[@]+"${flags[@]}"}
}

_team_hub_report() {
  local scope
  scope="$(_team_record scope "$OSRC_TEAM_JOB")" || return 1
  [ "${scope%% *}" = lead ] || die "worker: use team ask work|money|delete|access|publish"
  CLAUDE_CODE_SESSION_ID="${scope#* }" cmd_hub_report "$@"
}
