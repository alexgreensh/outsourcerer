# shellcheck shell=bash
_OSRC_QUIET_SCRIPT="${BASH_SOURCE[0]%/*}/quiet_jobs.py"
_quiet_job() {
  python3 -I -S -B "$_OSRC_QUIET_SCRIPT" "$OSRC_HOME" "$@" 2>/dev/null || :
}

_obligation_recover_stranded() {
  local oid sid rows failed=0
  rows="$(set -o pipefail; _state_jsonl_read "$OSRC_OBLIGATIONS" | jq -r -s '
    sort_by(.ts) | group_by(.obligation_id)[] | last | select(.state=="typing_started")
    | [.obligation_id,.session_id] | @tsv')" || return 1
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r oid sid; do
    [ -n "$oid" ] && [ -n "$sid" ] && _obligation_delivery_unknown "$oid" "$sid" || failed=1
  done <<< "$rows"
  return "$failed"
}

_quiet_warning() { _quiet_job warning; }

_quiet_run() {
  # The beacon's EXIT trap still needs its own token if interrupted mid-check.
  local _quiet_name="$1" _quiet_interval="$2" _quiet_token _quiet_rc=0 _quiet_result="nothing found" _quiet_failed=""
  shift 2
  _quiet_token="$(_quiet_job start "$_quiet_name" "$_quiet_interval" "${_quiet_timeout:-$_quiet_interval}")"
  "$@" || _quiet_rc=$?
  [ "$_quiet_rc" = 0 ] || _quiet_result=failed
  [ -z "$_quiet_failed" ] || _quiet_result="failed: ${_quiet_failed# }"
  [ -z "$_quiet_token" ] || _quiet_job finish "$_quiet_name" "$_quiet_token" "$_quiet_result"
  return "$_quiet_rc"
}

_quiet_beacon_checks() {
  _loop_tick || _quiet_failed="${_quiet_failed:-} delegates"
  _survival_tick >/dev/null 2>&1 || _quiet_failed="${_quiet_failed:-} survival"
  [ ! -d "$OSRC_HOME/sendq/.fleet" ] || _main_locked tick >/dev/null 2>&1 || [ "$?" = 75 ] || _quiet_failed="${_quiet_failed:-} fleet-queue"
  _obligation_recover_stranded >/dev/null 2>&1 || _quiet_failed="${_quiet_failed:-} obligations"
}

# Each manifest entry may need an open-file probe and a second check before reclaim.
_quiet_scan_limit() {
  local n=0 seconds="${OSRC_CLEANUP_LSOF_TIMEOUT:-25}"
  [ ! -f "$OSRC_HOME/created.jsonl" ] || n="$(wc -l < "$OSRC_HOME/created.jsonl")"
  case "$seconds" in ''|*[!0-9]*) seconds=25 ;; esac
  echo $(( 2 * (n + 1) * 10#$seconds ))
}
