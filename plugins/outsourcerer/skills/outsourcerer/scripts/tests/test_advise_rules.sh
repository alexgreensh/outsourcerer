#!/usr/bin/env bash
# test_advise_rules.sh: what `advise` ranks by (lib/advise-rules.sh): a plan already paid for beats
# pay-per-use cash, a benchmark feed missing the usual index is scored on the next real one, lanes
# that bill per use are not called a plan, and `estimate` prices Opus from the cached catalog.
# Offline: seeded caches, refreshers stubbed.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "SKIP: jq and python3 needed"; exit 0; }
T="$(mktemp -d)" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T/h" OSRC_HOME="$T/o" CODEX_HOME="$T/h/.codex" OSRC_ADVISE_AUTO_REFRESH=0 OSRC_ADVISE_CONSERVE=0 OSRC_LANE_LIMIT_GATE=0
mkdir -p "$HOME" "$OSRC_HOME/catalogs" "$CODEX_HOME"
unset OPENROUTER_API_KEY OPENAI_API_KEY CODEX_API_KEY OPENAI_BASE_URL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL OUTSOURCERER_EFFORT
. "$DIR/../outsourcerer.sh" >/dev/null 2>&1
refresh_benchmarks() { return 1; }; refresh_models() { return 1; }; _models_refresh_if_stale() { :; }
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
ck() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }
# A short table keeps each run fast; the ids are real rows of the shipped one.
OSRC_MODEL_TABLE="
opus|opus|cc|frontier
sol|gpt-5.6-sol|cx|frontier
glm-5.2|glm-5.2|dv|capable
kimi|kimi-k3|dv|capable
swe-2-high|swe-2-high|dv|capable
"
TASK="refactor the authentication module"
adv() { cmd_advise --json "$@" 2>"$T/err"; }
model() { printf '%s' "$1" | jq -r '.recommendation.model'; }

# A feed shaped like today's: coding_index and agentic_index empty on every row.
cat > "$OSRC_BENCH_JSON" <<'JSON'
{"data":[
 {"model_permaslug":"anthropic/claude-opus-5.5-20260921","intelligence_index":55,"coding_index":null,"agentic_index":null,"coding_agent_index":58,"pricing":{"prompt":"0.000004","completion":"0.00002"}},
 {"model_permaslug":"acme/cheap-1-20261201","intelligence_index":50,"coding_index":null,"agentic_index":null,"coding_agent_index":60,"pricing":{"prompt":"0.0000001","completion":"0.0000002"}},
 {"model_permaslug":"acme/weak-1-20261201","intelligence_index":20,"coding_index":null,"agentic_index":null,"coding_agent_index":20,"pricing":{"prompt":"0.0000001","completion":"0.0000002"}}
],"meta":{"as_of":"2026-12-20T00:00:00.000Z"}}
JSON
cat > "$OSRC_MODELS_JSON" <<'JSON'
{"data":[
 {"id":"acme/cheap-1","pricing":{"prompt":"0.0000001","completion":"0.0000002"}},
 {"id":"acme/weak-1","pricing":{"prompt":"0.0000001","completion":"0.0000002"}},
 {"id":"anthropic/claude-opus-4.1","pricing":{"prompt":"0.000015","completion":"0.000075"}},
 {"id":"anthropic/claude-opus-5.6:batch","pricing":{"prompt":"0.000002","completion":"0.00001"}},
 {"id":"anthropic/claude-opus-5.6","pricing":{"prompt":"0.000004","completion":"0.00002"}}
]}
JSON

# --- empty index: scored on the next real field, never on tier stand-ins ---
j="$(adv "$TASK")"
ck "code task falls back to coding_agent_index" "$(jq -r .score_field <<<"$j")" coding_agent_index
ck "the pick has a measured score" "$(jq -r .recommendation.measured <<<"$j")" true
ck "a measured plan model wins over stand-ins and cash" "$(model "$j")" opus
ck "shortlist leads with the pick" "$(jq -r '.shortlist[0].model' <<<"$j")" opus
j="$(adv "orchestrate a multi-step workflow with tool calls")"
ck "agentic task falls back too" "$(jq -r '[.category,.score_field]|join(" ")' <<<"$j")" "agentic coding_agent_index"
out="$(cmd_advise "$TASK" 2>/dev/null)"
grep -q 'scored on: coding_agent_index .*no usable coding_index' <<<"$out" && ok "the substitute field is stated" || bad "substitute field not stated"
cp "$OSRC_BENCH_JSON" "$T/bench"
jq 'del(.data[].coding_agent_index)' "$T/bench" > "$OSRC_BENCH_JSON"
ck "then intelligence_index" "$(adv "$TASK" | jq -r .score_field)" intelligence_index
jq '.data=[]' "$T/bench" > "$OSRC_BENCH_JSON"
j="$(adv "$TASK")"
ck "nothing measured: flagged" "$(jq -r .recommendation.measured <<<"$j")" false
grep -q 'no benchmark data' <<<"$(jq -r .recommendation.reason <<<"$j")" && ok "nothing measured: the reason says no benchmark data" || bad "stand-in pick not labelled: $(jq -r .recommendation.reason <<<"$j")"
cp "$T/bench" "$OSRC_BENCH_JSON"

