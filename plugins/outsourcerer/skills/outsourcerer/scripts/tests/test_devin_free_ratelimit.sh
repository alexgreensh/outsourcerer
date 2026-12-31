#!/usr/bin/env bash
# test_devin_free_ratelimit.sh — Devin's ROLLING free-model rate limit is a real, short, shared,
# retryable refusal ("Reached free model rate limit ... Your limit will reset in N minutes (at
# HH:MM UTC)"), a THIRD family next to the paid ACU balance and the daily/weekly plan bucket.
# Pins: (a) the detector fires on the real wording and not on ACU/plan/unrelated fixtures;
# (b) the reset parser reads BOTH stated forms from the refusal LINE, prefers the agreeing clock,
# trusts the duration when a stale clock overshoots it by >10m, covers HH:MM:SS via the duration,
# and caps a stated window at 6h (rolling limit, not the shared parser's 8-day cap); (c) a match
# parks the dv lane for Devin's stated reset with reason+evidence, keeps any LONGER existing mark,
# never reconciles a declared daily cap, and spends NO sibling probe; (d) the failure branches
# check it BEFORE the ACU mis-gate ("rate limit" trips _DEVIN_QUOTA_RE); (e) the outcome records
# reason rate_limited keyed on the block's own marker line, and post-hoc classify keys on that
# marker or Devin's actual refusal line, never quoted prose; (f) an exit-0 `done?` job records
# completed_unverified; (g) delegate()'s real failure branch fires end-to-end on a stub devin.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
LIBDEVFREE="$SCRIPT_DIR/../lib/devin-free.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
[ -f "$LIBDEVFREE" ] || { echo "FAIL: cannot find $LIBDEVFREE"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed for $SRC"; exit 1; }
bash -n "$LIBDEVFREE" || { echo "FAIL: bash -n failed for $LIBDEVFREE"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP"; export HOME="$TMP"
cleanup() { rm -rf "$TMP"; }; trap cleanup EXIT
. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

FX="$TMP/fx"; mkdir -p "$FX"
# The exact refusal wording, with the "(at HH:MM UTC)" rebuilt as now+20m so
# the stated clock and the stated duration AGREE within a minute, as they do in every real refusal
# (the wall clock crossing a fixed fixture time was the old one-second boundary flake).
_now=$(date +%s); _clk=$(( _now + 1200 ))
_hh=$(( (_clk % 86400) / 3600 )); _mm=$(( (_clk % 3600) / 60 ))
printf 'Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes (at %02d:%02d UTC).: {\n  "cognition.ai/errorKind": "unavailable",\n  "cognition.ai/retryable": true\n}\n' "$_hh" "$_mm" > "$FX/ratelimit"
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 20 minutes.\n' > "$FX/rl-duration-only"
printf 'Error: Your daily usage quota has been exhausted. It resets in 11h26m. See https://app.devin.ai/settings/usage\n' > "$FX/daily"
printf 'Error: 402 Payment Required — 0%% remaining ACU balance\n' > "$FX/acu-402"
printf 'Error: rate limit exceeded, retry later\n' > "$FX/rate-limit"
printf 'Error: Connection error\nexhausted all retry attempts\n' > "$FX/unrelated"
printf 'Reached free model rate limit is something the docs mention; nothing refused here.\n' > "$FX/prose"
: > "$FX/empty"

# === (a) detector: the real wording yes, other families / prose / empty no ========================
_devin_free_rate_limited "$FX/ratelimit" && ok "detector: real wording is the free rate limit" \
  || bad "detector: real wording NOT recognized"
for f in daily acu-402 rate-limit unrelated empty; do
  _devin_free_rate_limited "$FX/$f" && bad "detector: '$f' wrongly read as the free rate limit" \
    || ok "detector: '$f' is NOT the free rate limit"
done
# The docs-prose line still contains the anchored phrase "Reached free model rate limit" — it is a
# deliberate family match (only ever consulted after a run already FAILED), same stance as the
# sibling detectors.
_devin_free_rate_limited "$FX/prose" && ok "detector: anchored phrase in prose matches (post-failure consult only)" \
  || bad "detector: lost the anchored phrase"
# Why ordering matters: the bare "rate limit" token DOES trip the paid-ACU family — checked below.
_devin_quota_refusal "$FX/ratelimit" \
  && ok "ACU matcher also fires on the wording (ordering is load-bearing)" \
  || bad "ACU matcher no longer fires on 'rate limit' — update this test's premise"
_devin_plan_quota_exhausted "$FX/ratelimit" \
  && bad "plan matcher wrongly claims the rate-limit wording" \
  || ok "plan matcher ignores the rate-limit wording (no daily/weekly)"
_devin_free_rate_limited "$FX/nonexistent" 2>/dev/null \
  && bad "detector: missing file is a match" || ok "detector: missing file is a miss"
_l="$(_devin_free_rate_limit_line "$FX/ratelimit")"
case "$_l" in
  "Error: Agent error: Reached free model rate limit"*) ok "line: Devin's wording surfaced" ;;
  *) bad "line: unexpected '$_l'" ;;
