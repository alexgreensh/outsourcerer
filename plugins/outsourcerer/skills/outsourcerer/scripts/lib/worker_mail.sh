# shellcheck shell=bash
# Only an actual worker may see automatic previews. The launcher sets OSRC_WORKER_ID, which is
# a cheap hint and never proof: a worker's environment leaks into whatever it starts. At exit the
# nearest ancestor must match. Where processes are hidden (the Codex sandbox) or cannot be
# followed (Windows), the current folder must be inside that job's own folder.
_ol_arm_preview() {
  local arg
  for arg in "$@"; do
    case "$arg" in --json|--json=*|--jsonl|--osrc-*) return 0 ;; esac
  done
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --provider|--account|--cap|--cash-cap|--token-cap) [ "$#" -ge 2 ] || break; shift 2 ;;
      --spend-ok|--cloud-ack|--cap=*|--cash-cap=*|--token-cap=*) shift ;;
      *) break ;;
    esac
  done
  case "${1:-}:${2:-}" in
    __*) unset OSRC_WORKER_ID; return 0 ;;   # a helper that outlives the worker is not the worker
    hub:export|hub:limits|tap:run|watcher:run|lane:msg-*|lane:inbox|lane:events|supervise:*|stop-guard:*) return 0 ;;
  esac
  # Last in the exit handler, after every cleanup, and kept when a command adds its own cleanup.
  # A subshell: no error in here can change how the command ends.
  case "$_OSRC_CALLER_EXIT" in *_ol_worker_preview*) return 0 ;; esac
  _OSRC_CALLER_EXIT="${_OSRC_CALLER_EXIT:+$_OSRC_CALLER_EXIT; }( _ol_worker_preview ) >&2 2>/dev/null || true"
  case "$(trap -p EXIT)" in
    *_osrc_engine_exit*) ;;
    *) _OSRC_ARMED_LVL="${BASH_SUBSHELL:-0}"; trap '_osrc_rc=$?; _osrc_engine_exit; exit "$_osrc_rc"' EXIT ;;
  esac
}

_ol_worker_preview() {
  local id="${OSRC_WORKER_ID:-}" dir status="" file cursor reader="" last="" end mode=preview
  case "$id" in .|..) return 0 ;; esac
  _osrc_lane_id_ok "$id" || return 0
  dir="$OSRC_JOBS/$id"
  file="$OSRC_HOME/msgs/$id.jsonl"
  [ -s "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] || return 0
  # A job has one cursor. The writer appends compact records in id order.
  # A matching final id avoids both the process walk and JSON parsing.
  cursor="$OSRC_HOME/msgs/$id.read"
  if [ -f "$cursor" ] && [ ! -L "$cursor" ] && read -r -n 160 reader last < "$cursor" && [ "$reader" = "$id" ]; then
    case "$last" in ''|*[!0-9]*) ;; *)
      end="$(tail -c 32768 "$file")"
      case "${end##*$'\n'}" in '{"id":'"$last",*) return 0 ;; esac ;;
    esac
  fi
  [ -f "$dir/status" ] && [ ! -L "$dir" ] || return 0
  IFS= read -r status < "$dir/status" || [ -n "$status" ] || return 0
  case "$status" in running|'stalled?'|'exploring?'|no-progress-writes) ;; *) return 0 ;; esac
  if [ "${OSRC_PLATFORM:-}" = windows ] || [ -z "$(ps -o ppid= -p $$ 2>/dev/null | tr -d '[:space:]')" ]; then
    mode=preview-here
  else
    _osrc_lane_self worker && [ "$_OL_SELF_KIND" = lane ] && [ "$_OL_SELF" = "$id" ] || return 0
  fi
  _ol_mail_render "$id" "$mode"
}

_ol_job_over() {
  local status=""
  case "$1" in .|..) return 1 ;; esac
  _osrc_lane_id_ok "$1" && [ -f "$OSRC_JOBS/$1/status" ] || return 1
  IFS= read -r status < "$OSRC_JOBS/$1/status" || [ -n "$status" ] || return 1
  _osrc_job_ended "$status"
}

_ol_mail_render() {
  _osrc_lane_id_ok "$1" && [ -s "$OSRC_HOME/msgs/$1.jsonl" ] || return 0
  python3 -I "${BASH_SOURCE[0]%/*}/worker_mail.py" "$OSRC_HOME/msgs" "$1" "$2" 2>/dev/null || true
}

_ol_ended_mail() {
  _osrc_lane_id_ok "${1:-}" && [ -s "$OSRC_HOME/msgs/$1.jsonl" ] && _ol_job_over "$1" || return 0
  _ol_mail_render "$1" count
}