# --- plan before cash, on live-source rows ---
mkdir -p "$OSRC_ADVISE_DIR"
row() { printf '{"source":"cursorbench","name":"%s","family":"%s","effort":"%s","matched":true,"score":%s,"cost":%s,"tokens":100000}\n' "$1" "$1" "$2" "$3" "$4"; }
opusfam="$(printf '%s\n' "$(_claude_ids_load; _adv_lane_id cc opus opus)" | python3 -I "$DIR/../lib/advise_parse.py" norm | cut -f2)"
cheapfam="$(printf 'acme/cheap-1\n' | python3 -I "$DIR/../lib/advise_parse.py" norm | cut -f2)"
{ row "$opusfam" medium 60 4.0; row "$cheapfam" medium 61 0.17; } > "$OSRC_ADVISE_DIR/rows.jsonl"
j="$(adv "$TASK")"
ck "a qualifying plan model beats a cheaper cash one" "$(jq -r '.recommendation|[.alias,.lane]|join(" ")' <<<"$j")" "opus cc"
ck "the pick is marked plan-covered" "$(jq -r .factors.plan_covered <<<"$j")" true
ck "shortlist leads with the plan pick" "$(jq -r '.shortlist[0].alias' <<<"$j")" opus
out="$(cmd_advise "$TASK" 2>"$T/err")"
grep -q 'cost:    \$0 cash, on your plan (at list price: \$4.00/task' <<<"$out" && ok "cost line: \$0 cash plus the list price" || bad "cost line: $(grep 'cost:' <<<"$out")"
ck "no internal error with no lane parked" "$(cat "$T/err")" ""
ck "OSRC_ADVISE_PLAN_FIRST=0 ranks on list price" "$(OSRC_ADVISE_PLAN_FIRST=0 adv "$TASK" | jq -r .recommendation.alias)" acme/cheap-1
{ row "$opusfam" medium 30 4.0; row "$cheapfam" medium 61 0.17; } > "$OSRC_ADVISE_DIR/rows.jsonl"
ck "a plan model below the bar does not win" "$(adv "$TASK" | jq -r .recommendation.alias)" acme/cheap-1

# --- a plan lane that bills per use is not a plan ---
{ row "$opusfam" medium 60 4.0; row "$cheapfam" medium 61 0.17; } > "$OSRC_ADVISE_DIR/rows.jsonl"
ck "an API-key Claude lane competes as cash" "$(ANTHROPIC_API_KEY=sk-test-fixture adv "$TASK" | jq -r .recommendation.alias)" acme/cheap-1
printf '%s' '{"families":[{"family_uid":"glm-5.2","variants":[{"model_uid":"glm-5-2","cost_tier":"Low cost"},{"model_uid":"glm-5-2-max","cost_tier":"Low cost"}]},{"family_uid":"swe-2","variants":[{"model_uid":"swe-2-high","cost_tier":"Free"},{"model_uid":"swe-2-high-priority","cost_tier":"High cost"}]},{"family_uid":"kimi-k3","variants":[{"model_uid":"kimi-k3-high"}]}]}' > "$OSRC_HOME/catalogs/dv.raw.json"
b="$(_adv_billed_rows "$OSRC_MODEL_TABLE" 2>/dev/null)"
ck "Devin ids the catalog prices are per-use; Free and untagged ones are not" "$(grep -E 'glm-5.2|swe-2|kimi' <<<"$b")" "V|dv|glm-5.2"

# --- estimate ---
ck "Opus is priced from the newest catalog row" "$(_osrc_opus_list_price 2>/dev/null)" "0.000004|0.00002|anthropic/claude-opus-5.6"
e="$(cmd_estimate "small task" 2>/dev/null | grep 'OPUS')"
case "$e" in *'$4/M in, $20/M out'*) ok "estimate shows the catalog price" ;; *) bad "estimate: $e" ;; esac
rm -f "$OSRC_MODELS_JSON"
case "$(_osrc_estimate_opus_line 100 2>/dev/null)" in *'no cached Opus price'*) ok "no catalog: no invented Opus price" ;; *) bad "estimate invented a price without a catalog" ;; esac

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