esac

# === (b) reset parser: BOTH stated forms read from the refusal line; disagreement trusts the duration
rs() { # <errfile> <expected-secs|EMPTY> <label> [tolerance]
  local got; got="$(_devin_free_rate_limit_reset_secs "$1")"
  if [ "$2" = "EMPTY" ]; then
    [ -z "$got" ] && ok "reset secs: $3 -> empty (no wrong number)" || bad "reset secs: $3 -> '$got' (must be empty)"
  else
    case "$got" in ''|*[!0-9]*) bad "reset secs: $3 -> '$got' (want ~$2)"; return ;; esac
    local d=$(( got - $2 )); [ "$d" -lt 0 ] && d=$(( -d ))
    [ "$d" -le "${4:-5}" ] && ok "reset secs: $3 -> $got" || bad "reset secs: $3 -> $got (want $2 ±${4:-5})"
  fi
}
# Next-occurrence helper: expected delta for "today at SECS-PAST-UTC-MIDNIGHT (tomorrow if passed)".
exp_next() { local now ds t; now=$(date +%s); ds=$(( now - now % 86400 )); t=$(( ds + $1 )); [ "$t" -le "$now" ] && t=$(( t + 86400 )); printf '%s' $(( t - now )); }

rs "$FX/ratelimit" "$(exp_next $(( _hh*3600 + _mm*60 )))" "(at now+20m UTC) agreeing with '20 minutes' -> next occurrence" 75
rs "$FX/rl-duration-only" 1200 "reset in 20 minutes (no clock)"
# A clock within ~10m slack of the duration is trusted (it is exact); a clock that overshoots
# the stated duration by more is a stale/just-passed reading that rolled to tomorrow — the DURATION
# is the truth there, never a ~24h park.
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 25 minutes (at %02d:%02d UTC).\n' "$_hh" "$_mm" > "$FX/rl-agree"
rs "$FX/rl-agree" "$(exp_next $(( _hh*3600 + _mm*60 )))" "clock now+20m vs '25 minutes' (within slack) -> the clock" 75
_ph=$(( ((_now - 60) % 86400) / 3600 )); _pm=$(( ((_now - 60) % 3600) / 60 ))   # HH:MM one minute ago
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 1 minutes (at %02d:%02d UTC).\n' "$_ph" "$_pm" > "$FX/rl-disagree"
rs "$FX/rl-disagree" 60 "stale past clock vs '1 minutes' -> the duration, not +1 day" 8
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 300 minutes (at %02d:%02d UTC).\n' "$_ph" "$_pm" > "$FX/rl-disagree-long"
rs "$FX/rl-disagree-long" 18000 "stale past clock vs '300 minutes' -> the duration, not +1 day" 8
# A stated clock alone still resolves to the NEXT occurrence — bounded at 6h for a rolling limit
# (the shared parser's 8-day cap is far too wide): a guaranteed-past clock (~+1 day) and a
# far-future clock both fall back to the caller's labeled estimate.
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset (at %02d:%02d UTC).\n' "$_hh" "$_mm" > "$FX/rl-clock-only"
rs "$FX/rl-clock-only" "$(exp_next $(( _hh*3600 + _mm*60 )))" "clock-only now+20m -> next occurrence" 75
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset (at %02d:%02d UTC).\n' "$_ph" "$_pm" > "$FX/rl-rollover"
rs "$FX/rl-rollover" EMPTY "past clock alone -> estimate, not +1 day (>6h rolling-limit cap)"
_fh=$(( ((_now + 28800) % 86400) / 3600 )); _fm=$(( ((_now + 28800) % 3600) / 60 ))   # HH:MM ~8h ahead
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset (at %02d:%02d UTC).\n' "$_fh" "$_fm" > "$FX/rl-far"
rs "$FX/rl-far" EMPTY "clock ~8h out alone -> estimate (>6h rolling-limit cap)"
# HH:MM:SS is extracted but rejected by the shared clock parser -> the duration covers it.
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 20 minutes (at %02d:%02d:30 UTC).\n' "$_hh" "$_mm" > "$FX/rl-hhmmss"
rs "$FX/rl-hhmmss" 1200 "(at HH:MM:SS UTC) -> duration fallback" 8
# The reset is read from the refusal LINE only — an unrelated "(at ...)" elsewhere in stderr
# is not Devin's reset; and the refusal line is read UNTRUNCATED (not the 200-char telemetry cut).
printf 'warn: token refresh scheduled (at 03:00 UTC)\nError: Agent error: Reached free model rate limit. Your limit will reset in 5 minutes.\n' > "$FX/rl-stray-clock"
rs "$FX/rl-stray-clock" 300 "unrelated earlier clock line ignored" 8
_pad='xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
printf 'Error: Agent error: Reached free model rate limit. %s Your limit will reset in 20 minutes (at %02d:%02d UTC).\n' "$_pad" "$_hh" "$_mm" > "$FX/rl-longline"
rs "$FX/rl-longline" "$(exp_next $(( _hh*3600 + _mm*60 )))" "reset past char 200 on the refusal line still parsed" 75
# "1 hour 27 minutes" — real wording from 2026-11-27; the duration parser already covers it.
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 1 hour 27 minutes.\n' > "$FX/rl-hourmin"
rs "$FX/rl-hourmin" 5220 "reset in 1 hour 27 minutes (real wording, unpinned before)"
printf 'Error: Agent error: Reached free model rate limit. Try again later.\n' > "$FX/rl-noreset"
rs "$FX/rl-noreset" EMPTY "no reset stated -> empty (caller labels its fallback an estimate)"
rs "$FX/acu-402" EMPTY "ACU fixture -> empty"
rs "$FX/empty" EMPTY "empty file -> empty"

