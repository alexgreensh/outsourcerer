# shellcheck shell=bash
# Display only. A request can label a row but cannot establish execution.
_OSRC_MODEL_LABEL_JQ='
  def shown_model:
    def known: strings | select(.!="" and .!="unknown" and .!="?");
    (.observed_model | known) //
    (first((.requested_model, .model, .resolved_model, .actual_model) | known) | "requested " + .) // "";
  def model_label: (shown_model | select(.!="")) // .lane // "-";
  def card_model:
    shown_model | gsub("[\u0000-\u001f\u007f-\u009f]"; " ")
    | if length > 48 then .[:45] + "..." else . end;
  # A session logs one row per event. Use the last model proven, else the last one requested.
  def events_model:
    ([.[] | {observed_model} | card_model | select(.!="")] | last) //
    ([.[] | card_model | select(.!="")] | last) // "";
'
# Keep the route (actual_model) separate from what the vehicle reported.
_model_proof() {
  local want="$1" seen="${2:-unknown}" source="$3" state=unknown jd="${OSRC_JOB_DIR:-}"
  if [ "$seen" != unknown ]; then
    state=match
    [ "$want" = "$seen" ] || state=mismatch
    if [ "$source" = "agy init + usage" ] && [ -n "${4:-}" ] && [ "$seen" = "$want-$4" ]; then state=match; fi
    if [ "$source" = modelUsage ]; then
      # Two names for the requested model are still a match. Only a foreign model makes a run mixed.
      state=match
      if [ -n "${4:-}" ]; then
        state=mismatch
        case "$seen" in *" "*) state=mixed ;; esac
      fi
    fi
  fi
  _proof_seen="$seen"; _proof_state="$state"
  case "$source:$state" in
    modelUsage:*) ;;
    *:mismatch|*:mixed) printf '>>> [WARNING MODEL DRIFT] requested %s, observed %s (%s).\n' "$want" "$seen" "$source" >&2 ;;
    *) printf '>>> [receipt] observed model %s (%s).\n' "$seen" "$source" >&2 ;;
  esac
  [ "${_job_child:-0}" = 1 ] && [ -n "$jd" ] && [ "${jd%/*}" = "$OSRC_JOBS" ] || return 0
  _osrc_id_ok "${jd##*/}" && [ -f "$jd/meta.json" ] || return 0
  _osrc_jq_set "$jd/meta.json" --arg m "$seen" --arg s "$state" --arg w "$want" --arg src "$source" \
    '.observed_model=$m | .model_check=$s | .model_target=$w | .model_source=$src' ||
    printf '>>> [WARNING] Could not save model evidence.\n' >&2
}

# Use the same launch path on the effort retry. Never repeat a task to get proof.
_agy_attempt() {
  local _AGY_ACTIVE_PROOF="" rc=0 seen="" statuses
  if have python3 && env "${AGY_ENV_ARGS[@]}" agy --help 2>&1 | grep -E -- '--output-format.*stream-json' >/dev/null &&
     _AGY_ACTIVE_PROOF="$(mktemp "${_aerr}.proof.XXXXXX")"; then
    _keycard_exec agy env "${AGY_ENV_ARGS[@]}" agy -p "$wrapped" ${AGY_TRUST_FLAGS[@]+"${AGY_TRUST_FLAGS[@]}"} ${aflag[@]+"${aflag[@]}"} --model "$atok" ${aeffflag[@]+"${aeffflag[@]}"} \
      --print-timeout "$_await" --output-format stream-json 2>>"$_aerr" |
      python3 -I "${BASH_SOURCE[0]%/*}/agy-proof.py" 3>"$_AGY_ACTIVE_PROOF" 4>>"$_aerr"
    statuses=("${PIPESTATUS[@]}")
    rc="${statuses[0]}"; [ "$rc" != 0 ] || rc="${statuses[1]}"
    seen="$(cat "$_AGY_ACTIVE_PROOF")"; rm -f "$_AGY_ACTIVE_PROOF"
  else
    _keycard_exec agy env "${AGY_ENV_ARGS[@]}" agy -p "$wrapped" ${AGY_TRUST_FLAGS[@]+"${AGY_TRUST_FLAGS[@]}"} ${aflag[@]+"${aflag[@]}"} --model "$atok" ${aeffflag[@]+"${aeffflag[@]}"} \
      --print-timeout "$_await" 2>"$_aerr" || rc=$?
  fi
  [ ! -s "$_aerr" ] || cat "$_aerr" >&2
  if [ -n "$seen" ]; then _model_proof "$atok" "$seen" 'agy init + usage' "${aeffflag[1]:-}"
  else _model_proof "$atok" unknown 'no agy model evidence'; fi
  return "$rc"
}

_cc_usage_models() {
  local filter='
    .modelUsage | objects | to_entries
    | map(if (.value|type)=="object" and (.key|test("^[A-Za-z0-9._:/+-]+(\\[[A-Za-z0-9]+\\])?\\z"))
          then .key else "?" end) | sort | join(" ")'
  if [ -f "$1" ]; then jq -er "$filter" "$1" 2>/dev/null
  else jq -er "$filter" <<<"$1" 2>/dev/null; fi
}

_cc_unknown_usage() {
  _model_proof "$1" unknown modelUsage
  printf '>>> [WARNING] observed model unknown. Unreadable modelUsage entry (?), billed IDs: %s.\n' "$2" >&2
}

_cc_stream_proof() {
  local log="${OSRC_JOB_DIR:-}/out.log" row
  [ "${_job_child:-0}" = 1 ] && [ -s "$log" ] || return 0
  row="$(tail -c "+$((${_proof_offset:-0} + 1))" "$log" |
    jq -Rc 'fromjson? | objects | select(.type=="result") | {modelUsage}' | tail -1)"
  if [ -n "$row" ]; then _cc_verify_model "$1" "$row" || return 0; fi
}
