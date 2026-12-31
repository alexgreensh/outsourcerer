#!/usr/bin/env bash
# test_live_models.sh: names that must not be pinned to a version read the live catalogs. gemini-flash*
# and gemini-neon, `glm`, the Devin free label and health probe, the shipped flows and the default
# `loop escalate` ladder. Hermetic: own HOME and OSRC_HOME, stub agy and devin, no network.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
FLOWS="$SCRIPT_DIR/../../references/flows"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed (the catalogs need it)"; exit 0; }
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 -> got:'$2' want:'$3'"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 -> '$3' not in: $(printf '%s' "$2" | tail -c 400)" ;; esac; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/userhome"
export HOME="$T/userhome"
cat > "$T/bin/agy" <<STUB
#!/bin/sh
if [ "\$1" = models ]; then [ -s "$T/agy.list" ] || exit 1; echo "Fetching available models..."; cat "$T/agy.list"; exit 0; fi
echo "\$*" >> "$T/agy.calls"; echo ok
STUB
cat > "$T/bin/devin" <<STUB
#!/bin/sh
echo "\$*" >> "$T/devin.calls"
case "\$1" in models) exit 1 ;; help) echo "Usage: devin" ;; *) echo PONG ;; esac
STUB
chmod +x "$T/bin/agy" "$T/bin/devin"

# run <home> <ttl> <snippet>: the engine sourced from its own folder, stderr to $T/err.
run() {
  mkdir -p "$T/$1"
  env -u OSRC_AGY_FLASH_DEFAULT -u OSRC_AGY_PRO_DEFAULT -u OSRC_ESCALATE_LADDER -u OUTSOURCERER_MODEL -u OR_OFFLOAD_CHAIN \
    -u OSRC_DEVIN_PROBE_MODEL -u OSRC_DEVIN_PROBE_MODEL_ALT -u EFFORT -u OUTSOURCERER_EFFORT \
    HOME="$T/userhome" OSRC_HOME="$T/$1" OSRC_CATALOG_TTL="$2" OSRC_EXCLUDE_MODELS="${EXCL:-}" PATH="$T/bin:$PATH" \
    bash -c 'OSRC_SOURCED=1 . "'"$SRC"'" >/dev/null 2>&1; '"$3" 2>"$T/err"
}

# ---- Gemini -------------------------------------------------------------------------------------
printf 'gemini-4-%s\tx\n' neon-high neon-low carbon-high hydrogen-high hydrogen-medium hydrogen-low > "$T/agy.list"
eq "no flash served: gemini-flash runs the light model" "$(run g1 300 '_agy_model_token gemini-flash')" gemini-4-hydrogen-medium
has "the stand-in is announced" "$(cat "$T/err")" "agy serves no flash model today"
eq "gemini-flash-lite runs its low rung" "$(run g1 300 '_agy_model_token gemini-flash-lite')" gemini-4-hydrogen-low
eq "a retired dated flash id gets the same model" "$(run g1 300 '_agy_model_token gemini-3.8-flash')" gemini-4-hydrogen-medium
eq "a pin still wins" "$(run g1 300 'OSRC_AGY_FLASH_DEFAULT=gemini-9-x _agy_model_token gemini-flash')" gemini-9-x
printf 'gemini-4-%s\tx\n' neon-high carbon-high > "$T/agy.list"
eq "no flash and no light model: nothing is resolved" "$(run g2 300 '_agy_model_token gemini-flash || printf refused')" refused
has "the refusal says what to do" "$(cat "$T/err")" "OSRC_AGY_FLASH_DEFAULT=<id>"
: > "$T/agy.calls"
run g2 300 'PROVIDER=gemini OSRC_GEMINI_VEHICLE=agy MODEL=gemini-flash MODEL_EXPLICIT=1 RESOLVED_ID=gemini-flash; REST=("say hi"); delegate_gmnative auto' >/dev/null
has "the lane says nothing was launched" "$(cat "$T/err")" "Nothing was launched"
eq "the lane launches nothing when no model resolves" "$(grep -c -- '--model' "$T/agy.calls")" 0
printf 'gemini-%s\tx\n' 4-neon-high 4.5-neon-high 4.10-neon-high 4.10-neon-low 4-carbon-high > "$T/agy.list"
eq "gemini-neon is the newest neon, compared as numbers" "$(run g3 300 'r="$(resolve_model_row gemini-neon)"; _agy_model_token "${r%%|*}" gemini-neon')" gemini-4.10-neon-high
eq "neon is the same newest neon" "$(run g3 300 'r="$(resolve_model_row neon)"; _agy_model_token "${r%%|*}" neon')" gemini-4.10-neon-high
eq "neon keeps the asked effort rung" "$(run g3 300 'EFFORT=low; _agy_model_token gemini-4-neon-high neon')" gemini-4.10-neon-low
eq "an explicit served neon id is left alone" "$(run g3 300 '_agy_model_token gemini-4-neon-high gemini-4-neon-high')" gemini-4-neon-high
printf 'gemini-5-%s\tx\n' hydrogen-medium neon-high > "$T/agy.list"
run g4 300 '_agy_models_list' >/dev/null; : > "$T/agy.list"; touch -t 202001010000 "$T/g4/agy-models.txt"; rm -rf "$T/g4/catalogs"
eq "agy silent: its last saved list is used" "$(run g4 0 '_agy_model_token gemini-flash')" gemini-5-hydrogen-medium
has "and the notice says it was not checked" "$(cat "$T/err")" "could not be checked"