# === A minutes-long rolling limit never reconciles a declared DAILY cap ==========================
# (runs before section (c) stubs _quota_note_refusal — the real function is the point here:
# a declared cap must not park the model until the next daily reset for this rolling window)
if have jq; then
  printf '{"models":{"dv:swe-1-7":{"per_day":50,"reset":"utc"}}}\n' > "$OSRC_QUOTA_FILE"
  _quota_gate dv swe-1-7 && ok "cap: declared-cap quota gate GO before the refusal" || bad "cap: gate already closed"
  _lane_down_clear dv
  _devin_free_rate_limit_block "$FX/rl-duration-only" swe-1-7 '' >/dev/null 2>&1
  _lane_down_active dv && ok "cap: the lane-down mark alone covers the rolling window" || bad "cap: lane not marked down"
  _quota_marker_active dv swe-1-7 \
    && bad "cap: quota-<model> marker written for a minutes-long rolling limit" \
    || ok "cap: no exhausted-until marker reconciled"
  _lane_down_clear dv
  _quota_gate dv swe-1-7 \
    && ok "cap: quota gate still GO once the lane mark is cleared" \
    || bad "cap: model parked until the daily reset although Devin asked for minutes"
  rm -f "$OSRC_QUOTA_FILE"
else
  echo "SKIP: declared-cap checks (jq absent)"
fi

# === (c) block: dv lane parked for Devin's window, reason+evidence kept, NO sibling probe =========
_quota_note_refusal_def="$(declare -f _quota_note_refusal)"
_quota_note_refusal() { :; }   # ledger reconcile is a declared-cap no-op; keep this test about the lane
_lane_free_probe() { printf 'PROBE-CALLED\n' >> "$TMP/probe.called"; printf 'answered'; }
_lane_down_clear dv
_before=$(date +%s)
_out="$(_devin_free_rate_limit_block "$FX/ratelimit" swe-1-7 'route off Devin' 2>&1)"
_after=$(date +%s)
_lane_down_active dv && ok "block: dv lane marked DOWN after a free rate limit" || bad "block: dv lane NOT down"
[ "$(_lane_down_reason dv)" = "free model rate limit" ] && ok "block: down-reason recorded" || bad "block: reason '$(_lane_down_reason dv)'"
_ev="$(_posture_get dv down-evidence 2>/dev/null)"
grep -q 'Reached free model rate limit' <<<"$_ev" && ok "block: down-evidence keeps the refusal wording" || bad "block: down-evidence '$_ev'"
_until="$(_posture_get dv down 2>/dev/null)"; _ttl=$(( ${_until:-0} - _before ))
_exp=$(( $(exp_next $(( _hh*3600 + _mm*60 ))) + 60 ))   # Devin's stated reset + the product's 60s slack
_d=$(( _ttl - _exp )); [ "$_d" -lt 0 ] && _d=$(( -_d ))
[ "$_d" -le $(( _after - _before + 10 )) ] \
  && ok "block: lane-down window = Devin's stated reset (+slack), got ${_ttl}s (want ~${_exp}s)" \
  || bad "block: TTL ${_ttl}s is not Devin's stated reset (~${_exp}s)"
