#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_spend_consent.sh — L7 round 3.2 (r3.1 verdict findings 1-3): runtime Free Devin
# default, NEXT = refused command + --spend-ok, token-bound exact .spend-ok markers.
# Split from test_limit_gate.sh to keep every file under the 1,000-line rule.
#
# Layers: UNIT (helpers, sourced) + INTEGRATION (real dispatch/preflight against stub CLIs
# under fake $HOME/$OSRC_HOME; nothing dispatches for real, no tmux).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
LIB="$SCRIPT_DIR/../lib/spend.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
[ -f "$LIB" ] || { echo "FAIL: cannot find $LIB (spend gate module missing)"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed for $SRC"; exit 1; }
bash -n "$LIB" || { echo "FAIL: bash -n failed for $LIB"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

TMP="$(mktemp -d "${TMPDIR%/}/osrc-spendconsent.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/home"; export OSRC_SOURCED=1; mkdir -p "$OSRC_HOME"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
mkdir -p "$OSRC_HOME/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
# Source the REAL script (OSRC_SOURCED=1 skips main); lib/* load via the symlink-safe
# fallback loader exactly like test_limit_gate.sh.
# shellcheck disable=SC1090
. "$SRC" >/dev/null 2>&1
type -t osrc_lane_billing >/dev/null || { echo "FAIL: osrc_lane_billing not defined (lib/spend.sh not loaded?)"; exit 1; }
type -t _devin_default_free_model >/dev/null || { echo "FAIL: _devin_default_free_model not defined"; exit 1; }
type -t _osrc_spend_next_build >/dev/null || { echo "FAIL: _osrc_spend_next_build not defined"; exit 1; }

# Stub CLIs so a consented child can never reach a real paid CLI.
FAKEBIN="$TMP/bin"; mkdir -p "$FAKEBIN"
for cli in codex devin claude; do printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/$cli"; chmod +x "$FAKEBIN/$cli"; done
HB="$TMP/hb"; mkdir -p "$HB"

# ---------------------------------------------------------------------------------------------------
# ROUND 3.2 (r3.1 verdict findings 1-3): runtime Free default, NEXT=refused command+--spend-ok,
# token-bound exact .spend-ok markers.
# ---------------------------------------------------------------------------------------------------

# F1 unit: _devin_default_free_model picks from the live catalog's exact Free set,
# preferring the newest mainline high variant and falling back to swe-2-high offline.
b="$( _devin_catalog_free_ids() { printf 'swe-2-max swe-2-high '; return 0; }; _devin_default_free_model )"
[ "$b" = "swe-2-high" ] && ok "r3.2 default: catalog Free set -> swe-2-high preferred" || bad "r3.2 default: catalog pick -> '$b'"
b="$( _devin_catalog_free_ids() { printf 'zzz-9-high swe-2-high swe-2-1-high swe-2-flash-high '; return 0; }; _devin_default_free_model )"
[ "$b" = "swe-2-1-high" ] && ok "r3.2 default: newest mainline SWE high beats older/flash/other-family" || bad "r3.2 default: version-aware pick -> '$b'"
b="$( _devin_catalog_free_ids() { printf 'glm-5.2 swe-2-max '; return 0; }; _devin_default_free_model )"
[ "$b" = "swe-2-max" ] && ok "r3.2 default: no high -> strongest/newest Free id" || bad "r3.2 default: fallback-free pick -> '$b'"
b="$( _devin_catalog_free_ids() { return 1; }; _devin_default_free_model )"
[ "$b" = "swe-2-high" ] && ok "r3.2 default: catalog unreachable -> swe-2-high fallback" || bad "r3.2 default: offline -> '$b'"
b="$( _devin_catalog_free_ids() { printf ' '; return 0; }; _devin_default_free_model )"
[ "$b" = "swe-2-high" ] && ok "r3.2 default: reachable-but-empty Free set -> swe-2-high" || bad "r3.2 default: empty free set -> '$b'"
b="$( _devin_catalog_free_ids() { printf 'glm-5.2 '; return 0; }; _devin_default_free_model )"
[ "$b" = "glm-5.2" ] && ok "r3.2 default: catalog Free id wins even when not a preferred name" || bad "r3.2 default: free-id pick -> '$b'"
# billing dv with NO model now classifies by the runtime default, not DEFAULT_MODEL.
b="$( HOME="$HB" bash -c '. "'"$SRC"'" >/dev/null 2>&1; have() { [ "$1" = devin ] && return 0; command -v "$1" >/dev/null 2>&1; }; _devin_catalog_free_ids() { return 1; }; osrc_lane_billing dv' )"
[ "$b" = "subscription" ] && ok "r3.2 billing: dv no-model -> runtime Free default -> subscription" || bad "r3.2 billing: dv no-model -> '$b'"
b="$( HOME="$HB" bash -c '. "'"$SRC"'" >/dev/null 2>&1; have() { [ "$1" = devin ] && return 0; command -v "$1" >/dev/null 2>&1; }; _devin_catalog_free_ids() { printf "glm-5.2 "; return 0; }; osrc_lane_billing dv' )"
[ "$b" = "subscription" ] && ok "r3.2 billing: dv no-model follows catalog Free pick (glm-5.2 free here)" || bad "r3.2 billing: dv catalog-default -> '$b'"
b="$( HOME="$HB" bash -c '. "'"$SRC"'" >/dev/null 2>&1; have() { [ "$1" = devin ] && return 0; command -v "$1" >/dev/null 2>&1; }; _devin_catalog_free_ids() { printf " "; return 0; }; osrc_lane_billing dv' )"
[ "$b" = "metered" ] && ok "r3.2 billing: dv no-model metered when live catalog has no Free id" || bad "r3.2 billing: dv catalog-empty-free -> '$b'"

# F2 unit: _osrc_spend_next_build reproduces the refused command + --spend-ok after the verb.
_OSRC_USER_ARGV=(bg --cloud-ack --provider cc "say hi")
_osrc_spend_next_build bg
case "$OSRC_SPEND_NEXT" in
  *" bg --spend-ok --cloud-ack --provider cc say\\ hi") ok "r3.2 next: bg NEXT = command + --spend-ok after verb" ;;
  *) bad "r3.2 next: bg NEXT wrong: $OSRC_SPEND_NEXT" ;;
