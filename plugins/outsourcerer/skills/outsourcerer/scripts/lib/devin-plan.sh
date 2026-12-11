# =============================================================================
# lib/devin-plan.sh — Devin Free plan: fall back, remember, skip up front (#95)
#
# On a Devin Free plan the devin CLI refuses glm-5.2 / swe-2-high / swe-2-flash-high /
# swe-2-flash-medium with "Error: Upgrade to Pro to access this model", while swe-2-flash and
# the CLI default (no --model) run. lib/devin-free.sh DETECTS that refusal; this lib acts on it:
#   1. fallback: an UNPINNED job refused on the plan tier retries ONCE on a model the Free plan
#      serves (swe-2-flash) and says so in one line. A user-pinned -m (or a bg
#      pinned route) is never swapped: it fails with the tier message and the working alternative.
#   2. memory: the refusal records "Devin plan: Free" in the dv posture store (dv.plan). While the
#      record is fresh, the lane default, the offline fallback, the health-probe pick, the
#      plan-included label and the advise pool skip the Pro-only ids up front, and a pinned
#      Pro-only -m is refused before a doomed attempt. The record expires after
#      OSRC_DEVIN_PLAN_TTL seconds (default 1 day) so an upgrade is noticed, and doctor re-probes
#      the Pro-only model every run: an answer clears the record at once.
# Spend is untouched: the fallback id goes through the same spend gate as any launch.
# =============================================================================

# Observed Pro-only ids on the Free plan (#95), lowercase. A model Devin refuses later joins the
# record's own list, so a re-tiered id is learned without a code change.
_DEVIN_PLAN_PRO_ONLY=" glm-5.2 glm-5-2 z-ai/glm-5.2 swe-2-high swe-2-flash-high swe-2-flash-medium "
_DEVIN_PLAN_FREE_MODEL="swe-2-flash"

# _devin_plan_read -> sets _DVP_TS (epoch) and _DVP_REFUSED (space-padded ids) from a FRESH Free
# record; rc1 when there is none, it is malformed, or it is older than the TTL.
_devin_plan_read() {
  _DVP_TS=""; _DVP_REFUSED=" "
  local rec tier ts rest ttl now
  rec="$(_posture_get dv plan 2>/dev/null)" || return 1
  read -r tier ts rest <<<"$rec"
  [ "$tier" = free ] || return 1
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  ttl="${OSRC_DEVIN_PLAN_TTL:-86400}"; case "$ttl" in ''|*[!0-9]*) ttl=86400 ;; esac
  now="$(date +%s)"
  [ $((now - ts)) -lt "$ttl" ] || return 1
  _DVP_TS="$ts"; _DVP_REFUSED=" $rest "
}

# _devin_plan_free -> rc0 while a fresh "Devin plan: Free" record exists.
_devin_plan_free() { _devin_plan_read; }

# _devin_plan_record_free <refused-model> -> write/refresh the Free record, adding the model.
_devin_plan_record_free() {
  local m; m="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  _devin_plan_read || _DVP_REFUSED=" "
  case "$m" in ''|*[!a-z0-9._/-]*) ;; *) case "$_DVP_REFUSED" in *" $m "*) ;; *) _DVP_REFUSED="$_DVP_REFUSED$m " ;; esac ;; esac
  local list; list="$(printf '%s' "$_DVP_REFUSED" | tr -s ' ' | sed -E 's/^ //; s/ $//')"
  _posture_set dv plan "free $(date +%s)${list:+ $list}"
}

# _devin_plan_clear -> drop the record (doctor saw a Pro-only model answer).
_devin_plan_clear() { rm -f "$OSRC_POSTURE_DIR/dv.plan" 2>/dev/null; return 0; }

# _devin_plan_pro_only <id> [observed] -> rc0 when a fresh Free record says this plan cannot run <id>.
# Default: the #95 table plus every id this machine saw refused (our own defaults, advise, probes).
# "observed": the #95 table only. Refusing a user's pinned -m before launch, or relabelling a model,
# takes the published evidence, not one refusal of an id that may have been re-tiered since.
_devin_plan_pro_only() {
  local m; m="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  [ -n "$m" ] && _devin_plan_read || return 1
  [ "${2:-}" = observed ] && _DVP_REFUSED=" "
  case "$_DEVIN_PLAN_PRO_ONLY$_DVP_REFUSED" in *" $m "*) return 0 ;; esac
  return 1
}

# _devin_plan_free_ids <catalog-free-ids...> -> the ids a recorded Free plan can run: Pro-only ids
# dropped, and family ids too when the list holds one of their variants (Devin resolves a bare
# family such as swe-2 to swe-2-high, which the Free plan refuses).
_devin_plan_free_ids() {
  local c o all=" $* "
  for c in "$@"; do
    _devin_plan_pro_only "$c" && continue
    case "$all" in *" $c-"*) continue ;; esac
    o="$o$c "
  done
  printf '%s' "$o"
}

# _devin_plan_fallback_model -> prints the Free-plan model to retry on: swe-2-flash. rc1 when it is
# excluded or was itself refused. The CLI default (no --model) is NOT retried automatically: every
# launcher passes --model (an empty one fails at launch), and the spend gate cannot price a model it
# cannot name, so that alternative is named in the message for the user to run instead.
_devin_plan_fallback_model() {
  local f="$_DEVIN_PLAN_FREE_MODEL"
  _model_excluded "$f" 2>/dev/null && return 1
  _devin_plan_read || _DVP_REFUSED=" "
  case "$_DVP_REFUSED" in *" $f "*) return 1 ;; esac
  printf '%s' "$f"
}