grep -q 'rolling FREE-MODEL rate limit' <<<"$_out" && ok "block: names the rolling free-model rate limit" || bad "block: missing the limit's name"
grep -q 'shared by ALL free swe models' <<<"$_out" && ok "block: says the bucket is shared across free swe models" || bad "block: missing shared-bucket wording"
grep -q 'local time' <<<"$_out" && ok "block: prints the reset in local time" || bad "block: no local reset time"
grep -q 'route off Devin' <<<"$_out" && ok "block: caller's advice printed" || bad "block: advice missing"
grep -qi 'mis-gate' <<<"$_out" && bad "block: still prints the ACU mis-gate wording" || ok "block: ACU mis-gate wording absent"
grep -q 'RETRYABLE' <<<"$_out" && ok "block: says the limit is retryable" || bad "block: missing retryable"
! grep -q 'probe:' <<<"$_out" && ok "block: no probe chatter" || bad "block: probe chatter present"
[ ! -e "$TMP/probe.called" ] && ok "block: NO sibling probe spent (shared bucket)" || bad "block: a sibling probe was spent"
# Unparseable reset -> lane still down, window is a LABELED estimate honoring the override knob.
_lane_down_clear dv
_before=$(date +%s)
_out="$(OSRC_DEVIN_RATE_LIMIT_DOWN_TTL=777 _devin_free_rate_limit_block "$FX/rl-noreset" swe-1-7 '' 2>&1)"
_after=$(date +%s)
grep -q 'ESTIMATE' <<<"$_out" && ok "block: unparseable reset -> window labeled an ESTIMATE" || bad "block: estimate label missing"
grep -q 'app.devin.ai/settings/usage' <<<"$_out" && ok "block: points at the dashboard when no reset parsed" || bad "block: dashboard URL missing"
_until="$(_posture_get dv down 2>/dev/null)"; _ttl=$(( ${_until:-0} - _before ))
[ "$_ttl" -ge 777 ] && [ "$_ttl" -le $(( 777 + _after - _before )) ] \
  && ok "block: fallback TTL honors OSRC_DEVIN_RATE_LIMIT_DOWN_TTL (${_ttl}s)" || bad "block: fallback TTL ${_ttl}s"
_lane_down_clear dv

# === A short mark — stated OR estimate — never truncates a longer confirmed mark =================
# An 11h23m plan-quota park must stand; a 3m stated reset (and the 1200s estimate)
# replaced it as a unit because explicit TTL + reason is _lane_down_mark's authoritative form.
_lane_down_mark dv 41160 "plan quota exhausted" "daily refusal evidence" || true
_long_until="$(_posture_get dv down 2>/dev/null)"
_out="$(_devin_free_rate_limit_block "$FX/rl-duration-only" swe-1-7 '' 2>&1)"   # ~20m stated window
[ "$(_posture_get dv down 2>/dev/null)" = "$_long_until" ] \
  && ok "keep-longer: ~20m stated window did NOT cut the 11h plan-quota mark" \
  || bad "keep-longer: longer confirmed mark was shortened"
[ "$(_lane_down_reason dv)" = "plan quota exhausted" ] \
  && ok "keep-longer: the longer mark's reason+evidence survive" \
  || bad "keep-longer: reason became '$(_lane_down_reason dv)'"
grep -q 'keeps its existing LONGER down mark' <<<"$_out" \
  && ok "keep-longer: the message says the longer mark stands" || bad "keep-longer: claimed a fresh mark"
_out="$(OSRC_DEVIN_RATE_LIMIT_DOWN_TTL=600 _devin_free_rate_limit_block "$FX/rl-noreset" swe-1-7 '' 2>&1)"  # ~10m estimate
[ "$(_posture_get dv down 2>/dev/null)" = "$_long_until" ] \
  && ok "keep-longer: a 10m ESTIMATE did NOT cut the 11h mark either" \
  || bad "keep-longer: the guessed estimate replaced the confirmed window"
# ... and the other half of keep-longer still holds: a later/wider stated window lands as a unit.
_lane_down_clear dv
_lane_down_mark dv 300 "recent probe/transport verdict" "" || true
_devin_free_rate_limit_block "$FX/rl-duration-only" swe-1-7 '' >/dev/null 2>&1
_rem=$(( $(_posture_get dv down 2>/dev/null) - $(date +%s) ))
{ [ "$_rem" -gt 1000 ] && [ "$(_lane_down_reason dv)" = "free model rate limit" ]; } \
  && ok "keep-longer: a wider stated window still lands and re-reasons a shorter mark" \
  || bad "keep-longer: stated window no longer extends a shorter mark (${_rem}s left)"
_lane_down_clear dv
eval "$_quota_note_refusal_def"

# === (d) ordering: the free rate limit is checked BEFORE the paid-ACU mis-gate in both branches ====
_rl_lines="$(grep -n '_devin_free_rate_limited "\$_dverr"' "$SRC" | cut -d: -f1)"
_qr_lines="$(grep -n '_devin_quota_refusal "\$_dverr"' "$SRC" | cut -d: -f1)"
[ "$(printf '%s\n' "$_rl_lines" | wc -l | tr -d ' ')" = "2" ] \
  && ok "structure: free-rate check present in BOTH failure branches" \
  || bad "structure: free-rate check count = $(printf '%s\n' "$_rl_lines" | wc -l | tr -d ' '), want 2"
{ [ "$(printf '%s\n' "$_rl_lines" | head -1)" -lt "$(printf '%s\n' "$_qr_lines" | head -1)" ] \
  && [ "$(printf '%s\n' "$_rl_lines" | tail -1)" -lt "$(printf '%s\n' "$_qr_lines" | tail -1)" ]; } \
  && ok "structure: free-rate check precedes the ACU check in both branches" \
  || bad "structure: free-rate check is NOT ahead of the ACU check"
