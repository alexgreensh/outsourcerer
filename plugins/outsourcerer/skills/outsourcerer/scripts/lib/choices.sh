_choice_brief() {
  printf 'Task type: %s\n\n' "$( [ "$1" = ship ] && echo 'ship (you change code and commit it)' || echo 'scout (you investigate and write up; you change nothing)')"
  cat <<'BRIEF'
Record a decision you made yourself only if you rejected a real alternative
someone might care about. Skip naming and formatting. Run from your worktree:
outsourcerer choice add --choice "what" --rejected "alternative" --undo yes --why "reason" --revisit "when to look again"
Run outsourcerer choice for PATH before changing a file whose reasons are unclear.
Use --undo no or --undo unsure if you cannot confidently reverse it. A person must review it before landing.

BRIEF
  if [ -n "${3:-}" ]; then
    printf '%s' "$4" | _choices brief '{}' "$3" 2>/dev/null || echo 'Past choices could not be read.'
  fi
  printf '## Your task\n\n%s\n\n' "$2"
}

_choices() { python3 -I "${_RULES_PY%/*}/choices.py" "$OSRC_HOME" "$@"; }

_choice_gate() {
  _choices gate '{}' "$1" "$2" "$3"
}

cmd_choice() {
  local action="${1:-}" proof='{}'
  shift || return 2
  case "$action:${1:-}" in
    add:-h|add:--help|review:-h|review:--help|resolve:-h|resolve:--help)
      _choices "$action" '{}' "$1"; return ;;
  esac
  case "$action" in
    review|resolve)
      if [ "$#" -ge 2 ] && [ "${@: -2:1}" = --said ]; then
        proof="$(_rules_relay "${!#}")" || return 1
        set -- "${@:1:$#-2}"
      else
        _rules_confirm "$action" || return 1
      fi ;;
    add) proof="$(_choices identity '{}')" || return 1
         _rules_scan "$proof" || return 1 ;;
    for) _choices for '{}' "$@"; return ;;
    withdraw|list) ;;
    *) echo 'Use choice add, for, list, review, resolve or withdraw.' >&2; return 2 ;;
  esac
  if [ "$action" != list ]; then
    _rules_scan "$(printf '%s\n' "$@")" || return 1
  fi
  _choices "$action" "$proof" "$@"
}

_choice_codex_dir() {
  [ "${_job_child:-0}" = 1 ] && [ "${sflag[1]:-}" = workspace-write ] &&
    [ -n "${OSRC_JOB_DIR:-}" ] || return 0
  local dir="$OSRC_JOB_DIR/choice-inbox"
  # A state folder inside the checkout or a temp folder is a warning, never a lost choice: grant either way.
  _choices check-home '{}' || echo 'Codex may be able to change Outsourcerer state from here.' >&2
  [[ "${OSRC_JOB_DIR##*/}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || return 1
  if [ "${OSRC_JOB_DIR%/*}" != "$OSRC_HOME/jobs" ] || [ -L "$OSRC_JOB_DIR" ] ||
     [ -L "$dir" ] || ! (umask 077; mkdir -p "$dir"); then
    echo 'Cannot grant a private choice inbox.' >&2
    return 1
  fi
  sflag+=(--add-dir "$dir")
}

_choice_tick() {
  [ ! -e "$1/choice-overflow" ] || return 0
  local path
  for path in "$1/choice-inbox/"* "$1/choice-inbox/".[!.]* "$1/choice-inbox/"..?*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    _choices tick '{}' "${1##*/}" || echo 'Choice claim failed. Check the job inbox.' >&2
    break
  done
  return 0
}

_choice_finish() {
  _choices import '{}' "${1##*/}" || echo 'Choice import failed. Check the job inbox before landing.' >&2
}