esac
_OSRC_USER_ARGV=(--cloud-ack run --provider or -m hy3 "say hi")
_osrc_spend_next_build run
case "$OSRC_SPEND_NEXT" in
  *" --cloud-ack run --spend-ok --provider or -m hy3 say\\ hi") ok "r3.2 next: run NEXT keeps leading global flags + verb position" ;;
  *) bad "r3.2 next: run NEXT wrong: $OSRC_SPEND_NEXT" ;;
esac
_OSRC_USER_ARGV=(session start --provider cc -m glm "do it")
_osrc_spend_next_build start
case "$OSRC_SPEND_NEXT" in
  *" session start --spend-ok --provider cc -m glm do\\ it") ok "r3.2 next: session NEXT inserts after start" ;;
  *) bad "r3.2 next: session NEXT wrong: $OSRC_SPEND_NEXT" ;;
esac
# An existing --spend-ok is never doubled.
_OSRC_USER_ARGV=(run --spend-ok --provider or -m hy3 "say hi")
_osrc_spend_next_build run
case "$OSRC_SPEND_NEXT" in
  *" run --spend-ok --provider or -m hy3 say\\ hi") ok "r3.2 next: existing --spend-ok not duplicated" ;;
  *) bad "r3.2 next: duplicated/misplaced consent: $OSRC_SPEND_NEXT" ;;
esac
unset _OSRC_USER_ARGV

# F1+F2 integration: a default `run` on a logged-in Devin stub with a live Free-tagged
# catalog does NOT ask for spend consent and dispatches the catalog's Free pick.
DBIN="$TMP/dbin"; DHOME="$TMP/dhome"; DOH="$TMP/dohome"
mkdir -p "$DBIN" "$DHOME" "$DOH/catalogs"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
mkdir -p "$DOH/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$DOH/disk-policy/settings"
cat > "$DBIN/devin" <<'EOF'
#!/usr/bin/env bash
echo "devin $*" >> "${DEVIN_STUB_LOG:-/dev/null}"
case "${1:-}" in
  auth)   echo "Logged in as stub@example.com"; exit 0 ;;
  models) cat "${DEVIN_STUB_CATALOG:-/dev/null}"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$DBIN/devin"
cat > "$DOH/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2-1","aliases":[],"variants":[
   {"model_uid":"swe-2-1-high","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-1-max","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-1-high-lightning","cost_tier":"High cost","cost_summary":"$5/MTok"}]},
 {"family_uid":"swe-2","aliases":["swe"],"variants":[
   {"model_uid":"swe-2-high","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-max","cost_tier":"Paid","cost_summary":"$5/MTok"}]},
 {"family_uid":"fusion","aliases":[],"variants":[
   {"model_uid":"fusion-claude-opus-sidekick-swe-2-medium","cost_tier":"High cost","cost_summary":"$4/MTok · Sidekick: Free"}]},
 {"family_uid":"glm-5.2","aliases":["glm"],"variants":[
   {"model_uid":"glm-5-2","cost_tier":"Plan","cost_summary":"plan-included"}]}]}
EOF
printf '["swe-2-1","swe-2-1-high","swe-2-1-max","swe-2","swe","swe-2-high","swe-2-max","fusion-claude-opus-sidekick-swe-2-medium","glm-5.2","glm","glm-5-2"]\n' > "$DOH/catalogs/dv.json"
: > "$TMP/devin-stub.log"
# Exact-cost extraction: a Fusion row whose price text ends in "Sidekick: Free"
# is still High cost for the main model and must never enter the Free proof set.
# Poison the cache in the pre-fix v1 format too: the extractor-versioned v2 key
# must ignore it, or an upgraded install keeps treating paid Fusion ids as Free.
rfmt=$(stat -c %Y "$DOH/catalogs/dv.raw.json" 2>/dev/null || stat -f %m "$DOH/catalogs/dv.raw.json" 2>/dev/null)
printf '%s|fusion-claude-opus-sidekick-swe-2-medium\n' "$rfmt" > "$DOH/.devin-free-ids"
idsout="$(HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED=1 bash -c '. "'"$SRC"'" >/dev/null 2>&1; _devin_catalog_free_ids' 2>/dev/null)"
case " $idsout " in
  *" swe-2-1-high "*) ok "r3.2 free-ids: exact swe-2-1-high included" ;;
  *) bad "r3.2 free-ids: swe-2-1-high missing: $idsout" ;;
