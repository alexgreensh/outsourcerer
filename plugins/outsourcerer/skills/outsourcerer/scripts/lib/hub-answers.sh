# shellcheck shell=bash
# Keep reply text out of the shared events log. Supervise reads it from the owner's card.
_osrc_answer_data() {
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/hub_answers.py" "$OSRC_HOME" "$@"
}

_osrc_answer_live() {
  local d="$OSRC_HOME/supervise/$1"
  [ ! -L "$OSRC_HOME/supervise" ] && [ ! -L "$d" ] && [ -d "$d" ] &&
    [ -n "$(_sv_armed_cover "$1")" ]
}

_osrc_waiting() {
  local rows sid live status info _OSRC_HUB_CC_ROWS _OSRC_HUB_CC_ROWS_SET=0
  rows="$(_osrc_answer_data waiting)" || return 1
  _OSRC_HUB_CC_ROWS="$(_osrc_hub_cc_rows)"; _OSRC_HUB_CC_ROWS_SET=1
  info="$(while IFS= read -r sid; do
    [ -n "$sid" ] || continue
    live=false; if _osrc_answer_live "$sid"; then live=true; fi
    status="$(_osrc_hub_orch_state "$sid" "$(date +%s)")" || exit 1
    jq -c --argjson live "$live" '{key:.id,value:{session:(if .state=="working" then "alive" else .state end),waiter:$live}}' <<<"$status" || exit 1
  done < <(jq -r 'map(.owner) | unique[]' <<<"$rows"))" || return 1
  # Pipe both arrays so a large local queue never becomes a command argument.
  { printf '%s\n' "$rows"; printf '%s\n' "$info"; } | jq -rs --arg mode "${1:-}" '
    (.[1:] | from_entries) as $owners | .[0] | map(. + $owners[.owner])
    | if $mode=="--json" then .
      elif length==0 then "No waiting questions."
      else .[] | "\(.project) [\(.session)] \(.owner) \(.id) --revision \(.revision) \(.askedAt)"
        + (if .risk then " [\(.risk)]" else "" end)
        + "\n  \(.question)\n  Why: \(.why)\n  Recommendation: \(.recommendation)\n  Options: \(.options|join(" / "))"
        + (if .state=="answered" then "\n  Saved, not yet seen." else "" end)
        + (if .waiter then "" else "\n  No live waiter." end)
      end'
}

_osrc_answer_sender() {
  local _OL_SELF="" _OL_SELF_KIND=""
  if _rules_terminal && declare -F _osrc_proof_in_lane >/dev/null && ! _osrc_proof_in_lane &&
      declare -F _osrc_lane_self >/dev/null && ! _osrc_lane_self && [ -z "$_OL_SELF_KIND${CLAUDE_CODE_SESSION_ID:-}" ]; then
    printf 'terminal'
  else
    _rules_relay_session
  fi
}

cmd_hub_answers() {
  local sub="$1" sender sid live=no
  shift
  case "$sub" in
    waiting)
      [ "$#" = 0 ] || { [ "$#" = 1 ] && [ "$1" = --json ]; } || die "usage: hub waiting [--json]"
      _osrc_waiting "$@" ;;
    answers)
      sid="$(_osrc_hub_sid)"
      [ -n "$sid" ] || die "hub answers needs the asking session."
      _osrc_answer_data answers "$sid" "$@" ;;
    answer)
      case "${1:-}" in -h|--help) _osrc_answer_data answer terminal no --help; return ;; esac
      sender="$(_osrc_answer_sender)" || return 1
      case "${1:-}" in ''|.*|*[!A-Za-z0-9._-]*) die "hub answer needs a valid owner" ;; esac
      case "${2:-}" in ''|.*|*[!A-Za-z0-9._-]*) die "hub answer needs a valid question id" ;; esac
      if _osrc_answer_live "$1"; then live=yes; fi
      _osrc_answer_data answer "$sender" "$live" "$@" ;;
  esac
}

_osrc_answer_deliver() {
  local rc=0
  _osrc_answer_data deliver "$1" "$SCRIPT_PATH" 2>/dev/null || rc=$?
  if [ "$rc" = 0 ]; then
    (umask 077; _sv_append answer card "Answer delivered to the owner's waiter" "$SCRIPT_PATH hub answers" hub-delivered "$1") ||
      printf '%s\n' "Answer delivered, but could not log the receipt." >&2
  fi
  return "$rc"
}
