#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_lane_fallback.sh — availability-aware routing + --effort strip (no CLI leak).
# Exercises the pure helpers offline + asserts the routing wire-in via source inspection.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# Extract + eval only the pure functions (avoid running main).
. "$SCRIPT_DIR/../lib/cloud-consent.sh"
eval "$(sed -n '/^parse_model() {/,/^}/p' "$SRC")"
# parse_model calls the --with validator; extract it (and the noglob splitter it uses) too, otherwise
# the guard is silently undefined here and the suite stays green with it inert.
eval "$(sed -n '/^_words_noglob() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_validate_with_token() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_model_for() {/,/^}/p' "$SRC")"
# _devin_model_for's deepseek arm now folds the run's effort into the launchable variant id,
# so its helper must be in scope too or the suffix comes back empty.
eval "$(sed -n '/^_deepseek_effort_suffix() {/,/^}/p' "$SRC")"
DEFAULT_MODEL="glm-5.2"; OUTSOURCERER_EFFORT=""
die(){ echo "unexpected die: $*" >&2; return 1; }

# --- Scenario 1: parse_model strips --effort (the Devin CLI crash fix). ---
parse_model -m swe-1.7 --effort high "do the thing"
[ "${REST[*]}" = "do the thing" ] && ok "parse_model strips --effort from the prompt" || bad "REST leaked flags: [${REST[*]}]"
[ "$EFFORT" = "high" ] && ok "parse_model captures EFFORT for the advisory" || bad "EFFORT not captured"
[ "$MODEL" = "swe-1.7" ] && ok "parse_model keeps -m model" || bad "MODEL wrong: $MODEL"

# --- Scenario 2: parse_model strips --tier/--with/--allow-downgrade/--cloud-ack too. ---
OSRC_ALLOW_DOWNGRADE=0; OSRC_CLOUD_ACK=0
parse_model -m glm --tier capable --with skills=x --allow-downgrade --cloud-ack "task body"
[ "${REST[*]}" = "task body" ] && ok "parse_model strips all osrc flags (only prompt in REST)" || bad "flags leaked: [${REST[*]}]"
[ "$OSRC_ALLOW_DOWNGRADE" = "1" ] && ok "--allow-downgrade consumed" || bad "--allow-downgrade not set"
[ "$OSRC_CLOUD_ACK" = "0" ] && ok "--cloud-ack consumed without overriding zero" || bad "--cloud-ack overrode zero"

# A fallback reconstruction must not promote an implicit provider to an explicit one.
PROVIDER=devin; PROVIDER_EXPLICIT=0
parse_model -m glm "task body"
[ "$PROVIDER_EXPLICIT" = "0" ] && ok "model reconstruction preserves implicit provider provenance" || bad "fallback reconstruction changed provider provenance"
grep -q 'OSRC_PROVIDER_EXPLICIT="${PROVIDER_EXPLICIT:-0}"' "$SRC" && grep -q '_run_provider=()' "$SRC" && ok "detached jobs preserve provider provenance" || bad "detached provider provenance missing"
# The provider+alias rebuild now lives in the shared _fb_rebuild_argv helper (used by both the transport
# hop and the quota-skip hop); assert it still rebuilds the provider from the lane together with -m.
grep -q '_fallback_provider_for_lane' "$SRC" && grep -q 'local _new=(--provider "$_provider" -m "$_fb_alias")' "$SRC" \
  && ok "fallback rebuilds provider and explicit provenance together" || bad "fallback can retain mismatched provider provenance"