esac
case " $idsout " in
  *fusion*) bad "r3.2 free-ids: Sidekick-only Fusion leaked into Free set: $idsout" ;;
  *) ok "r3.2 free-ids: Sidekick-only Fusion excluded" ;;
esac
case "$(head -1 "$DOH/.devin-free-ids" 2>/dev/null)" in
  v2\|*) ok "r3.2 free-ids: cache rewritten with extractor version v2" ;;
  *) bad "r3.2 free-ids: cache not versioned: $(head -1 "$DOH/.devin-free-ids" 2>/dev/null | cut -c1-80)" ;;
esac
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_PROVIDER=devin OSRC_CLOUD_ACK=1 \
    OSRC_NO_AUTODETACH=1 \
    bash "$SRC" run "say hi" 2>&1 )"; rc=$?
case "$out" in
  *"spend gate"*|*"PAID LANE"*) bad "r3.2 default-run: bare run on Free-catalog Devin asked for spend (rc=$rc)" ;;
  *) [ $rc -eq 0 ] && ok "r3.2 default-run: bare run on logged-in Devin does not ask" \
       || bad "r3.2 default-run: bare run rc=$rc: $(printf '%s' "$out" | head -6)" ;;
esac
grep -q -- '--model swe-2-1-high' "$TMP/devin-stub.log" \
  && ok "r3.2 default-run: dispatched newest catalog Free pick swe-2-1-high" \
  || bad "r3.2 default-run: stub log lacks --model swe-2-1-high: $(cat "$TMP/devin-stub.log" 2>/dev/null | head -5)"
# Offline catalog -> swe-2-high fallback still does not ask.
DOH2="$TMP/dohome2"; mkdir -p "$DOH2"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
mkdir -p "$DOH2/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$DOH2/disk-policy/settings"
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH2" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_PROVIDER=devin OSRC_CLOUD_ACK=1 \
    OSRC_NO_AUTODETACH=1 \
    bash "$SRC" run "say hi again" 2>&1 )"; rc=$?
case "$out" in
  *"spend gate"*|*"PAID LANE"*) bad "r3.2 default-run: offline bare run asked for spend" ;;
  *) [ $rc -eq 0 ] && ok "r3.2 default-run: offline catalog -> swe-2-high, still no ask" \
       || bad "r3.2 default-run: offline rc=$rc: $(printf '%s' "$out" | head -6)" ;;
esac
# But an EXPLICIT metered model still asks — the default fix never exempts a named paid id.
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 \
    bash "$SRC" run -m glm-5.2 "paid on purpose" 2>&1 </dev/null )"; rc=$?
[ $rc -ne 0 ] && case "$out" in
  *"EVENT approval"*"paid-lane"* ) ok "r3.2 default-run: explicit metered -m glm-5.2 still refuses" ;;
  *) bad "r3.2 default-run: explicit metered model did not refuse (rc=$rc): $(printf '%s' "$out" | head -5)" ;;
esac

# F2 integration + round-trip: a refused `run` prints NEXT = the exact command + --spend-ok
# after the verb; running NEXT through the dispatch preflight reaches the SAME lane/model
# the EVENT named. devin/glm-5.2 is metered under the stub catalog (not Free-tagged).
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 \
    bash "$SRC" run --provider devin -m glm-5.2 "say hi" 2>&1 </dev/null )"; rc=$?
[ $rc -ne 0 ] && case "$out" in
  *"EVENT approval"*"paid-lane:dv/"* ) ok "r3.2 next: refusal EVENT names dv lane" ;;
  *) bad "r3.2 next: refusal missing EVENT (rc=$rc): $(printf '%s' "$out" | head -5)" ;;
esac
nxt="$( printf '%s\n' "$out" | sed -n 's/^NEXT //p' | head -1 )"
case "$nxt" in
  *" run --spend-ok --provider devin -m glm-5.2 say\\ hi"* ) ok "r3.2 next: NEXT = refused command + --spend-ok after verb" ;;
  *) bad "r3.2 next: NEXT wrong shape: $nxt" ;;
esac
# Round-trip: strip the script path, feed the rest through the dispatch preflight —
# rc0 proves the printed command consents AND resolves the same lane/model.
rest="${nxt#"$SRC"}"
pfout="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 \
    eval "bash \"$SRC\" --osrc-preflight-internal${rest}" 2>&1 )"; pfrc=$?
[ $pfrc -eq 0 ] && ok "r3.2 next: round-trip NEXT reaches the same lane/model with consent" \
  || bad "r3.2 next: round-trip preflight rc=$pfrc: $(printf '%s' "$pfout" | head -6)"

# Same for bg: NEXT must keep bg + every flag (--cloud-ack, --provider, -m) verbatim.
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_CLOUD_ACK=1 \
    bash "$SRC" bg run --cloud-ack --provider devin -m glm-5.2 "say hi" 2>&1 </dev/null )"; rc=$?
nxt="$( printf '%s\n' "$out" | sed -n 's/^NEXT //p' | head -1 )"
case "$nxt" in
  *" bg --spend-ok run --cloud-ack --provider devin -m glm-5.2 say\\ hi"* ) ok "r3.2 next: bg NEXT preserves verb + all flags" ;;
  *) bad "r3.2 next: bg NEXT wrong shape: $nxt" ;;
