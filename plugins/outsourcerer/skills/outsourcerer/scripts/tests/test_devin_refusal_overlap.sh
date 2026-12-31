#!/usr/bin/env bash
# test_devin_refusal_overlap.sh — the Devin plan-tier refusal (#95/#96: "Upgrade to Pro to access
# this model") and the rolling free-model rate limit (#91: "Reached free model rate limit. Upgrade to
# Max ...") live side by side in lib/devin-free.sh and in delegate()'s failure branches. Both landed
# without a textual conflict, so this suite pins that each keeps its own behaviour next to the other:
#   (a) lib/devin-free.sh still ends with its load sentinel AFTER both families (a lib cut off before
#       the plan-tier block must fail _osrc_spend_libs_ok, not load half-way and pass);
#   (b) the matchers are disjoint on Devin's two observed wordings;
#   (c) end to end on a stub devin: a plan-tier refusal names the tier, does NOT park the lane and
#       does NOT print the rate-limit block; a rate-limit refusal parks dv until the stated reset and
#       does NOT print the plan-tier note;
#   (d) the probe classifier keeps them apart, and `done?` still records completed_unverified.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
LIB="$SCRIPT_DIR/../lib/devin-free.sh"
[ -f "$SRC" ] && [ -f "$LIB" ] || { echo "FAIL: cannot find $SRC or $LIB"; exit 1; }
bash -n "$SRC" && bash -n "$LIB" || { echo "FAIL: bash -n"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP"; export HOME="$TMP"
cleanup() { rm -rf "$TMP"; }; trap cleanup EXIT
. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# === (a) the load sentinel is the lib's last line, after both families ============================
last="$(grep -v '^[[:space:]]*$' "$LIB" | tail -1)"
case "$last" in _OSRC_LIBEND_DEVINFREE=1*) ok "sentinel: devin-free.sh ends with its load sentinel" ;; *) bad "sentinel: last line is '$last'" ;; esac
sl="$(grep -n '^_OSRC_LIBEND_DEVINFREE=1' "$LIB" | cut -d: -f1)"
for fn in _devin_free_rate_limit_block _devin_plan_tier_note; do
  fl="$(grep -n "^$fn() {" "$LIB" | cut -d: -f1)"
  [ -n "$fl" ] && [ -n "$sl" ] && [ "$fl" -lt "$sl" ] && ok "sentinel: $fn is defined before it" || bad "sentinel: $fn at line '${fl:-none}', sentinel at '${sl:-none}'"
done
# A copy cut just before the plan-tier block must not prove itself whole.
cut_at="$(grep -n '^_DEVIN_PLAN_TIER_RE=' "$LIB" | cut -d: -f1)"
if [ -n "$cut_at" ]; then
  head -n $((cut_at - 1)) "$LIB" > "$TMP/cut.sh"
  ( unset _OSRC_LIBEND_DEVINFREE; . "$TMP/cut.sh" >/dev/null 2>&1; [ -z "${_OSRC_LIBEND_DEVINFREE:-}" ] ) \
    && ok "sentinel: a lib cut before the plan-tier block does not set the sentinel" \
    || bad "sentinel: a truncated lib still sets the sentinel"
else bad "sentinel: no plan-tier constant to cut at"; fi

# === (b) the two observed wordings are disjoint ===================================================
FX="$TMP/fx"; mkdir -p "$FX"
printf 'Error: Upgrade to Pro to access this model (https://devin.ai/pricing)\n' > "$FX/tier"
printf 'Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes.\n' > "$FX/rl"
_devin_plan_tier_refusal "$FX/tier" && ok "match: plan-tier wording is plan-tier" || bad "match: plan-tier wording missed"
_devin_free_rate_limited "$FX/tier" && bad "match: plan-tier wording read as the rate limit" || ok "match: plan-tier wording is not the rate limit"
_devin_free_rate_limited "$FX/rl" && ok "match: rate-limit wording is the rate limit" || bad "match: rate-limit wording missed"
_devin_plan_tier_refusal "$FX/rl" && bad "match: 'Upgrade to Max' read as the plan tier" || ok "match: 'Upgrade to Max' is not the plan tier"

# === (d) probe classifier and done? ===============================================================
[ "$(_devin_probe_classify 1 "$(cat "$FX/tier")")" = plan-upgrade-required ] && ok "probe: plan-tier text -> plan-upgrade-required" || bad "probe: plan-tier text misread"
[ "$(_devin_probe_classify 1 "$(cat "$FX/rl")")" != plan-upgrade-required ] && ok "probe: rate-limit text is not plan-upgrade-required" || bad "probe: rate-limit text read as plan tier"
m="$(_status_to_outcome 'done?' 2)"; [ "${m%%$'\t'*}" = completed_unverified ] && ok "outcome: done? -> completed_unverified" || bad "outcome: done? -> '$m'"

# === (c) end to end through the real `run` verb on a stub devin ===================================
DBIN="$TMP/dbin"; DHOME="$TMP/dhome"; DOH="$TMP/doh"
mkdir -p "$DBIN" "$DHOME" "$DOH/catalogs" "$DOH/disk-policy"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$DOH/disk-policy/settings"   # host disk never decides this test
cat > "$DBIN/devin" <<'EOF'
#!/usr/bin/env bash
echo "devin $*" >> "${DEVIN_STUB_LOG:-/dev/null}"
case "${1:-}" in
  auth)   echo "Logged in as stub@example.com"; exit 0 ;;
  models) cat "${DEVIN_STUB_CATALOG:-/dev/null}"; exit 0 ;;
