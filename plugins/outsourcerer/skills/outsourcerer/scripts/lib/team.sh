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
  command -v python3 >/dev/null 2>&1 || return 0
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
  case "$_OSRC_PIN_DISP" in
    cxnative|codexor)
      [ "$verb" != run ] || die "team: read-only Codex cannot start workers, use edit or research"
      [ "${OSRC_CODEX_USER_CONFIG:-0}" != 1 ] || die "team: use Codex edit with the default isolated configuration"
      _team_record home check || return 1 ;;
    ccnative|ccor)
      [ "$verb" != research ] || die "team: Claude research has no sandbox, use Claude edit or Codex research"
      if [ -n "${OSRC_ALLOWED_TOOLS:-}" ]; then
        local -a allowed=()
        read -ra allowed <<< "$OSRC_ALLOWED_TOOLS"
        case " ${allowed[*]} " in *" Bash "*) ;; *) die "team: Claude needs Bash, use Codex edit" ;; esac
      elif [ "$verb" = run ]; then
        _lane_read_trusted || die "team: Claude run without Bash cannot start workers, use edit"
      fi ;;
    gmnative) die "team: Gemini cannot confirm worker access, use Codex edit" ;;
  esac
  case "$_OSRC_PIN_LANE:$_OSRC_PIN_DISP" in
    or:ccor|or:codexor)
      [ "${_team_consent:-0}" = 1 ] && [ "$_OSRC_PIN_AUTH" = 1 ] && [ -n "${OSRC_CASH_CAP:-}" ] && _osrc_cashcap_live_meter or \
        || die "team: OpenRouter requires --spend-ok and --cash-cap USD"
      _team_paid=1 ;;
    cc:ccnative|cx:cxnative)
      [ "${OSRC_SPEND_OK:-0}" != 1 ] || die "team: omit --spend-ok for subscription lanes"
      case "$(osrc_lane_billing "$_OSRC_PIN_LANE" "$_OSRC_PIN_MODEL" "$_OSRC_PIN_DISP")" in
        subscription|free) ;; *) die "team: cannot confirm a subscription for this lane" ;;
      esac ;;
    *) die "team: choose Claude edit, Codex edit or capped OpenRouter edit" ;;
  esac
  [ -n "$_team_old" ] || [ -n "$_team_limit" ] || die "team: --lead N is required"
  if [ -n "$_team_old" ]; then
    [ -z "$_team_limit$_team_total$_team_seconds" ] || die "team: resume keeps the original limits"
    case "$_team_old" in .*|*/*|*\\*) die "team: invalid previous job" ;; esac
    if [ "$_team_paid" = 1 ]; then
      if [ "${OSRC_CASHCAP_RESUME_FROM:-}" != "$_team_old" ]; then
        local prior="$OSRC_JOBS/$_team_old"
        [ -f "$prior/team.json" ] && [ "$(_osrc_cashcap_get "$prior" .applied)" = true ] || die "team: no metered team to resume"
        [ "$(_osrc_cashcap_get "$prior" .parked)" != true ] || die "team: resume a cash-cap park with resume ID --cash-cap USD --spend-ok"
        OSRC_CASHCAP_CARRY="$(_osrc_cashcap_spent "$prior")" || die "team: cannot confirm prior spend"
        export OSRC_CASHCAP_CARRY OSRC_CASHCAP_RESUME_FROM="$_team_old"
      fi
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

# These commands only need the private folder. Dispatch before the CLI probes OSRC_HOME for writes.
_team_client_command() {
  case "${1:-}:${2:-}" in
    team:worker|team:ask|team:reply|team:list|team:inbox|team:result|hub:report) return 0 ;;
    *) return 1 ;;
  esac
}

_team_command() {
  local op="$1" id="${OSRC_TEAM_JOB:-}"
  shift
  [ -n "$id" ] || die "team: run this inside a lead or worker job"
  _team_record "$op" "$id" "$@"
}

_team_hub_report() {
  if [ -n "${OSRC_TEAM_REQUEST:-}" ]; then _team_command report "$@"; return; fi
  local owner
  owner="$(_team_record report-owner "$OSRC_TEAM_JOB")" || return 1
  CLAUDE_CODE_SESSION_ID="$owner" cmd_hub_report "$@"
}

_team_codex_dir() {
  [ "${_job_child:-0}" = 1 ] && [ -n "${OSRC_TEAM_JOB:-}" ] || return 0
  local dir
  dir="$(_team_record directory "$OSRC_TEAM_JOB")" || return 1
  [ "${sflag[1]:-}" = workspace-write ] && [ -d "$dir" ] && [ "$dir" = "${OSRC_TEAM_REQUEST:-}" ] || return 1
  sflag+=(--add-dir "$dir")
}