esac
# Round-trip the bg NEXT's inner command through preflight (strip 'bg', sentinel first).
bgrest="${nxt#"$SRC bg"}"
pfout="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 \
    eval "bash \"$SRC\" --osrc-preflight-internal${bgrest}" 2>&1 )"; pfrc=$?
[ $pfrc -eq 0 ] && ok "r3.2 next: bg NEXT round-trips to the same lane/model" \
  || bad "r3.2 next: bg round-trip rc=$pfrc: $(printf '%s' "$pfout" | head -6)"


# ---------------------------------------------------------------------------------------------------
# ROUND 3.3 (r5 verdict): unknown billing asks even for hosted cloud sessions — no softening
# keyed on the why text; proven subscription/free passes; bg --spend-ok reaches the job.
# ---------------------------------------------------------------------------------------------------

# F1: the three rows the verdict drove must REFUSE. have() stubbed dead so no CLI/auth probe
# can prove a login -> billing unknown -> the gate asks, cloud-session why or not.
for spec in 'cc||claude' 'cx||codex' 'zz||claude'; do
  IFS='|' read -r _l _m _d <<<"$spec"
  out="$( HOME="$HB" OSRC_HOME="$OSRC_HOME" OSRC_SOURCED=1 bash -c '
    . "'"$SRC"'" >/dev/null 2>&1
    have() { return 1; }
    _osrc_spend_gate '"$_l"' '"$_m"' '"$_d"' "cloud session t-x" 2>&1 </dev/null' )"; rc=$?
  [ $rc -ne 0 ] && ok "r5 cloud: $_l/$_d unknown billing refuses hosted session" \
    || bad "r5 cloud: $_l/$_d unknown billing PASSED hosted session (rc=$rc): $out"
done
# Same unknown billing with a NON-cloud why also refuses (no why-keyed softening either way).
out="$( HOME="$HB" OSRC_HOME="$OSRC_HOME" OSRC_SOURCED=1 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  have() { return 1; }
  _osrc_spend_gate cc "" claude "ordinary launch" 2>&1 </dev/null' )"; rc=$?
[ $rc -ne 0 ] && ok "r5 cloud: unknown billing refuses on ordinary why too" \
  || bad "r5 cloud: ordinary-why unknown passed (rc=$rc): $out"
# Proven subscription passes even with a cloud-session why. The stub's `auth status`
# must carry the full plan proof (r9): loggedIn + authMethod=claude.ai +
# apiProvider=firstParty + subscriptionType in pro|max|team|enterprise.
mkdir -p "$FAKEBIN"; cat > "$FAKEBIN/claude" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"auth status"*) cat <<'JSONEOF'
{
  "loggedIn": true,
  "authMethod": "claude.ai",
  "apiProvider": "firstParty",
  "analyticsDisabled": false,
  "projectsDirectory": "/fake/projects",
  "configDirectory": "/fake/config",
  "loginExpiresAt": "2027-01-01T00:00:00.000Z",
  "email": "fixture@example.invalid",
  "orgId": "org-fixture",
  "orgName": "Fixture Org",
  "subscriptionType": "max",
  "storedClaudeAiLogin": true,
  "planTier": "max"
}
JSONEOF
exit 0 ;; esac
exit 0
EOF
chmod +x "$FAKEBIN/claude"
out="$( HOME="$HB" PATH="$FAKEBIN:$PATH" OSRC_HOME="$OSRC_HOME" OSRC_SOURCED=1 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  _osrc_spend_gate cc "" claude "cloud session t-ok" 2>&1 </dev/null' )"; rc=$?
[ $rc -eq 0 ] && ok "r5 cloud: proven claude login passes hosted session" \
  || bad "r5 cloud: proven subscription refused (rc=$rc): $out"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/claude"; chmod +x "$FAKEBIN/claude"

# F2 e2e: bg --spend-ok on a METERED lane — caller says launched, the job must pass the gate
# (token+marker) and consume the marker, not refuse itself.
E2="$TMP/e2e"; mkdir -p "$E2/home" "$E2/osrc"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
mkdir -p "$E2/osrc/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$E2/osrc/disk-policy/settings"
out="$( cd "$TMP" && HOME="$E2/home" OSRC_HOME="$E2/osrc" OSRC_SOURCED= \
    OSRC_CLOUD_ACK=1 OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 ANTHROPIC_API_KEY=sk-test \
    PATH="$FAKEBIN:$PATH" bash "$SRC" bg --spend-ok --provider cc "say hi" 2>&1 )"; rc=$?
case "$out" in *[0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z]*) ;; *) bad "r5 bg: no job id in output (rc=$rc): $out";; esac
jid="$(printf '%s' "$out" | awk 'NF==1 && $1 ~ /^[0-9]{8}-[0-9]{6}-/ {print $1}' | tail -1)"
[ -n "$jid" ] || bad "r5 bg: could not extract job id from: $out"
# Wait for the detached job's out.log to appear, then give the gate a moment to run.
for _ in $(seq 1 90); do [ -s "$E2/osrc/jobs/$jid/out.log" ] && [ ! -e "$E2/osrc/jobs/$jid/.spend-ok" ] && break; sleep 1; done
sleep 2
jlog="$(cat "$E2/osrc/jobs/$jid/out.log" 2>/dev/null)"
[ -n "$jlog" ] || bad "r5 bg: job produced no out.log (jid=$jid)"
case "$jlog" in
  *"spend gate"*|*"EVENT approval"*) bad "r5 bg: job refused itself at the spend gate: $(printf '%s' "$jlog" | head -4)" ;;
  *) ok "r5 bg: --spend-ok job passed the spend gate" ;;
