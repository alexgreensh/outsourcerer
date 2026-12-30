# Bind a job once. Never trust a group name from a worker.
unset _finding_group
_FINDING_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/findings.py"
_finding_tool() { python3 -I -B -X utf8 "$_FINDING_PY" "$@"; }
_finding_refuse() { die "Workers doing independent work cannot share findings."; }

_finding_boundary() {
  local arg
  case "$1" in
    second|second-opinion|swarm|review|reviewer|judge|best-of-n|advisors|flow|task|loop|crew|bg|run|edit|research|explore|yolo)
      shift
      for arg in "$@"; do
        case "$arg" in --) break ;; --share-findings) _finding_refuse ;; esac
      done ;;
  esac
  return 0
}

_finding_role() {
  local caller="$1" ref="$2" task
  if [ -n "$caller" ]; then
    _osrc_lane_id_ok "$caller" && [ -z "$(_swarm_group_of "$caller")" ] || return 1
    if [ -s "$OSRC_JOBS/$caller/task_ref" ]; then
      ref="$(cat "$OSRC_JOBS/$caller/task_ref")" || return 1
    fi
  fi
  [ -n "$ref" ] || return 0
  [[ "$ref" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/t[0-9]+$ ]] || return 1
  task="$(cat "$OSRC_HOME/plans/${ref%/*}/tasks/${ref#*/}.json" 2>/dev/null)" || return 1
  _finding_tool eligible <<<"$task" && ! _swarm_is_judge "$task"
}

_finding_bind() {
  (umask 077; set -C; printf '%s\n' "$_finding_group" > "$1/finding-group")
}

# Some sandboxes cannot run ps. Keep the job label only, never its token or job directory.
_finding_enter() {
  unset OSRC_FINDING_MEMBER
  if [ -s "${OSRC_JOB_DIR:-}/finding-group" ]; then export OSRC_FINDING_MEMBER="${OSRC_JOB_DIR##*/}"; fi
}

_finding_authorize() {
  local jd="$OSRC_JOBS/$from" ref task pj
  _osrc_lane_id_ok "$from" && [ ! -L "$jd" ] && [ ! -L "$jd/finding-group" ] || return 1
  gid="$(cat "$jd/finding-group" 2>/dev/null)" || return 1
  _osrc_lane_id_ok "$gid" && _finding_role "$from" "${OSRC_TASK_REF:-}" || return 1
  case "$gid" in
    fanout-?*) [ -d "$(_fanout_dir "$gid")" ] ;;
    plan-?*)
      ref="$(cat "$jd/task_ref" 2>/dev/null)" || return 1
      task="$(_task_get "${ref%/*}" "${ref#*/}")" || return 1
      jq -e --arg id "$from" --arg tok "$(cat "$jd/task_attempt" 2>/dev/null)" '
        .state == "running" and .share != "off" and
        (.job == $id or ((.job // "") == "" and $tok != "" and .attempt_token == $tok))
      ' <<<"$task" >/dev/null || return 1
      pj="$(_plan_dir "${ref%/*}")/plan.json"
      jq -e --arg g "$gid" '.finding_group == $g' "$pj" >/dev/null || return 1
      if [ "$1" = post ] && ! jq -e '.share == "auto" or .share == "on"' "$pj" >/dev/null; then
        die "Sharing findings is off for this plan. Nothing posted."
      fi ;;
    *) return 1 ;;
  esac
}

_finding_codex_dir() {
  local from gid dir
  [ "${_job_child:-0}" = 1 ] && [ "${sflag[1]:-}" = workspace-write ] &&
    [ -n "${OSRC_JOB_DIR:-}" ] && [ -s "$OSRC_JOB_DIR/finding-group" ] || return 0
  from="${OSRC_JOB_DIR##*/}"
  if _finding_authorize grant && dir="$(_finding_tool directory "$OSRC_HOME" "$gid")"; then
    sflag+=(--add-dir "$dir")
  else echo 'Sharing findings: off (mailbox unavailable at launch).' >&2; fi
}

_finding_counts() {
  # No group is a true zero. A group that cannot be counted is unknown (null), never zero.
  [ -n "$1" ] || { printf '{"posted":0,"read":0}'; return 0; }
  _finding_tool counts "$OSRC_HOME" "$1" 2>/dev/null || printf '{"posted":null,"read":null}'
}

_finding_summary() {
  local result
  result="$(_finding_counts "$1")"
  if have jq; then jq -r 'if .posted == null then "Findings: count unavailable." else "Findings: \(.posted) posted, \(.read) read." end' <<<"$result"
  else echo "Findings: $result"; fi
}

_finding_lane() {
  local gid text from OSRC_SECRET_ALLOW_VALUE=0 OSRC_SECRET_HIT_COUNT=0
  if _osrc_lane_self; then
    [ "$_OL_SELF_KIND" = lane ] || _finding_refuse
    from="$_OL_SELF"
  else from="${OSRC_FINDING_MEMBER:-}"; fi
  [ -n "$from" ] && _finding_authorize "${1:-}" || die "Only active sharing workers can exchange findings."
  case "${1:-}:$#" in
    post:3)
      text="$(_finding_tool post "$2" "$3")" || return 1
      _secret_scan_text "$2
$3
$text" || return 1
      [ "$OSRC_SECRET_HIT_COUNT" = 0 ] || die "Possible secret in finding, nothing saved."
      _finding_tool save "$OSRC_HOME" "$gid" "$from" "$text" >/dev/null || die "Cannot save the finding."
      printf 'Finding posted.\n' ;;
    read:1) _finding_tool read "$OSRC_HOME" "$gid" "$from" ;;
    *) die "Use lane finding post 'fact' 'file:line or cmd: command' or lane finding read." ;;
  esac
}