esac
case "${DEVIN_STUB_MODE:-}" in
  tier) echo 'Error: Upgrade to Pro to access this model (https://devin.ai/pricing)' >&2; exit 1 ;;
  rl)   echo 'Error: Agent error: Reached free model rate limit. Upgrade to Max for higher limits, or switch to a different model. Your limit will reset in 20 minutes.' >&2; exit 1 ;;
esac
exit 0
EOF
chmod +x "$DBIN/devin"
cat > "$DOH/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2-1","aliases":[],"variants":[
   {"model_uid":"swe-2-1-high","cost_tier":"Free","cost_summary":null}]},
 {"family_uid":"glm-5.2","aliases":["glm"],"variants":[
   {"model_uid":"glm-5-2","cost_tier":"Plan","cost_summary":"plan-included"}]}]}
EOF
printf '["swe-2-1","swe-2-1-high","glm-5.2","glm","glm-5-2"]\n' > "$DOH/catalogs/dv.json"
: > "$TMP/devin-stub.log"
drun() { # <mode> <verb-args...>
  local mode="$1"; shift
  ( cd "$TMP" && DEVIN_STUB_MODE="$mode" DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_PROVIDER=devin OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 \
    bash "$SRC" "$@" </dev/null ) 2>&1
}
down() { [ -s "$DOH/lane-posture/dv.down" ]; }

out="$(drun tier run --provider devin -m swe-2-1-high "say hi")"; rc=$?
[ "$rc" -ne 0 ] && ok "e2e tier: refusal fails the run" || bad "e2e tier: rc=$rc"
grep -q '>>> \[plan-tier\] Devin refused "swe-2-1-high": Error: Upgrade to Pro' <<<"$out" \
  && ok "e2e tier: the plan-tier note names the tier and quotes Devin" || bad "e2e tier: no plan-tier note: $(printf '%s\n' "$out" | tail -6)"
grep -q 'devin free rate limit' <<<"$out" && bad "e2e tier: rate-limit block printed for a plan-tier refusal" || ok "e2e tier: no rate-limit block"
grep -qi 'mis-gate\|BLOCKED-IN-ERROR' <<<"$out" && bad "e2e tier: ACU mis-gate wording printed" || ok "e2e tier: no ACU mis-gate wording"
down && bad "e2e tier: a plan tier parked the dv lane (no reset will change it)" || ok "e2e tier: dv lane not parked"

out="$(drun rl run --provider devin -m swe-2-1-high "say hi")"; rc=$?
[ "$rc" -ne 0 ] && ok "e2e rl: refusal fails the run" || bad "e2e rl: rc=$rc"
grep -q '>>> \[devin free rate limit\] Devin refused "swe-2-1-high"' <<<"$out" \
  && ok "e2e rl: the rate-limit block fired" || bad "e2e rl: no block: $(printf '%s\n' "$out" | tail -6)"
grep -q '\[plan-tier\]' <<<"$out" && bad "e2e rl: plan-tier note printed for 'Upgrade to Max'" || ok "e2e rl: no plan-tier note"
down && ok "e2e rl: dv lane parked" || bad "e2e rl: dv lane not parked"
until="$(cat "$DOH/lane-posture/dv.down" 2>/dev/null)"; left=$(( ${until:-0} - $(date +%s) ))
[ "$left" -gt 1000 ] && [ "$left" -le 1300 ] && ok "e2e rl: parked for Devin's stated ~20 min (+60s)" || bad "e2e rl: park length ${left}s"

echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