esac
[ ! -e "$E2/osrc/jobs/$jid/.spend-ok" ] && ok "r5 bg: .spend-ok marker consumed" \
  || bad "r5 bg: marker left behind in $jid"

# ---------------------------------------------------------------------------------------------------
# ROUND 6 (r6 verdict follow-ups): flag consent drops a leftover .spend-ok; RESOLVED prints the
# id the delegate will actually launch for lanes that re-resolve at dispatch.
# ---------------------------------------------------------------------------------------------------

# #1: OSRC_SPEND_OK=1 (argv consent) removes a leftover marker in a REAL job dir — the
# reviewer's `run --spend-ok` auto-detach case left one behind.
JD="$OSRC_HOME/jobs/job-r6flag"; mkdir -p "$JD"
printf '#osrc-spend-ok token=tokR6\ndv|glm-5.2\n' > "$JD/.spend-ok"
( OSRC_JOB_DIR="$JD" OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=1 _osrc_spend_ok dv glm-5.2 ); rc=$?
[ $rc -eq 0 ] && [ ! -e "$JD/.spend-ok" ] \
  && ok "r6 marker: flag consent drops leftover .spend-ok in job dir" \
  || bad "r6 marker: flag consent left marker (rc=$rc exists=$([ -e "$JD/.spend-ok" ] && echo y || echo n))"
# A dir outside $OSRC_JOBS keeps its file — the drop uses the same validation as the read path.
FD="$TMP/notjobs/jd"; mkdir -p "$FD"; printf 'x\n' > "$FD/.spend-ok"
( OSRC_JOB_DIR="$FD" OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=1 _osrc_spend_ok dv glm-5.2 ); rc=$?
[ $rc -eq 0 ] && [ -e "$FD/.spend-ok" ] \
  && ok "r6 marker: forged job dir keeps its file" \
  || bad "r6 marker: forged dir lost its file (rc=$rc)"
# Marker consent (no flag) still binds the exact pair and records the path for the gate.
JD2="$OSRC_HOME/jobs/job-r6mark"; mkdir -p "$JD2"
printf '#osrc-spend-ok token=tokR6\ndv|glm-5.2\n' > "$JD2/.spend-ok"
printf '{"id":"job-r6mark"}\n' > "$JD2/meta.json"; echo "$PPID" > "$JD2/supervisor_pid"   # the job record a real launch leaves
OSRC_JOB_DIR="$JD2" OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=0 _osrc_spend_ok dv glm-5.2; rc=$?
{ [ $rc -eq 0 ] && [ "$_OSRC_SPEND_MARKER" = "$JD2/.spend-ok" ]; } \
  && ok "r6 marker: marker consent still binds exact pair" \
  || bad "r6 marker: marker consent broke (rc=$rc marker=$_OSRC_SPEND_MARKER)"
unset OSRC_JOB_DIR OSRC_JOB_TOKEN OSRC_SPEND_OK _OSRC_SPEND_MARKER

# #2: dv re-resolves the raw -m token against the live catalog at dispatch
# (_devin_resolve_model); the receipt must print THAT id (kimi -> kimi-k9-free),
# not the family/alias the route table resolved.
KCAT="$TMP/kimicat.json"
cat > "$KCAT" <<'EOF'
{"families":[{"family_uid":"kimi","aliases":["kimi"],"variants":[
  {"model_uid":"kimi-k9-free","cost_tier":"Free","cost_summary":null},
  {"model_uid":"kimi-k9-pro","cost_tier":"Paid","cost_summary":"$1/MTok"}]}]}
EOF
rout="$( _devin_catalog_raw() { cat "$KCAT"; }
    PROVIDER=devin ROUTE_PROVIDER_EXPLICIT=1 ROUTE_LANE=devin ROUTE_MODEL=kimi \
    RESOLVED_ID=kimi MODEL=kimi _route_receipt 2>&1 )"
case "$rout" in
  *"model=kimi-k9-free"*) ok "r6 resolved: dv receipt prints launched catalog id" ;;
  *) bad "r6 resolved: dv receipt wrong: $rout" ;;
esac
# A lane that does NOT re-resolve at dispatch still prints RESOLVED_ID verbatim.
rout="$( PROVIDER=cc ROUTE_PROVIDER_EXPLICIT=1 ROUTE_LANE=cc ROUTE_MODEL=sonnet \
    RESOLVED_ID=claude-sonnet-4-5 MODEL=sonnet _route_receipt 2>&1 )"
case "$rout" in
  *"model=claude-sonnet-4-5"*) ok "r6 resolved: cc receipt keeps resolved table id" ;;
  *) bad "r6 resolved: cc receipt wrong: $rout" ;;
esac

