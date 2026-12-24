#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_model_catalog.sh: models.json refreshes by age without blocking, and the current Claude ids
# come from it. curl is a fake on PATH: nothing here reaches the network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-model-catalog.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state" CURL_LOG="$TMP/curl.log" CURL_BODY="$TMP/body.json"
export OSRC_ADVISE_DIR="$OSRC_HOME/advise"
mkdir -p "$HOME" "$OSRC_ADVISE_DIR" "$TMP/bin"
unset OSRC_MODELS_TTL OSRC_ADVISE_NET OSRC_ADVISE_AUTO_REFRESH OSRC_EXCLUDE_MODELS
export OSRC_MODELS_AUTO_REFRESH=1
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

cat > "$TMP/bin/curl" <<'SH'
#!/bin/sh
echo call >> "$CURL_LOG"
sleep "${CURL_SLEEP:-0}"
[ -f "$CURL_BODY" ] || exit 7
while [ $# -gt 0 ]; do [ "$1" = -o ] && cp "$CURL_BODY" "$2"; shift; done
SH
chmod +x "$TMP/bin/curl"; export PATH="$TMP/bin:$PATH"

ago() { touch -t "$(date -v-"$1"H +%Y%m%d%H%M 2>/dev/null || date -d "$1 hours ago" +%Y%m%d%H%M)" "$2"; }
J="$OSRC_HOME/models.json"; LOCK="$OSRC_HOME/.models-refresh.lock"
lib() { OSRC_SOURCED=1 bash -c 'src="$1"; code="$2"; set --; . "$src" >/dev/null 2>&1; eval "$code"' bash "$SRC" "$1"; }
cat_json() { local i s=""; for i in "$@"; do s="${s:+$s,}{\"id\":\"$i\"}"; done; printf '{"data":[%s]}' "$s"; }
calls() { if [ -f "$CURL_LOG" ]; then wc -l < "$CURL_LOG" | tr -d ' '; else echo 0; fi; }
reset() { rm -rf "$J" "$LOCK" "$CURL_LOG" "$CURL_BODY"; }
old() { touch -t 202601010000 "$1"; }
GO='_models_refresh_if_stale; wait'

# ---- refresh by age
reset; cat_json old/x > "$J"; old "$J"; cat_json new/x > "$CURL_BODY"; lib "$GO"
is "an old catalog is replaced" "$(jq -r '.data[0].id' "$J")" new/x
[ ! -d "$LOCK" ] && ok "the lock goes after a good refresh" || bad "lock left behind"
lib "$GO"; is "a fresh catalog is not fetched again" "$(calls)" 1
reset; cat_json new/x > "$CURL_BODY"; lib "$GO"; is "a pick never fetches a missing catalog" "$(calls)" 0
lib '_models_refresh_if_stale bootstrap; wait'; is "brief fetches a missing catalog" "$(calls) $(jq -r '.data[0].id' "$J")" "1 new/x"
reset; cat_json old/x > "$J"; ago 2 "$J"
lib "$GO"; is "a 2 hour old catalog is fresh by default" "$(calls)" 0
OSRC_MODELS_TTL=3600 lib "$GO"; is "OSRC_MODELS_TTL shortens the age" "$(calls)" 1
for h in 23:0 25:1; do
  reset; cat_json old/x > "$J"; ago "${h%:*}" "$J"; lib "$GO"; is "the default age is one day: ${h%:*} hours old" "$(calls)" "${h#*:}"
  reset; cat_json old/x > "$J"; ago "${h%:*}" "$J"; OSRC_MODELS_TTL=soon lib "$GO"; is "a bad OSRC_MODELS_TTL means one day: ${h%:*} hours old" "$(calls)" "${h#*:}"
done

# ---- fail open
reset; cat_json old/x > "$J"; old "$J"; lib "$GO"; lib "$GO"
is "offline keeps the old catalog" "$(jq -r '.data[0].id' "$J")" old/x
is "offline tries once, then backs off" "$(calls)" 1
old "$LOCK"; lib "$GO"; is "it tries again after the backoff" "$(calls)" 2
for body in '{"data":[]}' '{"error":"x"}' 'not json'; do
  reset; cat_json old/x > "$J"; old "$J"; printf '%s' "$body" > "$CURL_BODY"; lib "$GO"
  is "a bad answer ($body) never replaces the catalog" "$(jq -r '.data[0].id' "$J")" old/x
done
is "no temp files are left" "$(ls -A "$OSRC_HOME" | grep -c '^\.models\.' | tr -d ' ')" 0
for off in OSRC_MODELS_AUTO_REFRESH OSRC_ADVISE_NET OSRC_ADVISE_AUTO_REFRESH; do
  reset; cat_json old/x > "$J"; old "$J"; ( export "$off=0"; lib "$GO" ); is "$off=0 turns it off" "$(calls)" 0
done
# The caller's pipe must close while the slow download still runs.
reset; cat_json old/x > "$J"; old "$J"; cat_json new/x > "$CURL_BODY"
r="$(CURL_SLEEP=5 lib '_models_refresh_if_stale; echo back')"
is "a captured caller returns before the download ends" "$r $(jq -r '.data[0].id' "$J")" "back old/x"
i=0; while [ -d "$LOCK" ] && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
is "the detached download still lands" "$(jq -r '.data[0].id' "$J")" new/x

# ---- current ids
IDS='_claude_ids_load; echo "$OSRC_CLAUDE_CURRENT_IDS / $OSRC_CLAUDE_POINT_RELEASES"'
FB="fable|claude-fable-5-2 opus|claude-opus-5-6 sonnet|claude-sonnet-5-6 haiku|claude-haiku-5-5 / claude-fable-5-2:claude-fable-5"
export OSRC_MODELS_AUTO_REFRESH=0
reset; is "no catalog: the written fallback" "$(lib "$IDS")" "$FB"
cat_json anthropic/claude-opus-4.1 anthropic/claude-fable-5 > "$J"
is "an old catalog never moves a family back" "$(lib "$IDS")" "$FB"
printf 'not json' > "$J"; is "a broken catalog: the written fallback" "$(lib "$IDS")" "$FB"
cat_json anthropic/claude-opus-5.9 anthropic/claude-opus-5.10 anthropic/claude-opus-5.11:batch anthropic/claude-opus-7-fast \
  anthropic/claude-sonnet-6 anthropic/claude-haiku-6.1 other/claude-fable-9 anthropic/claude-fable-20270101 > "$J"
is "newest plain release per family, compared as numbers" "$(lib "$IDS")" \
  "fable|claude-fable-5-2 opus|claude-opus-5-10 sonnet|claude-sonnet-6 haiku|claude-haiku-6-1 / claude-fable-5-2:claude-fable-5 claude-haiku-6-1:claude-haiku-6"

# ---- what uses them
xc() { OSRC_EXCLUDE_MODELS="$1" bash "$SRC" exclude check "$2" >/dev/null 2>&1; }
cat_json anthropic/claude-opus-5.6 anthropic/claude-opus-5.7 > "$J"
xc claude-opus-5-7 opus && ! xc claude-opus-5-6 opus && ! xc claude-opus-5 opus \
  && ok "exclude: the new current id refuses -m opus, the one before it no longer does" || bad "exclude does not follow the catalog"
is "advise joins on the new id" "$(lib '_claude_ids_load; _adv_lane_id cc opus opus')" claude-opus-5-7
printf '{"family":"claude-opus-5-8"}\n' > "$OSRC_ADVISE_DIR/rows.jsonl"
is "advise takes a newer id from its benchmark rows" "$(lib '_claude_ids_load; _adv_lane_id cc opus opus')" claude-opus-5-8
is "the label follows the derived id" "$(lib '_claude_ids_load; p="${OSRC_CLAUDE_CURRENT_IDS#*opus|}"; _osrc_hub_model_label "${p%% *}"')" "Opus 5.7"

echo "---"; echo "test_model_catalog: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
