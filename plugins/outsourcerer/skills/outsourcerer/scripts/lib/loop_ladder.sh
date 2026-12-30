# Called inside cmd_loop_escalate. The receipt and the next rung have one commit point.
_loop_ladder() {
  LOOP_OWNER="$_loop_owner" LOOP_LEDGER="${OSRC_LEDGER:-$OSRC_HOME/ledger.jsonl}" \
    python3 -I "$_OSRC_FACTORY_DIR/lib/loop_ladder.py" "$ldir" "$@"
}

_loop_ladder_resume() {
  [ "$#" = 0 ] || die "loop resume: the ladder, check and budget are fixed. Use only the id and optional --spend-ok"
  local position
  position="$(_loop_ladder inspect)" || die "loop resume: cannot load the saved ladder"
  read -r _approved_rung _pending_attempt <<< "$position"
  # Preserve trailing newlines through command substitution.
  task="$(_loop_meta_get "$ldir" task; printf .)"; task="${task%.}"
  check="$(_loop_meta_get "$ldir" check; printf .)"; check="${check%.}"
  ladder_arg="$(_loop_meta_get "$ldir" ladder)"
  _exclude_refuse "$ladder_arg" "loop resume"
  max="$(_loop_meta_get "$ldir" max)"
  maxmin="$(_loop_meta_get "$ldir" max-minutes)"
  pertier="$(_loop_meta_get "$ldir" per-tier)"
  _keycard_loop_restore
  verb="$(_loop_meta_get "$ldir" verb)"
  _t0="$(_loop_meta_get "$ldir" started)"
  local cap caps
  cap="$(_loop_meta_get "$ldir" cash)" || die "loop resume: missing cash limit"
  [ -z "${OSRC_CASH_CAP:-}" ] || [ "$OSRC_CASH_CAP" = "$cap" ] || die "loop resume: cash limit is fixed"
  OSRC_CASH_CAP="$cap"
  caps="$(_loop_meta_get "$ldir" caps)" || die "loop resume: unreadable lane caps"
  OSRC_CAPS="${caps:+$caps }${OSRC_CAPS:-}"
  case "$_t0" in ''|*[!0-9]*) die "loop resume: missing start time" ;; esac
}

_loop_ladder_open() {
  if [ -z "$lid" ]; then
    lid="$(_new_job_id)"; ldir="$OSRC_HOME/loops/$lid"
    _mkdir_private "$ldir" || die "loop escalate: cannot create loop directory"
    type _osrc_created_record >/dev/null 2>&1 && _osrc_created_record "$ldir" loop "$lid" "" || true
    _t0=$(date +%s)
    _loop_meta_write "$ldir" env_grant "$_KEYCARD" shape escalate task "$task" check "$check" ladder "$_ladcsv" max "$max" \
      max-minutes "$maxmin" per-tier "$pertier" verb "$verb" started "$_t0" \
      cash "${OSRC_CASH_CAP:-}" caps "${OSRC_CAPS:-}" || die "loop escalate: cannot save settings"
    _loop_ladder init "$_rep" || die "loop escalate: cannot freeze ladder"
  fi
  _loop_claim "$ldir" || die "loop escalate: already running or cannot claim loop"
  local pos fb phase pending_output=""
  if [ "$_pending_attempt" -gt 0 ] && [ -f "$ldir/check-$_pending_attempt.out" ]; then
    pending_output="$(cat "$ldir/check-$_pending_attempt.out")" || die "loop resume: cannot read pending check"
  fi
  pos="$(printf '%s' "$pending_output" | _check_signature | _loop_ladder load "$_rep" "$check" "$task")" || die "loop escalate: cannot restore ladder"
  read -r last_attempt rung fb phase <<< "$pos"
  attempt=$(( last_attempt + 1 ))
  case "$phase" in
    passed) state="success"; rung=$nrung ;;
    exhausted) state="blocked" ;;
  esac
  if [ "$fb" -gt 0 ]; then feedback="$(cat "$ldir/check-$fb.out")" || die "loop resume: missing check output"; fi
}

_loop_ladder_launch() {
  local billing left flag=""
  billing="$(osrc_lane_billing "${RLANES[$rung]}" "${RIDS[$rung]}" 2>/dev/null)" || billing=unknown
  left="$(_loop_ladder reserve "$attempt" "$rung" "$billing")" || die "loop escalate: cannot reserve attempt"
  case "$left" in
    expired)
      state="max_time"; last_attempt=$(( attempt - 1 )); printf '%s\n' "$last_attempt" > "$ldir/attempt"
      return 1 ;;
    spent|unpriced)
      echo "[loop escalate] cash budget $left, refusing another attempt" >&2
      state="blocked"; last_attempt=$(( attempt - 1 )); printf '%s\n' "$last_attempt" > "$ldir/attempt"
      return 1 ;;
  esac
  if [ -n "${_ladder_id:-}" ]; then
    # A new yes on resume covers only the current rung.
    if [ "$rung" = "$_approved_rung" ] && [ "${OSRC_SPEND_OK:-0}" = 1 ]; then flag=--spend-ok; fi
  else
    flag="$(_osrc_escalate_spend_ok "$rung")"
  fi
  OSRC_CASH_CAP="$left" _loop_delegate ${flag:+"$flag"} "$verb" ${_KEYCARD:+--with "env=$_KEYCARD"} -m "${RUNGS[$rung]}" "$aprompt"
  if _osrc_loop_needs_approval escalate "$lid" "$ldir" "$attempt" "$(_osrc_q "$0") --spend-ok loop resume $(printf %q "$lid")"; then
    _loop_ladder refused || die "loop escalate: cannot release unused attempt"
    state="needs-approval"; last_attempt=$(( attempt - 1 )); return 1
  fi
  return 0
}