# --- Scenario 3: _devin_model_for maps the dual-lane model, empty for OR-only. ---
[ "$(_devin_model_for glm)" = "glm-5.2" ] && ok "glm -> Devin sibling glm-5.2" || bad "glm sibling wrong"
[ "$(_devin_model_for z-ai/glm-5.2)" = "glm-5.2" ] && ok "z-ai/glm-5.2 -> Devin sibling" || bad "OR-id sibling wrong"
[ -z "$(_devin_model_for hy3)" ] && ok "hy3 has no Devin sibling (OR-only)" || bad "hy3 wrongly mapped"
# deepseek became dual-lane when Devin added deepseek-v4-pro. The static sibling now names a
# LAUNCHABLE EFFORT VARIANT rather than the bare family id: Devin ships DeepSeek V4 Pro as
# -low/-high/-max, so the family id launches on whichever effort Devin picks. With no effort
# pinned the sibling folds to -high (verified against `devin models list --format json`, 2026-08-15).
[ "$(_devin_model_for deepseek)" = "deepseek-v4-pro-high" ] && ok "deepseek maps to Devin variant deepseek-v4-pro-high" || bad "deepseek Devin sibling wrong: '$(_devin_model_for deepseek)'"
[ -z "$(_devin_model_for hy3)" ] && ok "hy3 has no Devin sibling (OR-only)" || bad "hy3 wrongly mapped"
[ -z "$(_devin_model_for sol)" ] && ok "sol (single-lane) no Devin sibling" || bad "sol wrongly mapped"

# --- Scenario 4: routing wire-in present (availability-aware reroute + ORIG model rewrite). ---
grep -q '_devin_model_for "$MODEL"' "$SRC" && ok "route_delegate consults _devin_model_for in the or) case" || bad "reroute not wired"
grep -q 'served by BOTH OpenRouter and Devin' "$SRC" && ok "reroute prints the dual-lane banner" || bad "reroute banner missing"
grep -q 'ORIG\[$((_i+1))\]="$_dvm"' "$SRC" && ok "reroute rewrites the model token in ORIG for the Devin lane" || bad "ORIG model rewrite missing"

# --- Scenario 5: Devin effort is advisory and never masquerades as a native flag. ---
grep -q 'advisory: prompt directive; Devin lane has no native effort knob' "$SRC" && ok "Devin lane labels effort advisory" || bad "Devin effort advisory missing"
# The Devin CLI invocation must NOT include an unsupported --effort flag.
# The call moved into lib/devin-mcp.sh (_osrc_dv_job, lean MCP HOME) and lib/task-perm.sh
# (_osrc_dv_headless); outsourcerer.sh only calls _osrc_dv_job. Anchor every copy, then run it.
DVLIBS="$SCRIPT_DIR/../lib/devin-mcp.sh $SCRIPT_DIR/../lib/task-perm.sh"
dv_hits="$(grep -h 'devin --model "$MODEL" --permission-mode "$perm" ${sbx\[@\]+"${sbx\[@\]}"} --respect-workspace-trust false -p' $DVLIBS | wc -l | tr -d ' ')"
dv_effort="$(grep -hE 'devin --model "\$MODEL"' "$SRC" $DVLIBS | grep -c -- '--effort')"
grep -q '_osrc_dv_job "$_dverr" "$perm" ${sbx' "$SRC" \
  && [ "$dv_hits" -ge 2 ] \
  && [ "$dv_effort" = 0 ] \
  && ok "devin CLI invocation unchanged (no --effort arg)" || bad "devin CLI invocation altered unexpectedly"
. "$SCRIPT_DIR/lib_devin_launch.sh"
DVT="$OSRC_TEST_ROOT/dv"   # inside the sandbox root (lib_sandbox.sh)
for m in lean full; do
  dv_launch_probe "$DVT/$m" "$SRC" "$m"
  [ "$(dv_launch_expected "$DVT/$m/home")" = "$(cat "$DVT/$m/argv" 2>/dev/null)" ] \
    && ok "devin launch ($m MCP): argv identical to the pre-lib inline call" \
    || bad "devin launch ($m MCP): argv differs: $(tr '\n' ' ' < "$DVT/$m/argv" 2>/dev/null)"
done
rm -rf "$DVT"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
