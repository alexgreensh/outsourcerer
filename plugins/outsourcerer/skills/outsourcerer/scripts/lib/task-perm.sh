# task-perm.sh -- the headless permission rung a plan's ship task runs under (bash 3.2 safe).
#
# A ship task must be able to run its own tests. Headless Devin under accept-edits rejects every
# tool call that needs confirmation (pytest, npm test, ...), so its worker could never run the
# task's check. _task_dispatch exports OSRC_TASK_SHAPE to the worker; for a ship task the Devin
# lane then launches on the safe rung from lib/perm.sh (`--permission-mode smart`: test, build
# and read commands run, while installs, mutating git, deletes and secrets still need a person,
# which a headless run refuses). OSRC_TASK_CHECK_PERM=off keeps accept-edits.
#
# Lanes whose headless edit tier already runs commands (cc, codex, agy, droid, cursor, hermes,
# cline, pi) need nothing. Lanes with no rung that can run a command get a warning at `task add`.

# _osrc_task_headless_perm <engine> <perm> -> the perm to launch with.
_osrc_task_headless_perm() {
  local eng="${1:-}" perm="${2:-}"
  if [ "$perm" = accept-edits ] && [ "${OSRC_TASK_SHAPE:-}" = ship ] && [ "${OSRC_TASK_CHECK_PERM:-smart}" != off ]; then
    case "$eng" in
      devin|dv)
        local f; f="$(osrc_perm_flags devin safe "$PWD" 2>/dev/null | sed -n 2p)"
        [ -n "$f" ] && { printf '%s' "$f"; return 0; } ;;
    esac
  fi
  printf '%s' "$perm"
}

# _osrc_dv_mode_refused <stderr-file> <mode> -> rc 0 when devin refused the permission mode itself
# (an argument error naming the mode), not the task.
_osrc_dv_mode_refused() {
  [ -s "${1:-}" ] || return 1
  grep -Eqi "(invalid|unknown|unsupported|not supported|possible values|isn't a valid|is not a valid).*(permission|mode|$2)|(permission-mode|$2).*(invalid|unknown|unsupported|not supported|rejected)" "$1"
}

# _osrc_dv_headless <stderr-file> <perm> <sandbox-flags...> -- <prompt>
# Runs the headless Devin call. When a ship task's smart rung is refused by the installed devin
# as an argument error, says so and runs once more on accept-edits (the worker then cannot run
# commands that need confirmation, and the message names that).
_osrc_dv_headless() {
  local errf="$1" perm="$2" rc=0 shape="${OSRC_TASK_SHAPE:-}"; shift 2
  unset OSRC_TASK_SHAPE   # the worker's own nested outsourcerer calls are not this ship task
  local -a sbx=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do sbx+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  local prompt="${1:-}"
  _run_tee_stderr "$errf" devin --model "$MODEL" --permission-mode "$perm" ${sbx[@]+"${sbx[@]}"} --respect-workspace-trust false -p "$prompt" </dev/null || rc=$?
  if [ "$rc" -ne 0 ] && [ "$perm" != accept-edits ] && [ "$shape" = ship ] && _osrc_dv_mode_refused "$errf" "$perm"; then
    printf '>>> [perm] this devin refused --permission-mode %s; running once more on accept-edits, where the worker cannot run tests that need confirmation (Outsourcerer still runs the task check). Update devin, or set OSRC_TASK_CHECK_PERM=off to skip this try.\n' "$perm" >&2
    rc=0
    _run_tee_stderr "$errf" devin --model "$MODEL" --permission-mode accept-edits ${sbx[@]+"${sbx[@]}"} --respect-workspace-trust false -p "$prompt" </dev/null || rc=$?
  fi
  return "$rc"
}

# _osrc_task_check_rung_warn <provider> <shape> -> a warning on stderr when the lane that would run
# this ship task has no headless rung that can run its tests. Never fails the add.
_osrc_task_check_rung_warn() {
  local p="${1:-}" shape="${2:-}" why=""
  [ "$shape" = ship ] || return 0
  case "$p" in
    devin|dv|'') [ "${OSRC_TASK_CHECK_PERM:-smart}" = off ] && why="OSRC_TASK_CHECK_PERM=off keeps Devin on accept-edits, which rejects every command that needs confirmation (tests included)" ;;
    tokenrouter) why="the tokenrouter lane returns text only and cannot run commands" ;;
    local) [ "${OSRC_LOCAL_AGENTIC:-0}" = 1 ] || why="the local lane runs text-only unless OSRC_LOCAL_AGENTIC=1" ;;
    warp) [ -n "${OSRC_WARP_PROFILE:-}" ] || why="warp has no per-run approval flag; without OSRC_WARP_PROFILE set to an auto-approving profile its worker stops at the first command" ;;
  esac
  [ -n "$why" ] || return 0
  printf 'warning: this ship task cannot run its own tests on --provider %s: %s. Outsourcerer still runs the --check after the worker ends. Fix: %s\n' \
    "${p:-devin}" "$why" "$(case "$p" in
      (devin|dv|'') echo 'unset OSRC_TASK_CHECK_PERM (ship tasks then use --permission-mode smart)' ;;
      (local) echo 'export OSRC_LOCAL_AGENTIC=1, or pick --provider devin|cc|codex' ;;
      (warp) echo 'export OSRC_WARP_PROFILE=<profile id from `oz agent profile list`>' ;;
      (*) echo 'pick --provider devin|cc|codex|gemini for ship tasks' ;;
    esac)" >&2
}
