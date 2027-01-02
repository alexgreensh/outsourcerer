# lib/outcome_map.sh — how an ending becomes an outcome row. An ending that is not the provider's
# fault (operator cancel, outside kill, print timeout, our own route refusal) never says
# provider_error. Nothing here feeds learning: only passed/failed/reverted do.

# _status_to_outcome <job-status> <exit-code> -> "outcome<TAB>reason". THE anti-poisoning gate:
# infra/consent/permission/provider failures map to blocked/abandoned, NEVER a learnable `failed`,
# and a checkless success is completed_unverified (not `passed`).
_status_to_outcome() {
  local st="$1" sc="${2:-0}" oc rsn=""
  case "$st" in
    done|'done?')       oc=completed_unverified ;;   # done?: exit 0 without OSRC::DONE is a checkless success
    permission-blocked) oc=blocked;   rsn=permission_denied ;;
    blocked)            oc=blocked ;;
    timeout)            oc=abandoned; rsn=timeout ;;
    wedged)             oc=abandoned; rsn=watchdog ;;
    interrupted)        oc=abandoned; rsn=user_cancelled ;;
    canceled)           oc=abandoned; rsn=user_cancelled ;;   # operator `cancel`, whatever rc the kill left
    failed)             oc=blocked;   rsn=provider_error ;;
    *)                  if [ "${sc:-0}" -eq 0 ] 2>/dev/null; then oc=completed_unverified; else oc=blocked; rsn=provider_error; fi ;;
  esac
  printf '%s\t%s' "$oc" "$rsn"
}

_OSRC_ROUTE_REFUSED_RE='^ERROR: \[route-refused\] '
# Observed verbatim: AGY_ERROR: {"short_error":"print timeout after 5m0s ...","status":"DEADLINE_EXCEEDED",...,"reason":"print_timeout"}
_OSRC_AGY_PRINT_TIMEOUT_RE='^AGY_ERROR: \{.*"reason":"print_timeout"'

# A lane refusing a verb it cannot run safely. Same exit 1 as die; the prefix lets a refusal that
# dies inside a background child be told apart from a provider failure.
_route_refuse() { echo "ERROR: [route-refused] $*" >&2; exit 1; }

# _outcome_refine_job <job-dir> <status> <rc> <outcome> <reason> -> "outcome<TAB>reason", using only
# THIS job's own files. A `canceled:*` reason file wins over a failure status the kill race left,
# never over a finished job (a cancel that missed: seen live, a job canceled at launch that still printed DONE).
# rc 143/137 with no cancel record is a kill from outside the job, not the provider.
_outcome_refine_job() {
  local jd="$1" st="$2" sc="${3:-0}" oc="$4" rsn="$5" why
  why="$(cat "$jd/reason" 2>/dev/null || true)"
  [ "$why" = "empty-output" ] && rsn="empty-output"
  case "$oc:$why" in completed_unverified:*) ;; *:canceled:*) printf 'abandoned\tuser_cancelled'; return 0 ;; esac
  if [ "$rsn" = "provider_error" ]; then
    if grep -qE "$_OSRC_ROUTE_REFUSED_RE" "$jd/out.log" 2>/dev/null; then oc=blocked; rsn=refused
    elif grep -qE "$_OSRC_AGY_PRINT_TIMEOUT_RE" "$jd/out.log" 2>/dev/null; then oc=abandoned; rsn=timeout
    elif [ "$st" = failed ] && { [ "$sc" = 143 ] || [ "$sc" = 137 ]; }; then oc=abandoned; rsn=external_kill
    elif grep -q 'devin TLS handshake failed against a local proxy' "$jd/out.log" 2>/dev/null; then rsn=proxy_tls
    elif [ -n "${_DEVIN_FREE_RATE_LIMIT_MARKER_RE:-}" ] && grep -qE "$_DEVIN_FREE_RATE_LIMIT_MARKER_RE" "$jd/out.log" 2>/dev/null; then rsn=rate_limited   # marker only: quoted prose never relabels
    fi
  fi
  printf '%s\t%s' "$oc" "$rsn"
}

# _record_job_outcome <job-id> <job-dir> <rc> <lane> <model>: run_job's outcome row, correlated by
# run_id = job id. Every field is passed explicitly (record_ledger no longer exports them).
_record_job_outcome() {
  local id="$1" jd="$2" sc="${3:-0}" st m
  st="$(_reconcile_status "$id" 2>/dev/null || cat "$jd/status" 2>/dev/null || echo '?')"
  m="$(_status_to_outcome "$st" "$sc")"; m="$(_outcome_refine_job "$jd" "$st" "$sc" "${m%%$'\t'*}" "${m#*$'\t'}")"
  record_outcome "${m%%$'\t'*}" "${m#*$'\t'}" "" "$id" "$4" "$5" "${OSRC_TASK_CLASS:-}" "$(_repo_key)"
  if [ -d "$jd" ] && declare -F _verdict_job >/dev/null; then _verdict_job "$id" flush; fi
}

# _session_outcome_map <why> <done-state> -> "outcome<TAB>reason". A stop with no done contract is
# `unknown`: nothing says whether the session finished. A launch that never came up is `blocked`
# with no reason, since we can't tell whose fault it was.
_session_outcome_map() {
  case "$1:$2" in done:*|*:done) printf 'completed_unverified\t'; return 0 ;; esac   # why=done: supervise saw a hand-in
  case "$1" in *-failed) printf 'blocked\t'; return 0 ;; esac
  case "$2" in not-done) printf 'abandoned\tuser_cancelled' ;; *) printf 'unknown\t' ;; esac
}

# _session_outcome_record <session> <why>: ONE outcome row per session run, keyed by the session's
# latest `start` event, so a stop after a recorded done never writes a second row and a relaunch is
# a new run. run_id is a cksum: session names derive from the launch dir, and no path text goes in.
_session_outcome_record() {
  local sess="$1" why="${2:-ended}" st ts ds m rid
  [ -n "$sess" ] && have jq || return 0
  st="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" 2>/dev/null | jq -cs --arg s "$sess" \
    '[.[] | select(.session_id == $s and .event == "start")] | sort_by(.ts // "") | last // empty' 2>/dev/null)"
  ts="$(printf '%s' "$st" | jq -r '.ts // empty' 2>/dev/null)"
  [ -n "$ts" ] || return 0
  rid="sess-$(printf '%s|%s' "$sess" "$ts" | cksum | awk '{print $1}')"
  # shellcheck disable=SC2046
  grep -qF "\"run_id\":\"$rid\"" $(_outcomes_files) /dev/null 2>/dev/null && return 0
  ds="$(type osrc_done_state >/dev/null 2>&1 && osrc_done_state "$sess" 2>/dev/null)"
  m="$(_session_outcome_map "$why" "${ds%% *}")"
  record_outcome "${m%%$'\t'*}" "${m#*$'\t'}" "" "$rid" \
    "$(printf '%s' "$st" | jq -r '.provider // empty')" "$(printf '%s' "$st" | jq -r '.resolved_model // .model // empty')" \
    session "$(_repo_key)"
}
