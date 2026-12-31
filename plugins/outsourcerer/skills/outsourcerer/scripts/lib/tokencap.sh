# shellcheck shell=bash
unset _OSRC_LIBEND_TOKENCAP
_token_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_token_number() {
  local n="$1" zeros=""
  case "$n" in *[kK]) zeros=000; n="${n%?}" ;; *[mM]) zeros=000000; n="${n%?}" ;; esac
  case "$n" in ''|0*|*[!0-9]*) return 1 ;; esac
  n="$n$zeros"; [ "${#n}" -le 15 ] || return 1
  printf '%s' "$n"
}

_token_lane() {
  [ "$1" = cx ] && return 0
  echo "token-cap: cannot read reliable live input and output on lane ${1:-unknown}. Only cx supports token caps. Claude stream output is incomplete until exit." >&2
  return 1
}

osrc_lane_token_cap() {
  local f="$OSRC_HOME/lane-token-caps" lane n
  if [ $# = 0 ]; then
    if [ -s "$f" ]; then cat "$f"; else echo 'No standing token caps.'; fi
    return
  fi
  lane="$(_lane_by_token "$1" 2>/dev/null)" || lane="$(_lane_by_provider "$1" 2>/dev/null)" || lane="$1"
  _token_lane "$lane" || return 1
  [ $# = 2 ] || die "usage: lane token-cap cx N|--clear"
  if [ "$2" = --clear ]; then : > "$f.tmp.$$" || return 1
  else
    n="$(_token_number "$2")" || die "token-cap needs a positive integer, optionally ending in k or m"
    printf 'cx %s\n' "$n" > "$f.tmp.$$" || return 1
  fi
  mv -f "$f.tmp.$$" "$f" || return 1
  echo "lane token-cap cx ${n:-cleared}"
}

_token_check() {
  local lane="$1" ref="$2" f="$OSRC_HOME/lane-token-caps" pc=""
  _token_limit="${OSRC_TOKEN_CAP:-}"
  _token_plan="${OSRC_TOKEN_PLAN:-}"
  if [ -z "$_token_limit" ] && [ -s "$f" ]; then
    [ -n "$lane" ] || { echo "cannot determine lane for standing token cap" >&2; return 1; }
    _token_limit="$(awk -v l="$lane" '$1==l {print ($2==""?"invalid":$2)}' "$f")" || return 1
  fi
  if [ -n "$ref" ]; then
    _token_plan="${ref%%/*}"
    [ -n "$_token_plan" ] || return 1
  fi
  if [ -n "$_token_plan" ]; then
    case "$_token_plan" in .*|*/*) return 1 ;; esac
    pc="$(jq -r 'if has("token_cap") then .token_cap else "" end' "$OSRC_HOME/plans/$_token_plan/plan.json")" || return 1
    if [ -z "$pc" ]; then
      [ -z "${OSRC_TOKEN_PLAN:-}" ] || return 1
      _token_plan=""
    else _token_number "$pc" >/dev/null || return 1; fi
  fi
  [ -n "$_token_limit$_token_plan" ] || return 0
  _token_lane "$lane" || return 1
  if [ -n "$_token_limit" ]; then
    _token_limit="$(_token_number "$_token_limit")" || { echo 'invalid token cap' >&2; return 1; }
  fi
  have jq && have python3 && [ -r "$_token_dir/tokencap.py" ] && [ -r "${CODEX_HOME:-$HOME/.codex}/sessions" ] ||
    { echo 'token-cap on cx needs jq, python3 and readable Codex sessions' >&2; return 1; }
  echo ">>> [token-cap] cx job ${_token_limit:-no separate limit}, plan ${pc:-none}. Cached input counts once. Usage arrives after model calls. In-flight calls and polling can overshoot." >&2
}

_token_preflight() {
  local _token_limit _token_plan
  _token_check "$1" "${OSRC_TASK_REF:-}" || return 1
  [ -z "$_token_limit$_token_plan" ] || [ -z "${_team_limit:-}${_team_old:-}${_bg_on:-}" ] ||
    { echo 'token-cap needs a local supervisor for a single cx job' >&2; return 1; }
}

_token_meter() {
  python3 -I "$_token_dir/tokencap.py" "$1" "$2" "${CODEX_HOME:-$HOME/.codex}/sessions" "${@:3}"
}

_token_arm() {
  local jd="$1" ref="" lane="" _token_limit _token_plan
  shift
  if [ -f "$jd/task_ref" ]; then
    ref="$(cat "$jd/task_ref")" && [ -n "$ref" ] || { echo "Unreadable factory task reference" >&2; return 1; }
  fi
  [ -n "$ref${OSRC_TOKEN_CAP:-}${OSRC_TOKEN_PLAN:-}" ] || [ -s "$OSRC_HOME/lane-token-caps" ] || return 0
  lane="$(jq -r '.lane // ""' "$jd/meta.json")" || return 1
  _token_check "$lane" "$ref" || return 1
  [ -n "$_token_limit$_token_plan" ] || return 0
  [ ! -f "$jd/team.json" ] || return 1
  _cap_save_args "$jd" "$@" || return 1
  _token_meter arm "$jd" "$_token_limit" "${OSRC_TOKEN_CARRY:-0}" "${OSRC_TOKEN_FROM:-}" "$_token_plan" || return 1
  unset OSRC_TOKEN_CARRY OSRC_TOKEN_FROM OSRC_TOKEN_PLAN OSRC_TOKEN_CAP
  _token_active=1
}

_token_summary() {
  [ -s "$1/tokencap.json" ] || return 0
  jq -r '"tokens \(.used // "unknown")" + (if .cap>0 then "/\(.cap)" else "" end)
    + (if .plan_cap then " plan \(.plan_used // "unknown")/\(.plan_cap)" else "" end)' "$1/tokencap.json"
}

_token_poll() {
  local jd="$1" pid="$2" op="${3:-poll}" reading scope spent cap pct why
  reading="$(_token_meter "$op" "$jd")" || {
    : > "$jd/.token-unknown"
    reading="unknown 0 0"
  }
  read -r scope spent cap <<<"$reading"
  case "$scope" in
    pending) return 0 ;;
    unknown) why='Token usage unknown' ;;
    job|plan)
      pct="$(awk -v s="$spent" -v c="$cap" 'BEGIN{printf "%.0f",int(100*s/c)}')"
      if [ "$pct" -ge 80 ] && [ ! -f "$jd/.token-warned-$scope" ]; then
        : > "$jd/.token-warned-$scope"
        _osrc_event limit "${jd##*/}" "token-cap: $scope $spent/$cap ($pct%)" "$0 status ${jd##*/}" tokencap >&2
        printf '>>> [token-cap] %s %s/%s (%s%%)\n' "$scope" "$spent" "$cap" "$pct" >&2
      fi
      [ "$spent" -ge "$cap" ] || [ -f "$jd/.cashcap.req" ] || return 0
      why="Token cap reached ($scope $spent/$cap)" ;;
    *) why='Token meter unavailable'; spent=0; cap=0 ;;
  esac
  _cap_wrap "$jd" "$pid" "$cap" "$spent" "$why" token "$op"
}

_token_status_json() {
  if [ -s "$1/tokencap.json" ]; then
    jq -c '{tokens_used:.used,token_cap:.cap,plan_tokens_used:.plan_used,plan_token_cap:.plan_cap}' "$1/tokencap.json"
  else printf '{}'; fi
}
_OSRC_LIBEND_TOKENCAP=1