# The plan-quota check still owns its own wording first-or-later: its matcher ignores this family,
# so its fixtures still take their old path (asserted in (a) and by test_devin_plan_quota.sh).

# === (e) outcome reason: rate_limited is a durable stored reason, distinct from provider_error ====
if have jq; then
  record_outcome blocked rate_limited "" "test-rid-rl" dv swe-1-7 code 123 >/dev/null 2>&1
  of="$(_outcomes_current 2>/dev/null)"
  { [ -n "$of" ] && grep -q '"run_id":"test-rid-rl"' "$of" 2>/dev/null && grep -q '"reason":"rate_limited"' "$of" 2>/dev/null; } \
    && ok "reason: rate_limited stored durably by record_outcome" \
    || bad "reason: rate_limited was DROPPED by record_outcome (enum?)"
else
  echo "SKIP: reason enum durability (jq absent)"
fi
grep -qF 'secret_scan|rate_limited|provider_error' "$SRC" && ok "source: reason enum whitelists rate_limited" || bad "source: rate_limited missing from reason enum"
# The refinement keys on the marker line the block itself emits, never the bare wording
# anywhere in out.log (a failed job quoting the phrase — fixture, brief, task text — stays
# provider_error and keeps counting toward the recent-failure tally).
mkdir -p "$TMP/jd-quote" "$TMP/jd-real"
printf '>>> devin --model swe-2-high\nI will add a fixture: "Error: Agent error: Reached free model rate limit. Your limit will reset in 20 minutes (at 21:01 UTC)."\nTraceback: something else broke\n' > "$TMP/jd-quote/out.log"
grep -q '^>>> \[devin free rate limit\] Devin refused' "$TMP/jd-quote/out.log" \
  && bad "refinement: quoted wording with no block marker still relabels" \
  || ok "refinement: quoted wording alone does NOT mark rate_limited"
_devin_free_rate_limited "$TMP/jd-quote/out.log" \
  && ok "refinement: the raw detector still matches the quote (why the marker is needed)" \
  || bad "refinement: detector lost the quoted wording"
printf 'Error: Agent error: Reached free model rate limit. Your limit will reset in 20 minutes.\n>>> [devin free rate limit] Devin refused "swe-2-high" with its rolling FREE-MODEL rate limit — x\n' > "$TMP/jd-real/out.log"
grep -q '^>>> \[devin free rate limit\] Devin refused' "$TMP/jd-real/out.log" \
  && ok "refinement: the block's own marker line is what matches" || bad "refinement: real marker missed"
# The classifier moved to lib/outcome_map.sh (_outcome_refine_job); run_job calls _record_job_outcome.
LIBOUTCOME="$SCRIPT_DIR/../lib/outcome_map.sh"
grep -q '_record_job_outcome "$id" "$jd"' "$SRC" && grep -qF '"$_DEVIN_FREE_RATE_LIMIT_MARKER_RE" "$jd/out.log"' "$LIBOUTCOME" \
  && grep -q 'rsn=rate_limited' "$LIBOUTCOME" && grep -qF '>>> \[devin free rate limit\] Devin refused' "$LIBDEVFREE" \
  && ok "source: outcome classifier refines on the block's own marker line" \
  || bad "source: rate_limited refinement lost its marker anchor"
[ "$(_outcome_refine_job "$TMP/jd-real" failed 1 blocked provider_error)" = "$(printf 'blocked\trate_limited')" ] \
  && [ "$(_outcome_refine_job "$TMP/jd-quote" failed 1 blocked provider_error)" = "$(printf 'blocked\tprovider_error')" ] \
  && ok "classifier: the marker line relabels rate_limited, quoted prose stays provider_error" \
  || bad "classifier: real=[$(_outcome_refine_job "$TMP/jd-real" failed 1 blocked provider_error)] quote=[$(_outcome_refine_job "$TMP/jd-quote" failed 1 blocked provider_error)]"
grep -q '_devin_free_rate_limited "$jd/out.log"' "$SRC" "$LIBOUTCOME" \
  && bad "source: run_job still greps the whole job log with the raw detector" \
  || ok "source: no raw-detector scan of out.log remains"

# Post-hoc classify: a rate-limited free-model job is a lane block, not the paid-ACU mis-gate.
jid_rl="job-rl"; jd_rl="$OSRC_HOME/jobs/$jid_rl"; mkdir -p "$jd_rl"
printf '%s\n' '{"id":"job-rl","lane":"dv","provider":"devin","model":"glm-5.2","cwd":""}' > "$jd_rl/meta.json"
printf 'failed\n' > "$jd_rl/status"; printf '1\n' > "$jd_rl/exit"
cat "$FX/ratelimit" > "$jd_rl/out.log"; : > "$jd_rl/last.txt"
_cl="$(_classify_job "$jid_rl" 2>/dev/null)"
case "$_cl" in
  "RETRY-DIFFERENT-LANE"$'\t'free-model-rate-limited) ok "classify: rate-limited free job -> RETRY-DIFFERENT-LANE/free-model-rate-limited" ;;
  "REAL-FAIL"$'\t'paid-quota-signal*) bad "classify: still the paid-ACU mis-gate verdict ($_cl)" ;;
  *) bad "classify: unexpected verdict '$_cl'" ;;