# ---- Devin free label and probe -------------------------------------------------------------------
mkdir -p "$T/d1/catalogs"
cat > "$T/d1/catalogs/dv.raw.json" <<'JSON'
{"families":[
 {"family_uid":"swe-9","variants":[{"model_uid":"swe-9-high","cost_tier":"Free"},{"model_uid":"swe-9-low","cost_tier":"Free"}]},
 {"family_uid":"swe-2","variants":[{"model_uid":"swe-2-high","cost_tier":"High cost"}]},
 {"family_uid":"glm-5-2","variants":[{"model_uid":"glm-5-2","cost_tier":"Low cost"}]},
 {"family_uid":"glm-5-10","variants":[{"model_uid":"glm-5-10-high","cost_tier":"Low cost"}]},
 {"family_uid":"glm-5-10-flash","variants":[{"model_uid":"glm-5-10-flash-high","cost_tier":"Low cost"}]},
 {"family_uid":"deepseek-v4-pro","variants":[{"model_uid":"deepseek-v4-pro-high","cost_tier":"Low cost"}]}
]}
JSON
jq '[.families[].variants[].model_uid]' "$T/d1/catalogs/dv.raw.json" > "$T/d1/catalogs/dv.json"
for m in glm-5.2 glm-5-2 swe-1.7 swe-1-7 deepseek-v4-pro swe-2-high; do
  eq "live catalog: $m is not labelled free" "$(run d1 999999 "_devin_is_free_model $m && echo free || echo paid")" paid
done
eq "live catalog: swe-9-high is labelled free" "$(run d1 999999 '_devin_is_free_model swe-9-high && echo free || echo paid')" free
for m in glm-5.2 swe-1-7 deepseek-v4-pro; do
  eq "no catalog: $m is not labelled free" "$(run d0 300 "_devin_is_free_model $m && echo free || echo paid")" paid
done
eq "the probe asks a live Free model" "$(run d1 999999 _devin_probe_pick)" swe-9-high
eq "no catalog: the probe never asks a paid GLM" "$(run d0 300 _devin_probe_pick)" swe-2-high
cp -R "$T/d1" "$T/d2"; rm -f "$T/d2/.devin-free-ids"; touch -t 202001010000 "$T/d2/catalogs/dv.json" "$T/d2/catalogs/dv.raw.json"
: > "$T/devin.calls"
eq "old catalog marks the offline ids paid: nothing is probed" "$(run d2 60 '_devin_free_probe >/dev/null; printf %s $?')" 3
eq "and no request left the machine" "$(grep -c -- '--model' "$T/devin.calls")" 0
eq "messages name the live Free models" "$(run d1 999999 _live_free_names)" "swe-9-high, swe-9, swe-9-low"

# ---- glm and the dead alias ------------------------------------------------------------------------
mkdir -p "$T/o1" "$T/o2"
printf '{"data":[%s]}' '{"id":"z-ai/glm-5.4"},{"id":"z-ai/glm-5.10"},{"id":"z-ai/glm-5.2"},{"id":"z-ai/glm-6v-turbo"},{"id":"z-ai/glm-7-flash"},{"id":"z-ai/glm-5.11:free"}' > "$T/o1/models.json"
cp "$T/o1/models.json" "$T/o2/"; echo 'glm|z-ai/glm-4.6|or|capable' > "$T/o2/models.local"
eq "glm is the newest plain release" "$(run o1 300 'resolve_model_row glm')" "z-ai/glm-5.10|or|capable"
eq "its exact id is a known row" "$(run o1 300 'resolve_model_row z-ai/glm-5.10')" "z-ai/glm-5.10|or|capable"
eq "the default chain starts with it" "$(run o1 300 'printf %s "${OR_CHAIN_DEFAULT%%,*}"')" z-ai/glm-5.10
eq "a models.local glm row still wins" "$(run o2 300 'resolve_model_row glm')" "z-ai/glm-4.6|or|capable"
eq "no catalog: the written fallback" "$(run d0 300 'resolve_model_row glm')" "z-ai/glm-5.2|or|capable"
eq "glm on Devin is the newest GLM family there" "$(run d1 999999 '_devin_model_for glm')" glm-5-10
eq "hy3 is gone from the table" "$(run d0 300 'resolve_model_row hy3; resolve_model_row tencent/hy3:free')" ""
eq "no launch script names it" "$(grep -l 'tencent/hy3' "$SRC" "$SCRIPT_DIR"/../run-or-*.sh | wc -l | tr -d ' ')" 0

# ---- defaults that must follow the live Free pick ----------------------------------------------------
eq "loop escalate: haiku, live Free default, fable" "$(run d1 999999 '_escalate_ladder | paste -sd , -')" haiku,swe-9-high,fable
eq "every default rung is accepted" "$(run d1 999999 '_escalate_ladder_report | cut -f4 | paste -sd , -')" cc,dv,cc
for f in council-build spec-build best-of-n; do
  out="$(run d1 999999 '_ff_flow_expand "$(cat "'"$FLOWS/$f.json"'")" "{\"goal\":\"g\",\"check\":\"\",\"setup\":\"\",\"n\":\"3\"}"')"
  got="$(printf '%s' "$out" | jq -r '[.[] | select(.verb == "edit" and .shape == "ship") | .cands[0]] | .[0]' 2>/dev/null)"
  eq "flow $f: the first build runs the live Free default" "$got" swe-9-high
  eq "flow $f names no pinned Devin or GLM id" "$(grep -cE '"(glm|swe|kimi|deepseek)[^"]*"' "$FLOWS/$f.json")" 0
done

echo "---- $pass passed, $fail failed ----"
[ "$fail" -eq 0 ]
