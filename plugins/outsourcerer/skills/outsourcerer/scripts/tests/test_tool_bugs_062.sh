#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# 0.6.2 tool bugs: (1) free-tier Devin models must not read as blocked by the paid "0%" display,
# (3) droid explore/run (read-only) tier must be permissioned to actually read (--auto low).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-062.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/state"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }
set --; . "$SRC" >/dev/null 2>&1

# ---- bug 1: free-tier detection ----------------------------------------------------------------
# The label has two sources and neither is this machine's own Devin login: a saved live catalog, whose
# exact cost_tier decides, and with no catalog the two ids the spend gate accepts offline.
mkdir -p "$TMP/live/catalogs"
printf '%s\n' '{"families":[
  {"family_uid":"glm-5-2","variants":[{"model_uid":"glm-5-2","cost_tier":"Free"}]},
  {"family_uid":"swe-1-7","variants":[{"model_uid":"swe-1-7","cost_tier":"Free"}]},
  {"family_uid":"deepseek-v4-pro","variants":[{"model_uid":"deepseek-v4-pro","cost_tier":"Free"}]},
  {"family_uid":"swe-2","variants":[{"model_uid":"swe-2-high","cost_tier":"Free"},{"model_uid":"swe-2-max","cost_tier":"High"}]},
  {"family_uid":"swe-2-flash","variants":[{"model_uid":"swe-2-flash-high","cost_tier":"Medium"}]}]}' > "$TMP/live/catalogs/dv.raw.json"
echo '[]' > "$TMP/live/catalogs/dv.json"   # fresh flat list: no fetch from a real devin
_free_live() { ( export OSRC_HOME="$TMP/live" OSRC_CATALOG_TTL=999999 OSRC_FREE_CATALOG_CHECK=1; _devin_is_free_model "$1" ); }
_free_off()  { ( export OSRC_FREE_CATALOG_CHECK=0; _devin_is_free_model "$1" ); }
for m in glm-5.2 glm-5-2 swe-2-high swe-1.7 deepseek-v4-pro; do
  _free_live "$m" && ok "free-tier: $m recognized (the catalog marks it Free)" || bad "free-tier: $m NOT recognized (the catalog marks it Free)"
done
for m in swe-2-high swe-2-flash-high; do
  _free_off "$m" && ok "free-tier: $m recognized with no catalog" || bad "free-tier: $m NOT recognized with no catalog"
done
# A name that was Free once is not Free without proof, and a re-priced id follows the catalog.
for m in glm-5.2 glm-5-2 swe-1.7 deepseek-v4-pro; do
  _free_off "$m" && bad "free-tier: $m flagged free with no catalog" || ok "free-tier: $m not free with no catalog"
done
_free_live swe-2-flash-high && bad "free-tier: re-priced swe-2-flash-high still flagged free" || ok "free-tier: re-priced swe-2-flash-high follows the catalog"
# Bare aliases resolve inside Devin (swe -> the paid swe-1.7-lightning family) and the paid
# -lightning / -max / kimi-k3 ids are catalog-priced: never a label for any of them, either way.
for m in opus fable claude-opus-4-8 gpt-5.6 sonnet glm swe swe-2 swe-2-max swe-1.7-lightning deepseek kimi kimi-k3 swe-2-flash-high-lightning; do
  if _free_live "$m" || _free_off "$m"; then bad "free-tier: $m wrongly flagged free"; else ok "free-tier: $m correctly not-free"; fi
done

# ---- bug 1: the clarification is anchored in the source (dispatch surfaces it) -------------------
grep -q 'runs on Devin.*plan-included tier' "$SRC" && ok "free-tier clarification present in dispatch" || bad "free-tier clarification missing"
grep -q 'does NOT gate it' "$SRC" && ok "clarification states the paid figure does not gate free models" || bad "clarification wording missing"

# ---- bug 3: droid read-only (auto) tier grants --auto low, not a bare (blocked) default ----------
# The bare droid-exec default requires interactive approval and errors "insufficient permission,
# re-run with --auto medium"; --auto low is read-only + safe commands, which is what explore needs.
grep -qE 'auto\)[[:space:]]*aflag=\(--auto low\)' "$SRC" && ok "droid auto tier -> --auto low (read-only, permissioned)" || bad "droid auto tier is not --auto low"
# scope the negative to delegate_droid's body (the gemini/agy lane legitimately has an empty auto flag)
droid_body="$(awk '/^delegate_droid\(\)/{p=1} p{print} p&&/^}/{exit}' "$SRC")"
grep -qE 'auto\)[[:space:]]*aflag=\(\)' <<<"$droid_body" && bad "droid auto tier still empty-flagged (under-permissioned)" || ok "droid auto tier no longer empty-flagged"