# r7 hardening: "." is not a job-dir component and a symlinked job dir is never
# rm'd through — the .spend-ok inside survives, and the read path refuses "." too.
# ($OSRC_HOME/jobs/. IS $OSRC_HOME/jobs — a valid marker there must still not count.)
printf '#osrc-spend-ok token=tokR6\ndv|glm-5.2\n' > "$OSRC_HOME/jobs/.spend-ok"
( OSRC_JOB_DIR="$OSRC_HOME/jobs/." OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=1 _osrc_spend_ok dv glm-5.2 ); rc=$?
[ $rc -eq 0 ] && [ -e "$OSRC_HOME/jobs/.spend-ok" ] \
  && ok "r7 marker: '.' job dir keeps .spend-ok (remove path)" \
  || bad "r7 marker: '.' job dir lost file (rc=$rc)"
OSRC_JOB_DIR="$OSRC_HOME/jobs/." OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=0 _osrc_spend_ok dv glm-5.2; rc=$?
[ $rc -ne 0 ] && ok "r7 marker: read path refuses '.' job dir" \
  || bad "r7 marker: read path accepted '.' job dir (rc=$rc)"
rm -f "$OSRC_HOME/jobs/.spend-ok"
REAL="$TMP/realjob"; mkdir -p "$REAL"; printf 'keep\n' > "$REAL/.spend-ok"
ln -s "$REAL" "$OSRC_HOME/jobs/job-r7link"
( OSRC_JOB_DIR="$OSRC_HOME/jobs/job-r7link" OSRC_JOB_TOKEN=tokR6 OSRC_SPEND_OK=1 _osrc_spend_ok dv glm-5.2 ); rc=$?
[ $rc -eq 0 ] && [ -e "$REAL/.spend-ok" ] \
  && ok "r7 marker: symlinked job dir keeps .spend-ok" \
  || bad "r7 marker: symlinked dir lost file (rc=$rc)"
unset OSRC_JOB_DIR OSRC_JOB_TOKEN OSRC_SPEND_OK _OSRC_SPEND_MARKER

# T3: _osrc_nojob runs a FUNCTION mock (env -u would exec the real binary), the
# mock receives its args, a child sh sees both job vars UNSET, rc propagates, and
# both vars are restored afterwards.
_r7mock() { printf 'mock-args:%s\n' "$*"; sh -c 'printf "child-sees:%s/%s\n" "${OSRC_JOB_DIR:-UNSET}" "${OSRC_JOB_TOKEN:-UNSET}"'; return 3; }
export OSRC_JOB_DIR="$OSRC_HOME/jobs/j1" OSRC_JOB_TOKEN=tokX
out="$(_osrc_nojob _r7mock -m foo "a b" 2>&1)"; rc=$?
case "$out" in *"mock-args:-m foo a b"*) ok "r7 nojob: function mock receives its args" ;; *) bad "r7 nojob: mock args missing: $out" ;; esac
case "$out" in *"child-sees:UNSET/UNSET"*) ok "r7 nojob: child sees both job vars UNSET" ;; *) bad "r7 nojob: child saw job vars: $out" ;; esac
[ $rc -eq 3 ] && ok "r7 nojob: rc propagates" || bad "r7 nojob: rc=$rc expected 3"
[ "$OSRC_JOB_DIR" = "$OSRC_HOME/jobs/j1" ] && [ "$OSRC_JOB_TOKEN" = "tokX" ] \
  && ok "r7 nojob: both vars restored" || bad "r7 nojob: vars not restored ($OSRC_JOB_DIR/$OSRC_JOB_TOKEN)"
unset OSRC_JOB_DIR OSRC_JOB_TOKEN _r7mock

# r9: _osrc_envrun restores EXACT state — value AND export attribute — for both -u
# and NAME=VALUE forms. A set-but-unexported var must not come back exported; a var
# unset before the call must stay unset; the child sees the scrubbed env.
_r9exp="exp-val"; export _r9exp
_r9plain="plain-val"   # set but NOT exported — the r7 bug re-exported vars like this
_osrc_envrun -u _r9exp -u _r9plain _r9tmp=injected sh -c '[ "${_r9exp:-GONE}" = GONE ] && [ "${_r9plain:-GONE}" = GONE ] && [ "${_r9tmp:-}" = injected ]' \
  && [ "$_r9exp" = "exp-val" ] && _ep="$(export -p)" \
  && grep -q 'declare -x _r9exp=' <<<"$_ep" \
  && [ "$_r9plain" = "plain-val" ] && ! grep -q 'declare -x _r9plain=' <<<"$_ep" \
  && [ "${_r9tmp+set}" != "set" ] \
  && ok "r9 envrun: scrub reaches child; exported/set/unset states all restored exactly" \
  || bad "r9 envrun: restore wrong (exp=${_r9exp:-unset} plain=${_r9plain:-unset} tmp=${_r9tmp:-unset})"
unset _r9exp _r9plain _r9tmp

# r10 F3: a var exported with NO value (`export X`, never assigned). On bash >= 4
# declare -p prints 'declare -x X' and the restore branch runs — this is the branch
# that had the $_a/$_er_a typo. On bash 3.2 declare -p FAILS for it, so the snapshot
# is "unset" and the var comes back unset: lossy but safe, and unchanged by the fix.
# This row only has teeth on bash >= 4 (the Linux leg); on 3.2 it pins the known gap.
unset _r9noval; export _r9noval
_osrc_envrun -u _r9noval true
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  _ep="$(export -p)"
  [ "${_r9noval+x}" != x ] && grep -q 'declare -x _r9noval$' <<<"$_ep" \
    && ok "r10 envrun: exported-empty var restored exported-empty (bash>=4)" \
    || bad "r10 envrun: exported-empty lost (set=${_r9noval+x} ep=$(printf '%s' "$_ep" | grep _r9noval))"
