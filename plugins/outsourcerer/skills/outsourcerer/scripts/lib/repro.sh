# shellcheck shell=bash
_OSRC_REPRO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/repro.py"

_osrc_repro_hold() {
  local id="${1:-}" plan="" fields root
  if _osrc_proof_in_lane; then echo 'Create the held task from the captain checkout.' >&2; return 2; fi
  [ "$#" = 1 ] || { [ "$#" = 3 ] && [ "$2" = --plan ] && plan="$3"; } || return 2
  [[ "$id" =~ ^[0-9a-f]{24}$ ]] || return 2
  plan="$(_plan_resolve "$plan")" || return 2
  root="$(_osrc_proof_top "$PWD")" || return 2
  jq -e --arg root "$root" '.repo == $root' "$(_plan_dir "$plan")/plan.json" >/dev/null ||
    { echo 'Choose a plan for this checkout.' >&2; return 2; }
  fields="$(OSRC_HOME="$OSRC_HOME" python3 -I -B "$_OSRC_REPRO" --hold "$id")" ||
    { printf '%s\n' "$fields" >&2; return 2; }
  _task_new "$plan" "$fields"
}

cmd_repro() (
  local rc=0 gate=""
  case "${1:-}" in
    --hold) shift; _osrc_repro_hold "$@"; return ;;
    ''|-h|--help) python3 -I -B "$_OSRC_REPRO" --help; return ;;
  esac
  if _osrc_proof_in_lane; then
    gate="Run repro from the captain checkout."
  elif ! _osrc_fp_gate_can_run; then
    gate="Cannot start now: ${_OSRC_FP_GATE_REASON:-resource gate refused}. Try again later."
  elif ! _osrc_admit_loop_lock 15; then
    gate="Admission timed out or was refused."
  else
    trap '_osrc_admit_loop_unlock' EXIT
  fi
  OSRC_HOME="$OSRC_HOME" OSRC_REPRO_REFUSAL="$gate" python3 -I -B "$_OSRC_REPRO" "$@" || rc=$?
  return "$rc"
)