esac
# The block marker is enough on its own: classify must not depend on the raw stderr line reaching
# out.log, but it also must never treat a merely quoted mention as the block.
jid_mark="job-marker"; jd_mark="$OSRC_HOME/jobs/$jid_mark"; mkdir -p "$jd_mark"
printf '%s\n' '{"id":"job-marker","lane":"dv","provider":"devin","model":"glm-5.2","cwd":""}' > "$jd_mark/meta.json"
printf 'failed\n' > "$jd_mark/status"; printf '1\n' > "$jd_mark/exit"
printf '>>> [devin free rate limit] Devin refused "glm-5.2" with its rolling FREE-MODEL rate limit — x\n' > "$jd_mark/out.log"; : > "$jd_mark/last.txt"
_cm="$(_classify_job "$jid_mark" 2>/dev/null)"
case "$_cm" in
  "RETRY-DIFFERENT-LANE"$'\t'free-model-rate-limited) ok "classify: the block marker alone -> RETRY-DIFFERENT-LANE/free-model-rate-limited" ;;
  *) bad "classify: block marker alone gave '$_cm'" ;;
esac
jid_prose="job-prose"; jd_prose="$OSRC_HOME/jobs/$jid_prose"; mkdir -p "$jd_prose"
printf '%s\n' '{"id":"job-prose","lane":"dv","provider":"devin","model":"swe-2-high","cwd":""}' > "$jd_prose/meta.json"
printf 'failed\n' > "$jd_prose/status"; printf '1\n' > "$jd_prose/exit"
cat "$FX/prose" > "$jd_prose/out.log"; : > "$jd_prose/last.txt"
_cp="$(OSRC_FREE_CATALOG_CHECK=0 _classify_job "$jid_prose" 2>/dev/null)"
case "$_cp" in
  "RETRY-DIFFERENT-LANE"$'\t'free-model-rate-limited) bad "classify: quoted prose still skips the dv lane" ;;
  "REAL-FAIL"$'\t'paid-quota-signal*) ok "classify: quoted prose does NOT become a lane block" ;;
  *) bad "classify: quoted prose unexpected verdict '$_cp'" ;;
esac
# The old own-quota and mis-gate verdicts keep their wording:
jid_oq="job-ownquota"; jd_oq="$OSRC_HOME/jobs/$jid_oq"; mkdir -p "$jd_oq"
printf '%s\n' '{"id":"job-ownquota","lane":"dv","provider":"devin","model":"swe-2-high","cwd":""}' > "$jd_oq/meta.json"
printf 'failed\n' > "$jd_oq/status"; printf '1\n' > "$jd_oq/exit"
printf 'Error: The weekly quota for swe-2-high has been exhausted\n' > "$jd_oq/out.log"; : > "$jd_oq/last.txt"
_cq="$(OSRC_FREE_CATALOG_CHECK=0 _classify_job "$jid_oq" 2>/dev/null)"
case "$_cq" in
  "RETRY-DIFFERENT-LANE"$'\t'free-model-quota-exhausted) ok "classify: own-quota job keeps its old verdict" ;;
  *) bad "classify: own-quota verdict changed to '$_cq'" ;;
esac

# Confirmed rolling-rate-limit evidence decides the verdict even when the model is not proven Free.
# A declared daily cap must stay untouched either way.
if have jq; then
  printf '{"models":{"dv:swe-2-max":{"per_day":50,"reset":"utc"}}}\n' > "$OSRC_QUOTA_FILE"
  _quota_gate dv swe-2-max && ok "classify cap: declared-cap quota gate GO before the refusal" \
    || bad "classify cap: gate already closed"
  jid_nf="job-unproven-free"; jd_nf="$OSRC_HOME/jobs/$jid_nf"; mkdir -p "$jd_nf"
  printf '%s\n' '{"id":"job-unproven-free","lane":"dv","provider":"devin","model":"swe-2-max","cwd":""}' > "$jd_nf/meta.json"
  printf 'failed\n' > "$jd_nf/status"; printf '1\n' > "$jd_nf/exit"
  cat "$FX/ratelimit" > "$jd_nf/out.log"; : > "$jd_nf/last.txt"
  _cn="$(_classify_job "$jid_nf" 2>/dev/null)"
  case "$_cn" in
    "RETRY-DIFFERENT-LANE"$'\t'free-model-rate-limited) ok "classify: unproven-Free model with real refusal evidence -> lane block" ;;
    *) bad "classify: unproven-Free model gave '$_cn'" ;;
  esac
  _quota_gate dv swe-2-max \
    && ok "classify cap: rolling-limit evidence leaves the declared daily cap untouched" \
    || bad "classify cap: declared daily cap marked spent by rolling-limit evidence"
  rm -f "$OSRC_QUOTA_FILE" "$OSRC_POSTURE_DIR/dv.quota-swe-2-max"
