#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_codex_names.sh: sol/terra/luna/astra follow Codex's own model list, neon means Gemini 4 Neon,
# and a bare name no lane knows is refused. Every CLI is a fake on PATH: nothing reaches a model.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-codex-names.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state" RAN="$TMP/ran.log" OSRC_ADVISE_NET=0
mkdir -p "$HOME/.codex" "$OSRC_HOME" "$TMP/bin" "$TMP/work"
unset OSRC_CODEX_MODELS_CACHE CODEX_HOME OSRC_EXCLUDE_MODELS OSRC_PROVIDER OUTSOURCERER_PROVIDER \
  OSRC_PROVIDER_EXPLICIT OUTSOURCERER_EFFORT OUTSOURCERER_DEPTH
for c in devin codex agy claude; do printf '#!/bin/sh\necho "%s $*" >> "$RAN"\n' "$c" > "$TMP/bin/$c"; done
chmod +x "$TMP/bin/"*; export PATH="$TMP/bin:$PATH"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }
lib() { OSRC_SOURCED=1 bash -c 'src="$1"; code="$2"; set --; . "$src" >/dev/null 2>&1; eval "$code"' bash "$SRC" "$1"; }
C="$HOME/.codex/models_cache.json"
# m <slug> <visibility> [upgrade] [levels] -> one model of the list
m() { jq -cn --arg s "$1" --arg v "$2" --arg u "${3:-}" --arg l "${4:-low medium high}" \
  '{slug:$s, visibility:$v, upgrade:(if $u == "" then null else {model:$u} end), supported_reasoning_levels:($l | split(" ") | map({effort:.}))}'; }
list() { jq -cs '{models:.}' > "$C"; }
ids() { lib 'for n in sol terra luna astra; do r="$(resolve_model_row "$n")"; printf "%s " "${r%%|*}"; done'; }
FB="gpt-5.6-sol gpt-5.6-terra gpt-5.6-luna gpt-6.3-astra "
live() { { m gpt-6.3-astra list; m gpt-6.2-sol list; m gpt-6.1-terra list; m gpt-6.1-sol list; m gpt-6-luna list
  m gpt-5.6-sol hide gpt-6.2-sol; m gpt-5.6-terra hide gpt-6.1-terra; m gpt-5.6-luna list; } | list; }

# ---- what the names mean
rm -f "$C"; is "no Codex list: the table" "$(ids)" "$FB"
printf 'not json' > "$C"; is "a broken list: the table" "$(ids)" "$FB"
printf '{"models":[]}' > "$C"; is "an empty list: the table" "$(ids)" "$FB"
live; is "upgrade is followed; a model without one stays" "$(ids)" "gpt-6.2-sol gpt-6.1-terra gpt-5.6-luna gpt-6.3-astra "
is "the tier stays with the name" "$(lib 'resolve_model_row sol; resolve_model_row luna')" "gpt-6.2-sol|cx|frontier
gpt-5.6-luna|cx|mid"
is "no row still offers the replaced id" "$(lib 'printf "%s" "$OSRC_MODEL_TABLE" | grep -c "gpt-5.6-sol\|gpt-5.6-terra"')" 0
is "the replaced id still reaches Codex when named" "$(lib 'lane_from_name gpt-5.6-sol')" cx
is "claudex runs the current Sol by default" "$(lib '_lane_field claudex default_model')" gpt-6.2-sol
{ m gpt-5.6-sol hide gpt-6-sol; m gpt-6-sol hide gpt-7-sol; m gpt-7-sol list; } | list
is "a chain of upgrades is followed to its end" "$(ids | cut -d' ' -f1)" gpt-7-sol
{ m gpt-5.6-sol hide gpt-6-sol; m gpt-6-sol hide gpt-5.6-sol; } | list
is "a loop of upgrades ends" "$(ids | wc -w | tr -d ' ')" 4
{ m gpt-6.9-sol list; m gpt-6.10-sol list; m gpt-9-sol hide; m gpt-6.4-astra list; } | list
is "a table id gone from the list: the newest listed one, compared as numbers" "$(ids)" "gpt-6.10-sol gpt-5.6-terra gpt-5.6-luna gpt-6.4-astra "
m gpt-5.6-sol hide 'x|cc|frontier' | list; is "an upgrade that is not a model id is ignored" "$(ids)" "$FB"
live; printf 'sol|my-sol|cx|mid\n' > "$OSRC_HOME/models.local"
is "a models.local row wins" "$(ids | cut -d' ' -f1)" my-sol; rm -f "$OSRC_HOME/models.local"