else
  [ "${_r9noval+x}" != x ] \
    && ok "r10 envrun: exported-empty var on bash 3.2 snapshots as unset (known gap)" \
    || bad "r10 envrun: bash3.2 exported-empty unexpectedly restored"
fi
unset _r9noval

# ---------------------------------------------------------------------------------------------------
# ROUND 3.4 (Instinct re-review note A): the gate-resolves-the-launched-id invariant proven
# END TO END through route_delegate — not by grepping the source. A pinned `-m swe` on a
# post-promo catalog where every swe variant is PAID must refuse non-interactively, and the
# refusal must name the RESOLVED launch id (swe-2-1-high), never the raw token (swe) or the
# static-table id (swe-1.7, which is static-free-for-spend — the codex bypass input). With
# --spend-ok the same run must dispatch exactly the id the gate classified. The mixed-cost
# catalog proves cost-before-effort end to end: a Free -max must dispatch with NO consent
# although the effort-matching -high is paid. OSRC_NO_AUTODETACH=1 is mandatory on positive
# dispatch rows — without it a slow lane re-routes into a real tmux session the test cannot see.
# ---------------------------------------------------------------------------------------------------
PACAT="$TMP/postpromo"; mkdir -p "$PACAT/home" "$PACAT/osrc/catalogs"
mkdir -p "$PACAT/osrc/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$PACAT/osrc/disk-policy/settings"
cat > "$PACAT/osrc/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2-1","aliases":["swe"],"variants":[
   {"model_uid":"swe-2-1-high","cost_tier":"High cost","cost_summary":"$5/MTok"},
   {"model_uid":"swe-2-1-max","cost_tier":"High cost","cost_summary":"$8/MTok"}]},
 {"family_uid":"swe-2","aliases":[],"variants":[
   {"model_uid":"swe-2-high","cost_tier":"High cost","cost_summary":"$4/MTok"}]}]}
EOF
printf '["swe-2-1","swe-2-1-high","swe-2-1-max","swe-2","swe","swe-2-high"]\n' > "$PACAT/osrc/catalogs/dv.json"

# A1: `-m swe` with every swe variant paid refuses and names the RESOLVED paid id.
: > "$TMP/devin-stub.log"
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$PACAT/osrc/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$PACAT/home" OSRC_HOME="$PACAT/osrc" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_NO_AUTODETACH=1 \
    bash "$SRC" run -m swe "post-promo task" 2>&1 </dev/null )"; rc=$?
[ $rc -ne 0 ] && case "$out" in
  *"EVENT approval"*"paid-lane:dv/swe-2-1-high"*) ok "r3.4 e2e: -m swe on all-paid catalog refuses naming the resolved launch id" ;;
  *) bad "r3.4 e2e: refusal missing/named the wrong id (rc=$rc): $(printf '%s' "$out" | head -4)" ;;
esac
case "$out" in
  *"paid-lane:dv/swe "*|*"paid-lane:dv/swe-1.7"*) bad "r3.4 e2e: refusal named the raw token or the static-table id: $(printf '%s' "$out" | grep -o 'paid-lane:[^ ]*' | head -1)" ;;
  *) ok "r3.4 e2e: refusal never names raw-token swe or static-table swe-1.7" ;;
esac
grep -q -- '--model' "$TMP/devin-stub.log" \
  && bad "r3.4 e2e: refused run still dispatched: $(grep -- '--model' "$TMP/devin-stub.log" | head -1)" \
  || ok "r3.4 e2e: refused run dispatched nothing"

# A2: with --spend-ok the SAME run dispatches exactly the id the gate classified —
# gate input == launched id, the whole point of the round-2 fix.
# OSRC_CLOUD_ACK=1 is REQUIRED on every positive-dispatch row: the first real launch hits
# the one-time cloud consent gate otherwise, and the row passes on a dev machine only
# because the variable leaks in from the interactive shell's env (CI sees red).
: > "$TMP/devin-stub.log"
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$PACAT/osrc/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$PACAT/home" OSRC_HOME="$PACAT/osrc" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_NO_AUTODETACH=1 OSRC_CLOUD_ACK=1 \
    bash "$SRC" run --spend-ok -m swe "post-promo task" 2>&1 </dev/null )"; rc=$?
if [ $rc -eq 0 ] && grep -q -- '--model swe-2-1-high ' "$TMP/devin-stub.log"; then
  ok "r3.4 e2e: consented run launches exactly the gated id swe-2-1-high"
else
  bad "r3.4 e2e: consented run rc=$rc launched: $(grep -- '--model' "$TMP/devin-stub.log" | head -1)"
fi
# The cloud disclosure a person reads before consenting must name the LAUNCHED id, not
# the static-table id — the round-4 display fix (spend line already named swe-2-1-high
# while the disclosure said swe-1.7, two different models on one consent screen).
case "$out" in
  *"CLOUD DISCLOSURE: delegating to a CLOUD lane (devin / swe-2-1-high)"*) ok "r3.4 e2e: cloud disclosure names the launched id, not the table id" ;;
  *) bad "r3.4 e2e: cloud disclosure wrong: $(printf '%s' "$out" | grep 'CLOUD DISCLOSURE' | head -1)" ;;