else
  echo "SKIP: classify declared-cap evidence checks (jq absent)"
fi
# ANSI colour and indentation are terminal decoration, not part of Devin's refusal line.
jid_ansi="job-ansi-refusal"; jd_ansi="$OSRC_HOME/jobs/$jid_ansi"; mkdir -p "$jd_ansi"
printf '%s\n' '{"id":"job-ansi-refusal","lane":"dv","provider":"devin","model":"glm-5.2","cwd":""}' > "$jd_ansi/meta.json"
printf 'failed\n' > "$jd_ansi/status"; printf '1\n' > "$jd_ansi/exit"
printf '  \033[31mError:\033[0m Agent error: Reached free model rate limit. Your limit will reset in 20 minutes.\n' > "$jd_ansi/out.log"
: > "$jd_ansi/last.txt"
_ca="$(_classify_job "$jid_ansi" 2>/dev/null)"
case "$_ca" in
  "RETRY-DIFFERENT-LANE"$'\t'free-model-rate-limited) ok "classify: ANSI-coloured indented refusal line -> lane block" ;;
  *) bad "classify: ANSI-coloured indented refusal line gave '$_ca'" ;;
esac

# === (f) done? maps to completed_unverified; failed still maps to blocked/provider_error ==========
s2o() { local m; m="$(_status_to_outcome "$1" "$2")"; printf '%s|%s' "${m%%$'\t'*}" "${m#*$'\t'}"; }
[ "$(s2o 'done?' 2)" = "completed_unverified|" ] && ok "outcome: done? + supervise rc=2 -> completed_unverified" \
  || bad "outcome: done? + rc=2 -> '$(s2o 'done?' 2)' (was the provider_error bug)"
[ "$(s2o 'done?' 0)" = "completed_unverified|" ] && ok "outcome: done? + rc=0 -> completed_unverified" \
  || bad "outcome: done? + rc=0 -> '$(s2o 'done?' 0)'"
[ "$(s2o done 0)" = "completed_unverified|" ] && ok "outcome: done -> completed_unverified" \
  || bad "outcome: done -> '$(s2o done 0)'"
[ "$(s2o failed 1)" = "blocked|provider_error" ] && ok "outcome: failed -> blocked/provider_error" \
  || bad "outcome: failed -> '$(s2o failed 1)'"
[ "$(s2o blocked 3)" = "blocked|" ] && ok "outcome: blocked -> blocked (no reason)" \
  || bad "outcome: blocked -> '$(s2o blocked 3)'"
[ "$(s2o timeout 124)" = "abandoned|timeout" ] && ok "outcome: timeout -> abandoned/timeout" \
  || bad "outcome: timeout -> '$(s2o timeout 124)'"
if have jq; then
  record_outcome completed_unverified "" "" "test-rid-dq" dv swe-1-7 code 123 >/dev/null 2>&1
  of="$(_outcomes_current 2>/dev/null)"
  { [ -n "$of" ] && grep -q '"run_id":"test-rid-dq"' "$of" 2>/dev/null && grep -q '"outcome":"completed_unverified"' "$of" 2>/dev/null; } \
    && ok "outcome: completed_unverified row stores durably" \
    || bad "outcome: completed_unverified not stored"
else
  echo "SKIP: outcome durability for completed_unverified (jq absent)"
fi

# === (g) end-to-end: a stub devin on PATH drives delegate()'s real failure branches =============
# Everything above pins helpers and source shape; THIS drives the real `run` verb:
# a stub devin answers `auth`/`models`, then fails the -p dispatch with the
# rolling free-model refusal on stderr and rc=1 — the captured-stderr path delegate() classifies.
DBIN="$TMP/dbin"; DHOME="$TMP/dhome"; DOH="$TMP/doh"
mkdir -p "$DBIN" "$DHOME" "$DOH/catalogs" "$DOH/disk-policy"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$DOH/disk-policy/settings"
cat > "$DBIN/devin" <<'EOF'
#!/usr/bin/env bash
echo "devin $*" >> "${DEVIN_STUB_LOG:-/dev/null}"
case "${1:-}" in
  auth)   echo "Logged in as stub@example.com"; exit 0 ;;
  models) cat "${DEVIN_STUB_CATALOG:-/dev/null}"; exit 0 ;;
esac
if [ -n "${DEVIN_STUB_RATELIMIT:-}" ]; then
  if [ -n "${DEVIN_STUB_STALE_CLOCK:-}" ]; then
    _clk=$(( $(date +%s) - 60 ))   # a just-passed clock must not roll to +1 day
  else
    _clk=$(( $(date +%s) + 1200 ))
  fi
  printf 'Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes (at %02d:%02d UTC).\n' $(( (_clk % 86400) / 3600 )) $(( (_clk % 3600) / 60 )) >&2
  exit 1
