#!/usr/bin/env bash
# test_devin_probe_ratelimit.sh — the doctor probe and the plan-quota sibling probe know Devin's
# rolling FREE-MODEL rate limit (the family PR #91 added for dispatch). Before: the doctor's
# classifier read it as down-error ("UNCONFIRMED ... did not time out"), and the sibling probe
# read it as limit-refused, so a 20-minute rolling limit on the probe CONFIRMED the daily plan
# quota and parked the lane for the plan window. Pins: (a) classifier verdict free-rate-limited,
# other verdicts unchanged; (b) doctor line + dv parked for Devin's stated window, keep-longer
# honoured, estimate labeled; (c) sibling probe hit by the rate limit parks only for the rate
# limit's window, never confirms the plan quota; a plan-quota probe refusal still confirms.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed for $SRC"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP"; export HOME="$TMP"
cleanup() { rm -rf "$TMP"; }; trap cleanup EXIT
. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
_quota_note_refusal() { :; }   # declared-cap reconcile is not under test here

RL='Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes.: {'
RL_NORESET='Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model.'
DAILY='Error: Your daily usage quota has been exhausted. It resets in 11h26m. See https://app.devin.ai/settings/usage'
until_in() { local u; u="$(_posture_get dv down 2>/dev/null)"; case "$u" in ''|*[!0-9]*) echo -1 ;; *) echo $(( u - $(date +%s) )) ;; esac; }
in_range() { [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }

# === (a) classifier ==============================================================================
[ "$(_devin_probe_classify 1 "$RL")" = free-rate-limited ] && ok "classifier: Devin's rate-limit refusal -> free-rate-limited" \
  || bad "classifier: rate-limit refusal -> '$(_devin_probe_classify 1 "$RL")' (was down-error before the fix)"
[ "$(_devin_probe_classify 1 "$(printf '\033[31m%s\033[0m' "$RL")")" = free-rate-limited ] && ok "classifier: coloured refusal still free-rate-limited" \
  || bad "classifier: coloured refusal -> '$(_devin_probe_classify 1 "$(printf '\033[31m%s\033[0m' "$RL")")'"
[ "$(_devin_probe_classify 0 'pong')" = up ] && ok "classifier: pong still up" || bad "classifier: lost up"
[ "$(_devin_probe_classify 1 'Error: Upgrade to Pro to access this model')" = plan-upgrade-required ] && ok "classifier: plan tier kept" || bad "classifier: lost plan-upgrade-required"
[ "$(_devin_probe_classify 1 'weekly usage quota has been exhausted')" = paid-tier-exhausted ] && ok "classifier: paid tier kept" || bad "classifier: lost paid-tier-exhausted"
[ "$(_devin_probe_classify 124 '')" = down-timeout ] && ok "classifier: timeout kept" || bad "classifier: lost down-timeout"
[ "$(_devin_probe_classify 1 'rate limit mentioned in passing')" = down-error ] && ok "classifier: a bare 'rate limit' is not the family" || bad "classifier: bare 'rate limit' misread"

# === (b) doctor verdict ==========================================================================
cls="$(sed -n '/^_devin_probe_classify() {/,/^}/p' "$SRC")"
grep -q 'free-rate-limited) _devin_doctor_rate_limited "\$_dpt"' "$SCRIPT_DIR/../lib/devin-health.sh" && ok "doctor: free-rate-limited verdict has its own arm" || bad "doctor: no free-rate-limited arm"
[ "${cls#*free-rate-limited*plan-upgrade-required*paid-tier-exhausted}" != "$cls" ] && ok "classifier order: rate limit before plan tier and paid tier" || bad "classifier order"
_lane_down_clear dv 2>/dev/null
out="$(_devin_doctor_rate_limited "$RL")"
case "$out" in *"RATE-LIMITED"*"resets in 20m"*) ok "doctor: says RATE-LIMITED with Devin's stated reset" ;; *) bad "doctor line: $out" ;; esac
case "$out" in *"Devin's wording: Error: Agent error: Reached free model rate limit"*) ok "doctor: quotes Devin's wording" ;; *) bad "doctor wording: $out" ;; esac
r="$(until_in)"; in_range "$r" 1200 1270 && ok "doctor: dv parked for the stated 20 min + 60 s slack (${r}s)" || bad "doctor: dv down for ${r}s"
[ "$(_lane_down_reason dv)" = "free model rate limit" ] && ok "doctor: down reason names the rate limit" || bad "doctor reason: $(_lane_down_reason dv)"
[ ! -e "$(_lane_probe_file dv-doctor)" ] && ok "doctor: scratch probe file removed" || bad "doctor: left $(_lane_probe_file dv-doctor)"
# keep-longer: an 11 h plan-quota park is never cut to 20 min by the doctor.
_lane_down_mark dv 39600 "plan quota exhausted" "x" >/dev/null 2>&1
out="$(_devin_doctor_rate_limited "$RL")"; r="$(until_in)"
in_range "$r" 39000 39600 && [ "$(_lane_down_reason dv)" = "plan quota exhausted" ] && case "$out" in *"keeps its existing longer down mark"*) true ;; *) false ;; esac \
  && ok "doctor: a longer existing mark is kept (${r}s, reason kept)" || bad "doctor keep-longer: ${r}s reason=$(_lane_down_reason dv) out=$out"