# ---- effort floor
fl() { lib "MODEL=$1 EFFORT=$2; _floor_effort_for_model 2>/dev/null; echo \$EFFORT"; }
is "sol floors minimal once it runs GPT-6" "$(fl sol minimal)" low
is "terra floors none" "$(fl terra none)" low
is "luna floors by the levels Codex lists" "$(fl luna minimal)" low
is "a level the model has is kept" "$(fl sol high)" high
is "Claude is not touched" "$(fl opus minimal)" minimal
rm -f "$C"; is "offline sol keeps minimal" "$(fl sol minimal)" minimal; live

# ---- exclude list
xc() { OSRC_EXCLUDE_MODELS="$1" bash "$SRC" exclude check "$2" >/dev/null 2>&1; }
xc gpt-6.3-astra astra && ok "excluding gpt-6.3-astra blocks -m astra" || bad "gpt-6.3-astra excluded, -m astra allowed"
xc gpt-6.2-sol sol && ! xc gpt-5.6-sol sol && ok "sol is blocked by its current id only" || bad "exclude does not follow the Codex list"
xc gemini-4-neon-high neon && ok "excluding gemini-4-neon-high blocks -m neon" || bad "gemini-4-neon-high excluded, -m neon allowed"

# ---- lanes and refusal, through the real dispatch
run() { : > "$RAN"; ( cd "$TMP/work" && OSRC_NO_AUTODETACH=1 OSRC_NO_ADVISE=1 OSRC_CLOUD_ACK=1 bash "$SRC" "$@" </dev/null 2>&1 ); }
run run --spend-ok -m astra 'say hi' >/dev/null
grep -q '^codex .*gpt-6.3-astra' "$RAN" && ! grep -q '^devin' "$RAN" && ok "-m astra runs on Codex" || bad "-m astra: $(tr '\n' ';' < "$RAN")"
run run --spend-ok -m neon 'say hi' >/dev/null
grep -q '^agy ' "$RAN" && ! grep -q '^devin' "$RAN" && ok "-m neon runs on Antigravity" || bad "-m neon: $(tr '\n' ';' < "$RAN")"
for v in run bg; do
  if [ "$v" = bg ]; then o="$(run bg --spend-ok run -m quasar 'say hi')"; rc=$?; else o="$(run run --spend-ok -m quasar 'say hi')"; rc=$?; fi
  [ "$rc" != 0 ] && grep -q 'no lane knows this model name' <<<"$o" && ! grep -qE '^devin .*(-p|--model)' "$RAN" \
    && ok "$v: an unknown bare name is refused, even with --spend-ok" || bad "$v -m quasar rc=$rc: $o"
done
G='_devin_resolve_dynamic() { [ "$1" = newthing ] && echo newthing-high; }; PROVIDER=devin PROVIDER_EXPLICIT=0;'
g() { lib "$G $2 ( _refuse_unknown_bare_name $1 ) >/dev/null 2>&1 && echo go || echo refused"; }
is "an unknown name is refused" "$(g quasar '')" refused
is "a name in Devin's catalog goes" "$(g newthing '')" go
is "a new open-weight release goes" "$(g glm-9 '')" go
is "a vendor id goes" "$(g acme/quasar '')" go
is "a named provider goes" "$(g quasar 'PROVIDER_EXPLICIT=1;')" go
S='PROVIDER=devin PROVIDER_EXPLICIT=0 MODEL_EXPLICIT=1;'
is "session: astra starts Codex" "$(lib "$S MODEL=astra; _session_infer_provider 2>/dev/null; echo \$PROVIDER")" codex
is "session: neon starts Gemini" "$(lib "$S MODEL=neon; _session_infer_provider 2>/dev/null; echo \$PROVIDER")" gemini
is "session: an unknown name is refused" "$(lib "$S MODEL=quasar; ( _session_infer_provider ) >/dev/null 2>&1 && echo go || echo refused")" refused
is "advise looks up a new GPT id under its vendor" "$(lib '_resolve_bench_slug gpt-6.2-sol')" openai/gpt-6.2-sol

echo "---"; echo "test_codex_names: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
