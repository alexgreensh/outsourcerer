#!/usr/bin/env bash
# Offline checks for the exact history rows consumed by advise.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1
set -uo pipefail
S="$(cd "$(dirname "$0")/.." && pwd)"
advice_tmp="$(mktemp -d)" || exit 1
export HOME="$advice_tmp" OSRC_HOME="$advice_tmp/state" OSRC_LEARN_REVERTS=0
mkdir -p "$OSRC_HOME"
trap 'rm -rf "$advice_tmp"' EXIT
. "$S/lib/verdict.sh"
log="$OSRC_HOME/outcomes.jsonl"
ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
row() {
  printf '{"ts":"%s","event":"outcome","task_class":"code","repo_key":"%s","lane":"cx","model":"%s","run_id":"%s","outcome":"%s","reason":"%s"%s}\n' \
    "$ts" "${4:-here}" "${3:-m}" "$1" "$2" "${5:-}" "${6:-}" >>"$log"
}
fold() { _history_fold code here --advice "$log" | LC_ALL=C sort; }
pick() { _history_pick "$(fold)" cx "$1" --details; }
fail=0
check() {
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1 got [$2] expected [$3]"; fail=1; fi
}
row a failed
row b failed
check 'two failures cannot lower a lane or model' "$(pick m)" '1.00|2.00|0.00|global|2|0|3|0'
row c failed
check 'three failures lower this model' "$(pick m@high)" '0.80|3.00|0.00|repo (this model)|3|0|3|0'
check 'new model inherits this lane' "$(pick other)" '0.80|3.00|0.00|repo|3|0|3|0'
before="$(fold)"
check 'both quality rows present before adding noise' "$(printf '%s\n' "$before" | cut -d'|' -f1 | paste -sd ' ' -)" 'HM H'
for status in completed_unverified unverified blocked abandoned unknown; do
  row a "$status"
  row "$status" "$status" other
  check "$status leaves both quality scores and counts alone" "$(fold)" "$before"
done
row p blocked m here provider_error
check 'availability only' "$(pick m)" '0.80|3.00|0.00|repo (this model)|3|0|3|1'
: >"$log"
for i in a b c; do row "$i" passed m elsewhere; done
check 'all repos can raise a model' "$(pick m)" '1.12|3.00|3.00|global (this model)|3|3|3|0'
row a reverted m elsewhere '' ',"survival_sha":"abc"'
check 'automatic revert ignored by default' "$(pick m)" '1.12|3.00|3.00|global (this model)|3|3|3|0'
check 'opt-in replaces one pass' "$(OSRC_LEARN_REVERTS=1 pick m)" '0.99|3.00|2.00|global (this model)|3|2|3|0'
check 'other models keep lane prior' "$(OSRC_LEARN_REVERTS=1 pick other)" '1.12|3.00|3.00|global|3|3|3|0'
: >"$log"
old="$(jq -nr 'now - 60*86400 | todateiso8601')"
for i in a b c; do ts="$old" row "$i" passed; done
check 'three old passes retain raw counts despite decay' "$(pick m)" '1.07|1.50|1.50|global (this model)|3|3|3|0'
row d failed other elsewhere
row e failed other elsewhere
check 'two results on a model still use the qualified lane' "$(pick other)" '0.88|3.50|1.50|global|5|3|3|0'
# Exercise the real scorer and both renderers with an empty benchmark cache.
export OSRC_ADVISE_CONSERVE=0 OSRC_LANE_LIMIT_GATE=0 OSRC_MODELS_AUTO_REFRESH=0 OSRC_ADVISE_ROUTER=0
unset OPENROUTER_API_KEY
. "$S/outsourcerer.sh" >/dev/null 2>&1
set +e
export OSRC_BENCH_JSON="$HOME/none.json" OSRC_MODELS_JSON="$HOME/none2.json"
check 'empty benchmark path pinned' "$OSRC_BENCH_JSON" "$HOME/none.json"
: >"$log"
task="fix a bug in the api endpoint and add unit test"
initial="$(cmd_advise --json "$task")"
check 'empty history stays neutral' "$(jq '[.history.multiplier,.history.verified,.history.passed] == [1,0,0]' <<<"$initial")" true
lane="$(jq -er '.recommendation.lane' <<<"$initial")" || exit 1
model="$(jq -er '.recommendation.model' <<<"$initial")" || exit 1
for i in 1 2; do record_outcome passed "" "" "job$i" "$lane" "${model%@*}" code 123; done
record_outcome blocked provider_error "" outage "$lane" "${model%@*}" code 123
report="$(cmd_advise --json "$task")"
check 'real pick stays neutral' "$(jq '[.history.multiplier,.history.verified,.history.passed,.availability.provider_errors_24h] == [1,2,2,1]' <<<"$report")" true
check 'too little history explained' "$(jq -r .history.explanation <<<"$report")" 'Too little history to count (2 verified, 3 needed).'
record_outcome passed "" "" job3 "$lane" "${model%@*}" code 123
report="$(cmd_advise "$task")"
check 'human explanation' "$(printf '%s\n' "$report" | grep 'history:')" '   history: +12% to quality for this model across all repos (3 verified, 3 passed).'
check 'provider failures labelled separately' "$(printf '%s\n' "$report" | grep 'availability:')" "   availability: $lane provider errors in 24h = 1"

# Score on OpenRouter, then move the same model to Devin's free plan.
export OSRC_ADVISE_ROUTER=1
mkdir -p "$OSRC_HOME/catalogs"
echo '{"families":[{"family_uid":"turbo-9","aliases":[],"variants":[{"model_uid":"turbo-9","cost_summary":"Free"}]}]}' >"$OSRC_HOME/catalogs/dv.raw.json"
echo '{"data":[{"id":"z-ai/turbo-9","pricing":{"prompt":"0.000002","completion":"0.000008"}}]}' >"$OSRC_MODELS_JSON"
echo '{"data":[{"model_permaslug":"z-ai/turbo-9","intelligence_index":97,"coding_index":97,"agentic_index":97}]}' >"$OSRC_BENCH_JSON"
: >"$(_outcomes_current)"
for i in 1 2 3; do record_outcome passed "" "" "win$i" or z-ai/turbo-9 code 123; done
for i in 1 2 3; do record_outcome blocked provider_error "" "dv$i" dv turbo-9 code 123; done
routed() { cmd_advise --effort max "$@" "$task"; }
report="$(routed --json)"
check 'history stays on the scored model' "$(jq -r '[.recommendation.lane,.history.lane,.history.passed]|join(" ")' <<<"$report")" 'dv or 3'
check 'availability follows the recommendation' "$(jq -r '[.availability.lane,.availability.provider_errors_24h]|join(" ")' <<<"$report")" 'dv 3'
report="$(routed)"
check 'routed warning' "$(grep 'availability:' <<<"$report")" '   availability: dv provider errors in 24h = 3'
: >"$(_outcomes_current)"
for i in 1 2; do record_outcome blocked provider_error "" "or$i" or z-ai/turbo-9 code 123; done
report="$(routed --json)"
check 'healthy destination ignores scoring lane errors' "$(jq -r '[.recommendation.lane,.availability.lane,.availability.provider_errors_24h]|join(" ")' <<<"$report")" 'dv dv 0'
report="$(routed)"
check 'no stale warning' "$(grep 'availability:' <<<"$report")" ''
exit "$fail"
