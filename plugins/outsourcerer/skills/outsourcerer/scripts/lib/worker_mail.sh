# shellcheck shell=bash
# Only an actual worker may see automatic previews. The launcher sets OSRC_WORKER_ID, which is
# a cheap hint and never proof: a worker's environment leaks into whatever it starts. At exit the
# nearest ancestor must match. Where processes are hidden (the Codex sandbox) or cannot be
# followed (Windows), the current folder must be inside that job's own folder.
_ol_arm_preview() {
  local arg
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --osrc-pinned-route) [ "$#" -ge 3 ] || return 0; shift 3 ;;
      --osrc-*) return 0 ;;   # the launch of the worker itself, which needs the name
      --provider|--account|--cap|--cash-cap|--token-cap) [ "$#" -ge 2 ] || break; shift 2 ;;
      --spend-ok|--cloud-ack|--cap=*|--cash-cap=*|--token-cap=*) shift ;;
      *) break ;;
    esac
  done
  # A helper that outlives the worker is not the worker. Only the command counts: a task may start with __.
  case "${1:-}" in __*) unset OSRC_WORKER_ID; return 0 ;; esac
  for arg in "$@"; do
    case "$arg" in --json|--json=*|--jsonl|--osrc-*) return 0 ;; esac
  done
  case "${1:-}:${2:-}" in
    hub:export|hub:limits|tap:run|watcher:run|lane:msg-*|lane:inbox|lane:events|supervise:*|stop-guard:*) return 0 ;;
  esac
  # The engine's exit handler prints the mail after its own cleanup and before a caller's handler,
  # which may exit or delete the mailbox. Commands that add their own cleanup keep that handler.
  _OSRC_WORKER_PREVIEW=1
  [ "${BASH_SUBSHELL:-0}" -eq 0 ] || return 0   # the engine's exit handler only runs at the top
  case "$(trap -p EXIT)" in
    *_osrc_engine_exit*) ;;
    ''|*with-mcp*) _OSRC_CALLER_EXIT=""   # nothing armed, or a handler its caller has since removed
      _OSRC_ARMED_LVL="${BASH_SUBSHELL:-0}"; trap '_osrc_rc=$?; _osrc_engine_exit; exit "$_osrc_rc"' EXIT ;;
    *) _osrc_exit_chain _osrc_engine_exit ;;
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
