#!/usr/bin/env bash
# test_devin_plan_tier.sh — Devin's PLAN-TIER refusal ("Error: Upgrade to Pro to access this model",
# devin CLI 3000.15.x on the Free plan, issue #95) is a third refusal family, distinct from the paid
# ACU balance and the plan-included daily/weekly quota: no reset changes it and no balance mis-gates
# it. Before this detector the wording matched no signature, so a Free-plan user got a bare rc=1 with
# no message at dispatch and an UNCONFIRMED from doctor. Pins: (a) the matcher fires on Devin's
# observed plan-tier wording and NOT on daily/weekly quota, ACU, or unrelated prose; (b) the probe
# classifier returns the dedicated plan-upgrade-required verdict without stealing the existing
# verdicts; (c) both dispatch chains and the doctor case check the plan-tier family BEFORE the quota
# families, so the tier message is never swallowed by a quota branch.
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

FX="$TMP/fx"; mkdir -p "$FX"
printf 'Error: Upgrade to Pro to access this model (https://devin.ai/pricing)\n' > "$FX/upgrade"
printf '\033[31mError:\033[0m Upgrade to Pro to access this model\n' > "$FX/upgrade-ansi"
printf 'Error: Your daily usage quota has been exhausted. It resets in 11h26m.\n' > "$FX/daily"
printf 'Error: 402 Payment Required — 0%% remaining ACU balance\n' > "$FX/acu-402"
printf 'Error: Connection error\nexhausted all retry attempts\n' > "$FX/unrelated"
: > "$FX/empty"

# === (a) matcher: plan-tier wording yes, quota families / unrelated no ===========================
for f in upgrade upgrade-ansi; do
  _devin_plan_tier_refusal "$FX/$f" && ok "plan-tier matcher: '$f' fixture is a plan-tier refusal" \
    || bad "plan-tier matcher: '$f' fixture NOT recognized as plan-tier refusal"
done
for f in daily acu-402 unrelated empty; do
  _devin_plan_tier_refusal "$FX/$f" && bad "plan-tier matcher: '$f' fixture wrongly read as plan-tier refusal" \
    || ok "plan-tier matcher: '$f' fixture is NOT plan-tier"
done
# The families stay distinct: the plan-tier wording trips neither quota matcher.
_devin_plan_quota_exhausted "$FX/upgrade" && bad "plan-quota matcher wrongly fired on plan-tier wording" || ok "plan-quota matcher ignores plan-tier wording"
_devin_quota_refusal "$FX/upgrade"        && bad "ACU matcher wrongly fired on plan-tier wording"        || ok "ACU matcher ignores plan-tier wording"
_l="$(_devin_plan_tier_line "$FX/upgrade-ansi")"
case "$_l" in *$'\033'*) bad "plan-tier line: ANSI not stripped" ;; "Error: Upgrade to Pro"*) ok "plan-tier line: Devin's wording surfaced, ANSI stripped" ;; *) bad "plan-tier line: unexpected '$_l'" ;; esac

# === (b) classifier: dedicated verdict, existing verdicts kept ===================================
[ "$(_devin_probe_classify 1 'Error: Upgrade to Pro to access this model (https://devin.ai/pricing)')" = "plan-upgrade-required" ] \
  && ok "classifier: upgrade wording -> plan-upgrade-required" || bad "classifier: upgrade wording misclassified"
[ "$(_devin_probe_classify 0 'pong')" = "up" ] && ok "classifier: pong still up" || bad "classifier: lost up"
[ "$(_devin_probe_classify 1 'weekly usage quota has been exhausted')" = "paid-tier-exhausted" ] \
  && ok "classifier: paid-tier wording kept" || bad "classifier: lost paid-tier-exhausted"
[ "$(_devin_probe_classify 124 '')" = "down-timeout" ] && ok "classifier: timeout kept" || bad "classifier: lost down-timeout"
[ "$(_devin_probe_classify 1 'some other failure')" = "down-error" ] && ok "classifier: generic error kept" || bad "classifier: lost down-error"

# === (c) wiring: plan-tier is checked before the quota families everywhere it matters ============
cls="$(sed -n '/^_devin_probe_classify() {/,/^}/p' "$SRC")"
[ "${cls#*plan-upgrade-required}" != "$cls" ] && [ "${cls#*plan-upgrade-required*paid-tier-exhausted}" != "$cls" ] \
  && ok "classifier order: plan-tier verdict precedes paid-tier-exhausted" || bad "classifier order: plan-tier verdict not first"
free_chain="$(sed -n '/\[ "\$_dv_free" = "1" \]; then/,/^\[ -n "\$_dverr" \] && rm -f/p' "$SRC")"
[ "${free_chain#*_devin_plan_tier_refusal*devin_plan_quota_exhausted}" != "$free_chain" ] \
  && ok "free-tier dispatch: plan-tier checked before plan quota" || bad "free-tier dispatch: plan-tier not checked first"
paid_chain="$(sed -n '/\[ "\$_dv_free" = "0" \] && \[ -n "\$_dverr" \]; then/,/^\[ -n "\$_dverr" \] && rm -f/p' "$SRC")"
[ "${paid_chain#*_devin_plan_tier_refusal*devin_plan_quota_exhausted}" != "$paid_chain" ] \
  && ok "paid dispatch: plan-tier checked before plan quota" || bad "paid dispatch: plan-tier not checked first"
grep -q 'plan-upgrade-required)' "$SRC" && grep -q 'PLAN-GATED' "$SRC" \
  && ok "doctor: plan-upgrade-required verdict is surfaced" || bad "doctor: verdict not surfaced"

echo; echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