_lane_down_clear dv 2>/dev/null
out="$(OSRC_DEVIN_RATE_LIMIT_DOWN_TTL=900 _devin_doctor_rate_limited "$RL_NORESET")"; r="$(until_in)"
case "$out" in *ESTIMATE*) in_range "$r" 880 900 && ok "doctor: no parseable reset -> labeled estimate (${r}s)" || bad "doctor estimate: ${r}s" ;; *) bad "doctor estimate not labeled: $out" ;; esac

# === (c) sibling probe inside the plan-quota block ===============================================
FB="$TMP/fakebin"; mkdir -p "$FB"
export FAKE_DEVIN_MODE="$TMP/mode"
cat > "$FB/devin" <<'FAKE'
#!/usr/bin/env bash
m=""; while [ $# -gt 0 ]; do case "$1" in --model) m="$2"; shift ;; esac; shift; done
case "$(cat "$FAKE_DEVIN_MODE" 2>/dev/null)" in
  ratelimit) printf 'Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes.: {\n' >&2; exit 1 ;;
  daily) printf 'Error: Your daily usage quota has been exhausted. It resets in 11h26m.\n' >&2; exit 1 ;;
esac
printf 'pong\n'
FAKE
chmod +x "$FB/devin"; export PATH="$FB:$PATH"
export OSRC_DEVIN_PROBE_MODEL_ALT=swe-2-high OSRC_FREE_CATALOG_CHECK=0
printf '%s\n' "$DAILY" > "$TMP/refusal"

_lane_down_clear dv 2>/dev/null; echo ratelimit > "$FAKE_DEVIN_MODE"
[ "$(_lane_free_probe dv)" = limit-refused ] && ok "fixture: the raw probe still reads a rate-limit refusal as limit-refused" || bad "fixture: probe verdict changed"
err="$(_devin_plan_quota_block "$TMP/refusal" kimi-k2 "for this run" "use another lane" 2>&1 >/dev/null)"
r="$(until_in)"
in_range "$r" 1200 1270 && ok "sibling probe rate-limited: dv parked for the rate limit's 20 min (${r}s), not the 11h plan window" || bad "sibling rate-limited: dv down for ${r}s"
[ "$(_lane_down_reason dv)" = "free model rate limit" ] && ok "sibling probe rate-limited: reason is the rate limit" || bad "sibling reason: $(_lane_down_reason dv)"
case "$err" in *"probe: CONFIRMED"*) bad "sibling probe rate-limited still CONFIRMED the plan quota" ;; *"NOT confirmed spent"*) ok "sibling probe rate-limited: says the plan bucket is NOT confirmed" ;; *) bad "sibling message: $err" ;; esac
case "$err" in *"No sibling swe model was probed"*) bad "says no sibling was probed, but one was" ;; *) ok "no false 'no sibling probed' claim" ;; esac
_failover_signal_read && case "$_FO_VERDICT:${_FO_REASON:-}" in confirmed:*"rate limit"*) true ;; *) false ;; esac \
  && ok "sibling probe rate-limited: failover signal names the rate limit" || bad "failover signal: $(cat "$(_failover_signal_file)" 2>/dev/null)"
[ ! -e "$(_lane_probe_file dv)" ] && ok "probe capture consumed" || bad "probe capture left behind"
# Control: a probe refused with the plan quota itself still confirms it, unchanged.
_lane_down_clear dv 2>/dev/null; echo daily > "$FAKE_DEVIN_MODE"
err="$(_devin_plan_quota_block "$TMP/refusal" kimi-k2 "for this run" "use another lane" 2>&1 >/dev/null)"
case "$err" in *"probe: CONFIRMED"*) [ "$(_lane_down_reason dv)" = "plan quota exhausted" ] && ok "control: a plan-quota probe refusal still CONFIRMS the plan quota" || bad "control reason: $(_lane_down_reason dv)" ;; *) bad "control: $err" ;; esac

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