esac

# A3: post-promo MIXED catalog — paid -high, Free -max in one family. Cost outranks
# effort end to end: no consent asked and the FREE -max is what launches.
MCAT="$TMP/mixedcat"; mkdir -p "$MCAT/home" "$MCAT/osrc/catalogs"
mkdir -p "$MCAT/osrc/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$MCAT/osrc/disk-policy/settings"
cat > "$MCAT/osrc/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2-1","aliases":["swe"],"variants":[
   {"model_uid":"swe-2-1-high","cost_tier":"High cost","cost_summary":"$5/MTok"},
   {"model_uid":"swe-2-1-max","cost_tier":"Free","cost_summary":null}]},
 {"family_uid":"swe-2","aliases":[],"variants":[
   {"model_uid":"swe-2-high","cost_tier":"High cost","cost_summary":"$4/MTok"}]}]}
EOF
printf '["swe-2-1","swe-2-1-high","swe-2-1-max","swe-2","swe","swe-2-high"]\n' > "$MCAT/osrc/catalogs/dv.json"
: > "$TMP/devin-stub.log"
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$MCAT/osrc/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$MCAT/home" OSRC_HOME="$MCAT/osrc" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_NO_AUTODETACH=1 OSRC_CLOUD_ACK=1 \
    bash "$SRC" run -m swe "post-promo free task" 2>&1 </dev/null )"; rc=$?
case "$out" in
  *"spend gate"*|*"PAID LANE"*|*"EVENT approval"*) bad "r3.4 e2e: free-max resolution asked for spend: $(printf '%s' "$out" | head -4)" ;;
  *) [ $rc -eq 0 ] && grep -q -- '--model swe-2-1-max ' "$TMP/devin-stub.log" \
       && ok "r3.4 e2e: -m swe launches FREE swe-2-1-max over paid -high, no consent" \
       || bad "r3.4 e2e: free-max run rc=$rc launched: $(grep -- '--model' "$TMP/devin-stub.log" | head -1)" ;;
esac

# A4: mixed-case/dot paid variant — Instinct's round-1 ask. SWE-2.1-Max exact-matches
# the paid catalog variant through case/dot normalization and must refuse naming it.
: > "$TMP/devin-stub.log"
out="$( cd "$TMP" && DEVIN_STUB_LOG="$TMP/devin-stub.log" DEVIN_STUB_CATALOG="$PACAT/osrc/catalogs/dv.raw.json" \
    PATH="$DBIN:$FAKEBIN:$PATH" HOME="$PACAT/home" OSRC_HOME="$PACAT/osrc" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_NO_AUTODETACH=1 \
    bash "$SRC" run -m "SWE-2.1-Max" "mixed case task" 2>&1 </dev/null )"; rc=$?
[ $rc -ne 0 ] && case "$out" in
  *"EVENT approval"*"paid-lane:dv/swe-2-1-max"*) ok "r3.4 e2e: mixed-case SWE-2.1-Max refuses naming resolved swe-2-1-max" ;;
  *) bad "r3.4 e2e: mixed-case refusal wrong (rc=$rc): $(printf '%s' "$out" | head -4)" ;;
esac
grep -q -- '--model' "$TMP/devin-stub.log" \
  && bad "r3.4 e2e: mixed-case refused run still dispatched: $(grep -- '--model' "$TMP/devin-stub.log" | head -1)" \
  || ok "r3.4 e2e: mixed-case refused run dispatched nothing"

echo
# --- arch F5: one factory --spend-ok binds to the first task's pair, not every task ---------------
FJ="$OSRC_HOME/jobs"; mkdir -p "$FJ/f1" "$FJ/f2" "$FJ/f3" "$FJ/f4"
f5="$( bash -c '. "'"$SRC"'" >/dev/null 2>&1; OSRC_SPEND_OK=1
  w() { ( OSRC_TASK_REF="$1" OSRC_JOB_TOKEN="tok$2"; _osrc_spend_marker_write "'"$FJ"'/f$2" cc run --provider cc -m "$3" ); }
  w plan/t1 1 glm-5.2; w plan/t2 2 deepseek/deepseek-v4-pro; w plan/t3 3 glm-5.2
  ( OSRC_JOB_TOKEN=tok4; _osrc_spend_marker_write "'"$FJ"'/f4" cc run --provider cc -m deepseek/deepseek-v4-pro )' 2>&1)"
[ -f "$FJ/f1/.spend-ok" ] && [ ! -e "$FJ/f2/.spend-ok" ] && [ -f "$FJ/f3/.spend-ok" ] \
  && ok "F5: factory consent covers the first task's pair (and same-pair tasks), not a different paid model" \
  || bad "F5: factory markers f1=$([ -f "$FJ/f1/.spend-ok" ] && echo y) f2=$([ -f "$FJ/f2/.spend-ok" ] && echo y) f3=$([ -f "$FJ/f3/.spend-ok" ] && echo y): $f5"
case "$f5" in *"plan/t2 needs"*) ok "F5: the uncovered task is named" ;; *) bad "F5: no notice for the uncovered task: $f5" ;; esac
[ -f "$FJ/f4/.spend-ok" ] && ok "F5: a non-factory bg keeps its own marker" || bad "F5: non-factory bg lost its marker"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
