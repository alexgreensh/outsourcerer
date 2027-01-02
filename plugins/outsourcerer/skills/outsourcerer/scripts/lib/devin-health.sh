# lib/devin-health.sh: doctor's Devin section. The health probe is a real request sent without asking,
# so it goes only to a model proven Free (_devin_probe_pick, lib/devin-free.sh); with no proof it is
# skipped and the section says so.

# _devin_doctor_health <offline 0|1> <logged-in 0|1>
_devin_doctor_health() {
  local _doff="$1" _dauth="$2" _dpt="" _drc=0 _dstate="" _du="" _durc=0 _dpick="" _dhelp=""
  # Free-model health and the paid ACU quota are independent states. Only a timed-out real request
  # earns the GENUINELY DOWN verdict.
  if [ "$_doff" = "1" ]; then
    echo "  Devin free model: probe skipped (OSRC_DOCTOR_OFFLINE)"
    echo "  Devin paid tier: usage check skipped (OSRC_DOCTOR_OFFLINE); free tier remains separate"
    return 0
  fi
  if [ "$_dauth" != "1" ]; then
    echo "  Devin free model: UNCONFIRMED — bounded auth status did not report logged in"
    echo "  Devin paid tier: unknown; free-tier availability was not inferred from quota text"
    return 0
  fi
  # One lookup in this shell, so the probe, its label and the messages below share one catalog read.
  _devin_free_ids_get || true
  if ! _dpick="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_probe_pick "${OSRC_DEVIN_PROBE_MODEL:-}")"; then
    echo "  Devin free probe: skipped (no model is both proven Free and off your exclude list, so a probe could bill)"; _dstate=skipped
  elif [ -n "${OSRC_DEVIN_PROBE_MODEL:-}" ] && [ "$_dpick" != "$OSRC_DEVIN_PROBE_MODEL" ]; then
    echo "  Devin free probe: using $_dpick ($OSRC_DEVIN_PROBE_MODEL is excluded or not proven Free)"
  fi
  if [ "$_dstate" != skipped ]; then
    _dpt="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_free_probe 2>&1)" || _drc=$?
    _dstate="$(_devin_probe_classify "$_drc" "$_dpt" "$_dpick")"
  fi
  case "$_dstate" in
    skipped) : ;;
    up)
      _lane_down_clear dv; _devin_doctor_plan_up   # an authoritative answer drops an unexpired down marker, and a Free-plan record once a Pro-only probe answers
      echo "  Devin free model: UP — $_dpick probe answered within ${OSRC_DEVIN_PROBE_SECS:-30}s" ;;
    paid-tier-exhausted)
      echo "  Devin free model: NOT MARKED DOWN — probe returned a paid-tier quota signal, which cannot gate $_dpick"
      echo "  Devin paid tier: EXHAUSTED; Free models: $(_live_free_names)" ;;
    down-timeout)
      _lane_down_mark dv   # the dispatch gate skips a marked lane
      echo "  Devin free model: GENUINELY DOWN — $_dpick probe timed out after ${OSRC_DEVIN_PROBE_SECS:-30}s after orphan reap preflight" ;;
    free-rate-limited) _devin_doctor_rate_limited "$_dpt" ;;
    plan-upgrade-required) echo "  Devin free model: PLAN-GATED — devin refused the probe model: $(grep -oiE "$_DEVIN_PLAN_TIER_RE" <<<"$_dpt" | head -1) (plan tier, not an outage or a spent quota; the current plan cannot use this model — pick one your plan includes, 'devin models list' marks per-plan access, or see https://devin.ai/pricing)"; _devin_doctor_plan_tier "$_dpt" ;;
    *) echo "  Devin free model: UNCONFIRMED (bounded probe rc=$_drc, did not time out) — not reporting the free lane unavailable without a timed-out probe" ;;
  esac
  # Some devin CLIs have no `usage` subcommand, so it is feature-detected: a bounded `devin help`,
  # captured first (a `| grep -q` pipeline under pipefail can return SIGPIPE as a miss), then an
  # INDENTED line-leading `usage` entry, which skips the "Usage: devin [OPTIONS]" header.
  _dhelp="$(_timeout "${OSRC_DEVIN_USAGE_SECS:-10}" devin help 2>/dev/null)" || true
  [ "$_dstate" != "paid-tier-exhausted" ] || return 0
  if grep -qwE '^[[:space:]]+usage' <<<"$_dhelp"; then
    _du="$(_timeout "${OSRC_DEVIN_USAGE_SECS:-10}" devin usage 2>&1)" || _durc=$?
    if [ "$(_devin_probe_classify "$_durc" "$_du" "$_dpick")" = "paid-tier-exhausted" ]; then
      echo "  Devin paid tier: EXHAUSTED; Free models: $(_live_free_names)"
    else
      echo "  Devin paid tier: no exhaustion signal detected (bounded usage check; free-tier verdict is independent)"
    fi
  else
    echo "  Devin paid tier: not machine-readable (this devin CLI has no 'usage' subcommand); plan quota + ACU balance are at https://app.devin.ai/settings/usage"
  fi
}

# _devin_log_worked <log> -> when Devin last did something, from its own CLI log (epoch seconds). Empty when
# the log holds only upkeep. Current versions look for skills every 15 s and tidy their session store every
# minute even when stuck, and ask for the account's status and plugins every 20 minutes, so the file's age alone called every hung job alive until the hard limit. A healthy
# job was quiet for 1592 s here; the Devin stall window (_stall_floor) is 2700 s. A log without readable
# times, or a host without jq, falls back to the file's age.
_devin_log_worked() {
  local last
  have jq && last="$(tail -n 4000 "$1" 2>/dev/null | LC_ALL=C awk '
    !/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:]+[.0-9]*Z / { next }
    { timed = 1 }
    /::skills_loading: skills discovery:/ || /::session_db: close time/ ||
      /\/(GetUserStatus|GetAccountManagedPlugins|BatchRecordAnalyticsEvents)"/ { next }
    { at = substr($1, 1, 19) "Z" }
    END { if (timed) print (at == "" ? "upkeep" : at) }')" || last=""
  case "$last" in
    upkeep) return 0 ;;
    ?*) jq -rn --arg t "$last" '$t | fromdate' 2>/dev/null || _mtime "$1" ;;
    *) _mtime "$1" ;;
  esac
}