fi
exit 0
EOF
chmod +x "$DBIN/devin"
cat > "$DOH/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2-1","aliases":[],"variants":[
   {"model_uid":"swe-2-1-high","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-1-max","cost_tier":"Free","cost_summary":null}]},
 {"family_uid":"swe-2","aliases":["swe"],"variants":[
   {"model_uid":"swe-2-high","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-max","cost_tier":"Paid","cost_summary":"$5/MTok"}]},
 {"family_uid":"glm-5.2","aliases":["glm"],"variants":[
   {"model_uid":"glm-5-2","cost_tier":"Plan","cost_summary":"plan-included"}]}]}
EOF
printf '["swe-2-1","swe-2-1-high","swe-2-1-max","swe-2","swe","swe-2-high","swe-2-max","glm-5.2","glm","glm-5-2"]\n' > "$DOH/catalogs/dv.json"
: > "$TMP/devin-stub.log"
rlrun() { # <verb-args...> -> the real script's combined output under the stub home
  ( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" DEVIN_STUB_RATELIMIT=1 \
    PATH="$DBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_PROVIDER=devin OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 \
    bash "$SRC" "$@" </dev/null ) 2>&1
}

# Free branch: a Free-tagged catalog model, no spend consent -> the _dv_free=1 path in delegate().
# The stub states a just-passed clock beside "20 minutes", so this one run covers both the branch
# and the duration winning over a stale clock.
out="$(DEVIN_STUB_STALE_CLOCK=1 rlrun run --provider devin -m swe-2-1-high "say hi")"; rc=$?
[ "$rc" -ne 0 ] && ok "e2e free: stub refusal fails the run (rc=$rc)" || bad "e2e free: run rc=$rc"
grep -q '>>> \[devin free rate limit\] Devin refused "swe-2-1-high"' <<<"$out" \
  && ok "e2e free: the rate-limit block fired inside delegate()" \
  || bad "e2e free: no block marker: $(printf '%s\n' "$out" | tail -8)"
grep -q 'dv lane marked DOWN for [0-9]*m, until Devin' <<<"$out" \
  && ok "e2e free: lane parked until Devin's stated reset" \
  || bad "e2e free: no stated-reset park: $(printf '%s\n' "$out" | grep 'marked DOWN')"
grep -qi 'mis-gate\|BLOCKED-IN-ERROR' <<<"$out" \
  && bad "e2e free: ACU mis-gate wording printed ahead of the block" \
  || ok "e2e free: no ACU mis-gate wording"
grep -q 'OpenRouter\|Devin-only' <<<"$out" \
  && ok "e2e free: off-Devin fallback advice printed" || bad "e2e free: fallback advice missing"
grep -Eq 'marked DOWN for [0-9]+(d|h)' <<<"$out" \
  && bad "e2e free: a stale clock still parks for ~a day" \
  || ok "e2e free: no day-scale park from a stale clock"
# The parked lane refuses the next dispatch BEFORE any devin call.
out="$(rlrun run --provider devin -m swe-2-1-high "say hi again")"; rc=$?
{ [ "$rc" -ne 0 ] && grep -q 'lane is marked DOWN (free model rate limit' <<<"$out"; } \
  && ok "e2e gate: next dispatch refused on the parked lane" \
  || bad "e2e gate: second run rc=$rc: $(printf '%s\n' "$out" | head -6)"
[ "$(grep -c ' -p ' "$TMP/devin-stub.log")" = "1" ] \
  && ok "e2e gate: the refusal spent NO second devin dispatch" \
  || bad "e2e gate: stub saw $(grep -c ' -p ' "$TMP/devin-stub.log") -p dispatches"
# Paid-accounting branch: --spend-ok on a Paid-catalog model -> _dv_free=0 -> same block,
# but the advice must stay neutral about WHY the free bucket gated a paid run.
rm -f "$DOH/lane-posture/dv.down" "$DOH/lane-posture/dv.down-reason" "$DOH/lane-posture/dv.down-evidence"
out="$(rlrun run --spend-ok --provider devin -m swe-2-max "say hi")"; rc=$?
grep -q '>>> \[devin free rate limit\] Devin refused "swe-2-max"' <<<"$out" \
  && ok "e2e paid: the block fires on the spend-gated branch too" \
  || bad "e2e paid: no block marker: $(printf '%s\n' "$out" | tail -8)"
grep -q "was not on the free tier by outsourcerer's accounting" <<<"$out" \
  && ok "e2e paid: advice stays neutral about WHY the free bucket gated" \
  || bad "e2e paid: neutral advice missing"
grep -q 'is a paid model, so Devin applied' <<<"$out" \
  && bad "e2e paid: the misleading 'a paid model' wording is back" \
  || ok "e2e paid: 'a paid model' misstatement gone"

echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