# _devin_plan_pinned -> rc0 when the user chose the model: -m on this command, or a bg pinned route.
_devin_plan_pinned() { [ "${MODEL_EXPLICIT:-0}" = 1 ] || [ -n "${_OSRC_PIN_DISP:-}" ]; }

# _devin_plan_alt_hint -> the "what works on Free" clause shared by every pinned-model message.
_devin_plan_alt_hint() {
  printf 'On the Devin Free plan %s runs (so does the Devin CLI default, no -m): re-run with -m %s, or upgrade at https://devin.ai/pricing.' "$_DEVIN_PLAN_FREE_MODEL" "$_DEVIN_PLAN_FREE_MODEL"
}

# _devin_plan_pinned_guard <model> -> dies BEFORE launch when a pinned model is Pro-only on a
# recorded Free plan: the attempt would only be refused again. Unpinned ids never reach here as
# Pro-only (the default picker skips them). Called from _devin_guard_before_delegation.
_devin_plan_pinned_guard() {
  _devin_plan_pinned && _devin_plan_pro_only "${1:-}" observed || return 0
  die "Devin plan: Free (recorded from Devin's own \"Upgrade to Pro\" refusal) and \"${1:-}\" needs Pro, so this launch would be refused. You pinned -m, so Outsourcerer does not swap it. $(_devin_plan_alt_hint) Upgraded already? Run: $0 doctor (re-probes and clears the record)."
}

# _devin_plan_tier_retry -> after a plan-tier refusal inside delegate(): record the Free plan and,
# for an unpinned job, retry ONCE on the Free-plan model. Reads and writes delegate()'s locals by
# dynamic scope (rc, MODEL, _dverr, perm, sbx, prompt, _dv_free), the way _fb_rebuild_argv does.
_devin_plan_tier_retry() {
  [ -z "${_OSRC_DV_PLAN_RETRIED:-}" ] || return 0
  _devin_plan_pinned && return 0
  local fb; fb="$(_devin_plan_fallback_model)" || return 0
  _OSRC_DV_PLAN_RETRIED=1
  _osrc_spend_gate dv "$fb" devin "Devin Free-plan fallback after \"$MODEL\" was refused on the plan tier"
  local was="$MODEL"; MODEL="$fb"; rc=0
  [ -n "$_dverr" ] && : > "$_dverr"
  _osrc_dv_job "$_dverr" "$perm" ${sbx[@]+"${sbx[@]}"} -- "$prompt" || rc=$?
  _dv_free=0; _devin_is_free_model "$MODEL" && ! _osrc_gate_paid dv && _dv_free=1
  if [ "$rc" -ne 0 ] && [ -n "$_dverr" ] && _devin_plan_tier_refusal "$_dverr"; then
    _devin_plan_record_free "$fb"
    printf '>>> [plan-tier] the Free-plan fallback "%s" was refused too (%s). Not retrying again: check which models your plan includes with '"'"'devin models list'"'"'.\n' "$MODEL" "$(_devin_plan_tier_line "$_dverr")" >&2
  fi
  [ "$rc" -eq 0 ] && printf '>>> [plan-tier] fallback "%s" finished OK in place of "%s".\n' "$MODEL" "$was" >&2
  return 0
}

# _devin_plan_pool_filter -> stdin advise rows (alias|resolved|lane|tier) to stdout, minus dv rows
# whose resolved id is Pro-only on a recorded Free plan. Passes everything through otherwise.
_devin_plan_pool_filter() {
  if ! _devin_plan_read; then cat; return 0; fi
  awk -F'|' -v skip="$_DEVIN_PLAN_PRO_ONLY$_DVP_REFUSED" '
    ($3 == "dv" || $3 == "devin") && index(skip, " " tolower($2) " ") { next } { print }'
}

# _devin_doctor_plan_tier <probe-text> -> doctor saw the plan-tier refusal: record it and say what
# the plan is, which models need Pro and what Outsourcerer uses instead.
_devin_doctor_plan_tier() {
  local probe; probe="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_probe_pick "${OSRC_DEVIN_PROBE_MODEL:-glm-5-2}" 2>/dev/null)"
  _devin_plan_record_free "${probe:-glm-5-2}"
  local fb; fb="$(_devin_plan_fallback_model)" || fb="nothing automatically (swe-2-flash is excluded or refused; the Devin CLI default, no -m, may still run)"
  echo "  Devin plan: Free, glm-5.2 / swe-2-high need Pro; using $fb"
  echo "    remembered for $(_fmt_secs_human "${OSRC_DEVIN_PLAN_TTL:-86400}" 2>/dev/null || echo 1d) (OSRC_DEVIN_PLAN_TTL); doctor re-probes every run, so an upgrade clears it at once"
}

# _devin_doctor_plan_up -> doctor's probe answered: when the probe ran a Pro-only id, the plan is
# not Free any more, so a stale record must not keep skipping Pro models.
_devin_doctor_plan_up() {
  local probe; probe="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_probe_pick "${OSRC_DEVIN_PROBE_MODEL:-glm-5-2}" 2>/dev/null)"
  case "$_DEVIN_PLAN_PRO_ONLY" in *" $(printf '%s' "$probe" | tr '[:upper:]' '[:lower:]') "*) ;; *) return 0 ;; esac
  [ -f "$OSRC_POSTURE_DIR/dv.plan" ] || return 0
  _devin_plan_clear
  echo "  Devin plan: $probe answered, so the plan serves Pro models; cleared the recorded Free plan"
}
