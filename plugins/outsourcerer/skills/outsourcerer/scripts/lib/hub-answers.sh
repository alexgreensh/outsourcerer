# shellcheck shell=bash
# Keep reply text out of the shared events log. Supervise reads it from the owner's card.
_osrc_answer_data() {
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/hub_answers.py" "$OSRC_HOME" "$@"
}

_osrc_answer_live() {
  if [ -n "${OSRC_JOBS:-}" ] && [ -f "$OSRC_JOBS/$1/t3-job" ] && [ -s "$OSRC_JOBS/$1/t3.json" ]; then
    _osrc_job_pid_alive "$OSRC_JOBS/$1" "$(cat "$OSRC_JOBS/$1/pid" 2>/dev/null)"
    return
  fi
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
      else .[] | if .mainWait then "\(.question) (read-only, since \(.askedAt))"
      else "\(.project) [\(.session)] \(.owner) \(.id) --revision \(.revision) \(.askedAt)"
        + (if .risk then " [\(.risk)]" else "" end)
        + "\n  \(.question)\n  Why: \(.why)\n  Recommendation: \(.recommendation)\n  Options: \(.options|join(" / "))"
        + (if .state=="answered" then "\n  Saved, not yet seen." else "" end)
        + (if .waiter then "" else "\n  No live waiter." end)
      end end'
}

# A door is a named program the user lets pass on their own words, such as a chat assistant. Only a
# person in a terminal can open one. It is no secret: anything running as this user could name it.
_osrc_door_file() {
  case "$1" in ''|.*|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ "${#1}" -le 40 ] && [ ! -L "$OSRC_HOME/hub" ] && [ ! -L "$OSRC_HOME/hub/doors" ] || return 1
  printf '%s/hub/doors/%s' "$OSRC_HOME" "$1"
}

_osrc_door() {
  local f name="${2:-}"
  case "${1:-}" in
    ls) [ "$#" = 1 ] || die "usage: hub door ls"
        local found=0
        for f in "$OSRC_HOME"/hub/doors/*; do
          [ -f "$f" ] || continue
          found=1; printf '%s opened %s\n' "${f##*/}" "$(cat "$f")"
        done
        [ "$found" = 1 ] || echo 'No open doors. Try outsourcerer hub door open NAME.' >&2 ;;
    open)
      f="$(_osrc_door_file "$name")" && [ "$#" = 2 ] || die "usage: hub door open NAME (letters, digits, - and _)"
      echo "'$name' will be able to answer any session's question with the words you send it, money and publishing included." >&2
      _rules_confirm "$name" || return 1
      (umask 077; mkdir -p "${f%/*}" && date -u +%Y-%m-%dT%H:%M:%SZ > "$f") || die "hub door: cannot save"
      echo "Door open: $name. Close it with: outsourcerer hub door close $name" ;;
    close)
      f="$(_osrc_door_file "$name")" && [ "$#" = 2 ] || die "usage: hub door close NAME"
      rm -f "$f" && [ ! -e "$f" ] || die "hub door: cannot close $name"
      echo "Door closed: $name" ;;
    *) die "usage: hub door open NAME | close NAME | ls" ;;
  esac
}

_osrc_answer_sender() {
  local _OL_SELF="" _OL_SELF_KIND="" f
  if [ -n "${OSRC_DOOR:-}" ]; then
    if [ -z "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${CI:-}${CLAUDE_CODE_SESSION_ID:-}" ] &&
        declare -F _osrc_proof_in_lane >/dev/null && ! _osrc_proof_in_lane &&
        declare -F _osrc_lane_self >/dev/null && ! _osrc_lane_self && [ -z "$_OL_SELF_KIND" ] &&
        f="$(_osrc_door_file "$OSRC_DOOR")" && [ -f "$f" ] && [ ! -L "$f" ]; then
      printf 'door.%s' "$OSRC_DOOR"
      return 0
    fi
    echo "Door '$OSRC_DOOR' is not open here. The user opens it in a terminal: outsourcerer hub door open NAME" >&2
    return 1
  fi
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
    door) _osrc_door "$@" ;;
    waiting)
      [ "$#" = 0 ] || { [ "$#" = 1 ] && [ "$1" = --json ]; } || die "usage: hub waiting [--json]"
      _osrc_waiting "$@" ;;
    answers)
      if [ "${1:-}" = --relay-choices ]; then
        [ "$#" = 2 ] || die "Use hub answers --relay-choices REPLY_ID"
        sid="$(_rules_relay_session)" || return 1
        _osrc_answer_data relay-choices "$sid" "$SCRIPT_PATH" "$2"
        return
      fi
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

_osrc_choices_pending() {
  local file="$OSRC_HOME/hub/answers/choices.json"
  [ -f "$file" ] || [ -L "$file" ] || return 1
  [ ! -L "$file" ] && [ ! -L "${file%/*}" ] || return 0
  # Skip only complete idle replies. Parse errors go to the normal damage check.
  ! jq -se '
    def field: type=="string" and length<=500 and test("\\S") and index("\u0000")==null;
    def slug: type=="string" and test("^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}\\z");
    length==1 and (.[0] |
      (.id|slug) and (.seen|field) and (.ids|type=="array" and length>=1 and length<=8
        and all(.[]; field) and length==(unique|length)) and
      (.notes|type=="object" and all(.[]; field)) and ((.notes|keys)-.ids==[]) and
      .said==(if .notes=={} then "Send one reply" else (.notes|map(.)|join("\n")) end) and
      (if has("owner") or has("deliveredAt") then (.owner|slug) and (.deliveredAt|field)
       else .state!="waiting" end) and
      (.state=="waiting" or .state=="recorded" or .state=="cancelled" or .state=="refused"))
  ' "$file" >/dev/null 2>&1
}

_osrc_answer_deliver() {
  local rc=0 relay=no
  if _osrc_choices_pending; then
    relay=check
    if [ "$(_rules_relay_session 2>/dev/null)" = "$1" ]; then relay=yes; fi
  fi
  _osrc_answer_data deliver "$1" "$SCRIPT_PATH" "$relay" 2>/dev/null || rc=$?
  if [ "$rc" = 0 ]; then
    (umask 077; _sv_append answer card "Answer delivered to the owner's waiter" "$SCRIPT_PATH hub answers" hub-delivered "$1") ||
      printf '%s\n' "Answer delivered, but could not log the receipt." >&2
  fi
  return "$rc"
}