# ---- bug 1 (precise): _devin_quota_refusal detects a paid-balance/ACU refusal, ignores unrelated ----
# The 0.6.2 hint was hedged ("if that was a quota refusal"). Now Devin's stderr is captured and matched,
# so a real quota/ACU/billing refusal of a FREE model is stated definitively and the actual line surfaced.
qf="$(mktemp)"
printf 'Error: 0%% remaining on your ACU balance. Upgrade your plan.\n' > "$qf"
_devin_quota_refusal "$qf" && ok "quota refusal detected (0%%/ACU/upgrade)" || bad "quota refusal missed"
[ -n "$(_devin_quota_refusal_line "$qf")" ] && ok "actual refusal line is surfaced (self-resolving telemetry)" || bad "refusal line not surfaced"
# canonical payment/quota wordings must ALL match (focused-torture F1: the bare list missed these)
_qmatch=1
for _s in "insufficient credits remaining" "rate limit exceeded (429)" "Monthly credit limit reached" \
          "Payment required" "402 Payment Required" "subscription expired" "usage cap exceeded"; do
  printf '%s\n' "$_s" > "$qf"; _devin_quota_refusal "$qf" || { _qmatch=0; echo "  (missed: $_s)"; }
done
[ "$_qmatch" = 1 ] && ok "all canonical payment/quota refusals match (402/payment/subscription/credit limit/usage cap)" || bad "a canonical quota refusal is missed"
# benign/unrelated stderr must NOT match (focused-torture F2: context-anchoring killed the bare-term FPs)
_qfp=0
for _s in "connection reset by peer" "TypeError: Cannot read property quota of undefined" \
          "billing address updated successfully" "exhausted all retry attempts" "ACU is not a recognized flag"; do
  printf '%s\n' "$_s" > "$qf"; _devin_quota_refusal "$qf" && { _qfp=1; echo "  (false-positive: $_s)"; }
done
[ "$_qfp" = 0 ] && ok "no false-positive on benign stderr (incl. 'exhausted all retry attempts')" || bad "a benign line was mislabeled a quota refusal"
: > "$qf"; _devin_quota_refusal "$qf" && bad "empty stderr matched" || ok "empty stderr -> no match (nothing to claim)"
# F3: the surfaced telemetry line must be ANSI-stripped so it is clean to paste into the regex
printf '\033[31mError: billing limit reached\033[0m\n' > "$qf"
[ "$(_devin_quota_refusal_line "$qf")" = "Error: billing limit reached" ] && ok "surfaced refusal line is ANSI-stripped" || bad "ANSI codes leak into the surfaced line"
rm -f "$qf"
# stderr capture must be hoisted so BOTH the sandbox and non-sandbox devin runs feed the quota detector
# (the non-sandbox path used to discard stderr, hiding the quota signal). The `: > "$_dverr"` init + a
# single devin invocation through _run_tee_stderr (which drains tee before returning) is the marker; a
# leftover `2> >(tee` process substitution can return before the file is written (CI 43739334624).
_src_code=$(grep -vE '^[[:space:]]*#' "$SRC")
# The single invocation now lives in lib/devin-mcp.sh (_osrc_dv_job) and lib/task-perm.sh
# (_osrc_dv_headless, plus its accept-edits retry); outsourcerer.sh hands both the same $_dverr.
DVLIBS="$HERE/../lib/devin-mcp.sh $HERE/../lib/task-perm.sh"
_dv_code=$(cat $DVLIBS | grep -vE '^[[:space:]]*#')
grep -qF ': > "$_dverr"' "$SRC" && grep -qF '_osrc_dv_job "$_dverr"' "$SRC" \
  && [ "$(grep -cF '_run_tee_stderr "$errf" _keycard_exec devin devin' <<<"$_dv_code")" -ge 3 ] \
  && [ "$(grep -cE '(^|[^_])devin --model "\$MODEL"' <<<"$_dv_code")" = "$(grep -cF '_run_tee_stderr "$errf" _keycard_exec devin devin --model "$MODEL"' <<<"$_dv_code")" ] \
  && ! grep -qF '> >(tee' <<<"$_src_code" && ! grep -qF '> >(tee' <<<"$_dv_code" \
  && ok "devin stderr capture unified (quota signal visible on both paths)" || bad "devin stderr capture not unified"
# ...and running it: stderr lands in the capture file AND still reaches the terminal, stdout and rc untouched.
. "$HERE/lib_devin_launch.sh"
for m in lean full; do
  dv_launch_probe "$TMP/dv-$m" "$SRC" "$m"
  [ "$(grep -v '^\[keycard\] ' "$TMP/dv-$m/errf")" = "Error: stub stderr line" ] && grep -qx 'Error: stub stderr line' "$TMP/dv-$m/stderr" \
    && [ "$(cat "$TMP/dv-$m/stdout")" = "stub stdout" ] && [ "$(cat "$TMP/dv-$m/rc")" = 7 ] \
    && ok "devin launch ($m MCP): stderr captured for the quota detector and still shown; stdout and rc kept" \
    || bad "devin launch ($m MCP): errf=[$(cat "$TMP/dv-$m/errf")] rc=$(cat "$TMP/dv-$m/rc")"
done

echo "----"
echo "tool-bugs-062: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
