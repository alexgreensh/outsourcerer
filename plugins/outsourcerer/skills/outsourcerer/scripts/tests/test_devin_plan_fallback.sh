#!/usr/bin/env bash
# test_devin_plan_fallback.sh — #95 on a Devin Free plan: fall back, remember, skip up front.
# The devin CLI on the Free plan refuses glm-5.2 / swe-2-high / swe-2-flash-high / swe-2-flash-medium
# with "Error: Upgrade to Pro to access this model"; swe-2-flash and no --model run. Pins:
#   (a) an UNPINNED run refused on the plan tier retries ONCE on swe-2-flash, says so, and succeeds;
#   (b) the refusal is remembered: the next unpinned run goes straight to swe-2-flash (no refused try);
#   (c) a PINNED -m is never swapped: it fails with the tier message and names the working
#       alternative; with the Free plan remembered it is refused before any launch;
#   (d) the fallback is retried once, never looped, when it is refused too;
#   (e) memory: TTL expiry, the offline default, the plan-included label, the advise pool and the
#       probe pick all skip Pro-only ids while the record is fresh, and only then;
#   (f) doctor: says "Devin plan: Free, glm-5.2 / swe-2-high need Pro; using swe-2-flash", records it,
#       and clears it when the Pro probe answers (an upgrade is noticed).
# Stub devin only; no real account.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP/uh"; export HOME="$TMP"; mkdir -p "$OSRC_HOME"
# Never reach a real CLI: doctor probes off, and stub agy/codex/claude first on PATH (devin is stubbed below).
export OSRC_DOCTOR_PROBE=0 OSRC_DOCTOR_OFFLINE=1
SBIN="$TMP/sbin"; mkdir -p "$SBIN"
for c in agy codex claude; do printf '#!/usr/bin/env bash\necho "stub %s refused" >&2; exit 1\n' "$c" > "$SBIN/$c"; chmod +x "$SBIN/$c"; done
export PATH="$SBIN:$PATH"
cleanup() { rm -rf "$TMP"; }; trap cleanup EXIT
. "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
need() { declare -F "$1" >/dev/null && return 0; bad "$2: $1 is not defined"; return 1; }

# === (e) memory, unit level ======================================================================
if need _devin_plan_record_free "memory"; then
  _devin_plan_free && bad "memory: Free reported with no record" || ok "memory: no record -> not Free"
  _devin_plan_record_free glm-5-2
  _devin_plan_free && ok "memory: a refusal records the Free plan" || bad "memory: record not read back"
  _devin_plan_pro_only glm-5.2 && ok "memory: glm-5.2 skipped on Free" || bad "memory: glm-5.2 not Pro-only"
  _devin_plan_pro_only swe-2-high && ok "memory: swe-2-high skipped on Free" || bad "memory: swe-2-high not Pro-only"
  _devin_plan_pro_only swe-2-flash && bad "memory: swe-2-flash wrongly skipped" || ok "memory: swe-2-flash kept"
  _devin_is_free_model glm-5-2 && bad "label: glm-5-2 still called plan-included on a Free plan" || ok "label: glm-5-2 not plan-included on Free"
  m="$(_devin_default_free_model 2>"$TMP/dm.err")"
  [ "$m" = swe-2-flash ] && ok "default: offline default on Free is swe-2-flash" || bad "default: offline default on Free is '$m'"
  grep -q 'Devin plan is Free' "$TMP/dm.err" && ok "default: the swap is said out loud" || bad "default: silent swap: $(cat "$TMP/dm.err")"
  rows="$(printf 'glm|glm-5.2|dv|capable\nswe|swe-2-high|dv|capable\nflash|swe-2-flash|dv|mid\nglm|z-ai/glm-5.2|or|capable\n' | _devin_plan_pool_filter)"
  case "$rows" in *"|glm-5.2|dv|"*|*"|swe-2-high|dv|"*) bad "advise: Pro-only dv rows kept: $rows" ;; *) ok "advise: Pro-only dv rows dropped on Free" ;; esac
  case "$rows" in *"swe-2-flash|dv"*) ok "advise: swe-2-flash row kept" ;; *) bad "advise: swe-2-flash row lost" ;; esac
  case "$rows" in *"z-ai/glm-5.2|or"*) ok "advise: the OpenRouter glm row is untouched" ;; *) bad "advise: OpenRouter row lost" ;; esac
  p="$(_devin_probe_pick glm-5-2 2>/dev/null)"
  [ "$p" != glm-5-2 ] && [ "$p" != swe-2-high ] && ok "probe pick: skips Pro-only ids on Free (got '${p:-none}')" || bad "probe pick: still picks $p"
  p="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_probe_pick glm-5-2 2>/dev/null)"
  [ "$p" = swe-2-high ] && ok "probe pick: doctor's re-probe still asks a Pro-only Free id (swe-2-high), never paid glm-5-2" || bad "probe pick: re-probe got '$p'"
  # TTL: an old record is ignored, so an upgrade is noticed even without doctor.
  _posture_set dv plan "free $(( $(date +%s) - 90000 )) glm-5-2"
  _devin_plan_free && bad "ttl: a 25h-old record still counts" || ok "ttl: record older than OSRC_DEVIN_PLAN_TTL (1d) expires"
  OSRC_DEVIN_PLAN_TTL=100000 _devin_plan_free && ok "ttl: OSRC_DEVIN_PLAN_TTL lengthens it" || bad "ttl: knob ignored"
  _devin_is_free_model swe-2-high && ok "label: swe-2-high Free again once the record expires" || bad "label: expired record still applied"
  m="$(_devin_default_free_model 2>/dev/null)"; [ "$m" = swe-2-high ] && ok "default: expired record -> offline swe-2-high again" || bad "default: expired record gave '$m'"
  _devin_plan_clear
fi

# === stub devin + catalog (Free plan behaviour) ==================================================
DBIN="$TMP/dbin"; DHOME="$TMP/dhome"; DOH="$TMP/doh"
mkdir -p "$DBIN" "$DHOME" "$DOH/catalogs" "$DOH/disk-policy"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$DOH/disk-policy/settings"
cat > "$DBIN/devin" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  auth)   echo "Logged in as stub@example.com"; exit 0 ;;
  models) cat "${DEVIN_STUB_CATALOG:-/dev/null}"; exit 0 ;;
  --version) echo "devin 3000.15.14 (stub)"; exit 0 ;;
  help) echo "Usage: devin [OPTIONS]"; exit 0 ;;
esac
model="(none)"; prev=""
for a in "$@"; do [ "$prev" = --model ] && model="$a"; prev="$a"; done
echo "devin-p model=$model" >> "${DEVIN_STUB_LOG:-/dev/null}"
refuse=0
case "${DEVIN_STUB_MODE:-free}" in
  free) case "$model" in swe-2-flash|"(none)") ;; *) refuse=1 ;; esac ;;
  allrefuse) refuse=1 ;;
  pro) ;;
esac
[ "$refuse" = 1 ] && { echo 'Error: Upgrade to Pro to access this model (https://devin.ai/pricing)' >&2; exit 1; }
echo pong; exit 0
EOF
chmod +x "$DBIN/devin"
# Both ids are catalog-Free, so the spend gate passes headless and only the PLAN decides.
cat > "$DOH/catalogs/dv.raw.json" <<'EOF'
{"families":[
 {"family_uid":"swe-2","aliases":[],"variants":[
   {"model_uid":"swe-2-high","cost_tier":"Free","cost_summary":null},
   {"model_uid":"swe-2-flash","cost_tier":"Free","cost_summary":null}]}]}
EOF
printf '["swe-2","swe-2-high","swe-2-flash"]\n' > "$DOH/catalogs/dv.json"
LOG="$TMP/devin-stub.log"
drun() { # <mode> <verb-args...>
  local mode="$1"; shift
  ( cd "$TMP" && DEVIN_STUB_MODE="$mode" DEVIN_STUB_LOG="$LOG" DEVIN_STUB_CATALOG="$DOH/catalogs/dv.raw.json" \
    PATH="$DBIN:$PATH" HOME="$DHOME" OSRC_HOME="$DOH" OSRC_SOURCED= \
    OUTSOURCERER_DEPTH=0 OSRC_NO_ADVISE=1 OSRC_PROVIDER=devin OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 \
    bash "$SRC" "$@" </dev/null ) 2>&1
}
calls() { grep -c '^devin-p ' "$LOG" 2>/dev/null || true; }
rec() { cat "$DOH/lane-posture/dv.plan" 2>/dev/null; }

# === (a) unpinned run: refused on the plan tier -> one retry on swe-2-flash =======================
: > "$LOG"
out="$(drun free run --provider devin "say hi")"; rc=$?
[ "$rc" -eq 0 ] && ok "fallback: unpinned run succeeds on the Free plan" || bad "fallback: rc=$rc: $(printf '%s\n' "$out" | tail -8)"
[ "$(sed -n 1p "$LOG")" = "devin-p model=swe-2-high" ] && [ "$(sed -n 2p "$LOG")" = "devin-p model=swe-2-flash" ] && [ "$(calls)" = 2 ] \
  && ok "fallback: swe-2-high refused, retried once on swe-2-flash" || bad "fallback: devin calls were: $(tr '\n' ';' < "$LOG")"
[ "$(grep -c 'retrying once on "swe-2-flash"' <<<"$out")" = 1 ] && ok "fallback: says so in one line" || bad "fallback: no one-line notice: $(grep plan-tier <<<"$out")"
case "$(rec)" in free\ *swe-2-high*) ok "memory: dispatch recorded the Free plan with the refused id" ;; *) bad "memory: record is '$(rec)'" ;; esac

# === (b) remembered: the next unpinned run skips the Pro-only id up front ========================
: > "$LOG"
out="$(drun free run --provider devin "say hi again")"; rc=$?
[ "$rc" -eq 0 ] && [ "$(calls)" = 1 ] && [ "$(cat "$LOG")" = "devin-p model=swe-2-flash" ] \
  && ok "memory: next run goes straight to swe-2-flash, no refused attempt" || bad "memory: rc=$rc calls: $(tr '\n' ';' < "$LOG")"

# === (c) pinned -m: never swapped ================================================================
: > "$LOG"
out="$(drun free run --provider devin -m swe-2-high "pinned")"; rc=$?
[ "$rc" -ne 0 ] && [ "$(calls)" = 0 ] && ok "pinned: remembered Free plan refuses a pinned Pro-only -m before launch" || bad "pinned (remembered): rc=$rc calls=$(calls)"
grep -q 'needs Pro' <<<"$out" && grep -q 're-run with -m swe-2-flash' <<<"$out" && grep -q 'doctor' <<<"$out" \
  && ok "pinned: message names the tier, the working alternative and how to re-check" || bad "pinned: message: $(printf '%s\n' "$out" | tail -4)"
rm -f "$DOH/lane-posture/dv.plan"; : > "$LOG"
out="$(drun free run --provider devin -m swe-2-high "pinned")"; rc=$?
[ "$rc" -ne 0 ] && [ "$(calls)" = 1 ] && ok "pinned: no record -> one refused attempt, no swap" || bad "pinned: rc=$rc calls: $(tr '\n' ';' < "$LOG")"
grep -q '\[plan-tier\] Devin refused "swe-2-high"' <<<"$out" && grep -q 're-run with -m swe-2-flash' <<<"$out" \
  && ok "pinned: tier message plus the working alternative" || bad "pinned: note: $(grep plan-tier <<<"$out")"
grep -q 'retrying once' <<<"$out" && bad "pinned: claimed a retry" || ok "pinned: no retry claimed"
[ -n "$(rec)" ] && ok "pinned: the refusal is still remembered" || bad "pinned: no record written"

# === (d) the fallback is refused too: one retry, no loop =========================================
rm -f "$DOH/lane-posture/dv.plan"; : > "$LOG"
out="$(drun allrefuse run --provider devin "say hi")"; rc=$?
[ "$rc" -ne 0 ] && [ "$(calls)" = 2 ] && ok "no loop: refused fallback stops after one retry" || bad "no loop: rc=$rc calls: $(tr '\n' ';' < "$LOG")"
grep -q 'was refused too' <<<"$out" && ok "no loop: says the fallback was refused too" || bad "no loop: silent: $(grep plan-tier <<<"$out")"

# === (f) doctor: the Devin arms, driven directly (running `doctor` itself would probe other real CLIs)
grep -q '_dpt="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_free_probe 2>&1)"' "${SRC%/*}/lib/devin-health.sh" \
  && ok "doctor wiring: the probe re-asks the Pro-only model even on a recorded Free plan" || bad "doctor wiring: probe not re-probing"
grep -q 'plan-upgrade-required) echo .*PLAN-GATED.*_devin_doctor_plan_tier "\$_dpt" ;;' "${SRC%/*}/lib/devin-health.sh" \
  && ok "doctor wiring: the plan-tier arm reports and records the plan" || bad "doctor wiring: plan-tier arm"
grep -q '_lane_down_clear dv; _devin_doctor_plan_up' "${SRC%/*}/lib/devin-health.sh" && ok "doctor wiring: the up arm checks for an upgrade" || bad "doctor wiring: up arm"
rm -f "$DOH/catalogs/dv.raw.json" "$DOH/catalogs/dv.json"
dprobe() { # <mode> -> the doctor's own probe + classifier + arm, on the stub devin, offline catalog
  ( export DEVIN_STUB_MODE="$1" DEVIN_STUB_LOG="$LOG" PATH="$DBIN:$PATH" OSRC_HOME="$DOH" OSRC_POSTURE_DIR="$DOH/lane-posture"
    _drc=0; _dpt="$(OSRC_DEVIN_PLAN_REPROBE=1 _devin_free_probe 2>&1)" || _drc=$?
    st="$(_devin_probe_classify "$_drc" "$_dpt")"; echo "state=$st"
    case "$st" in plan-upgrade-required) _devin_doctor_plan_tier "$_dpt" ;; up) _devin_doctor_plan_up ;; esac ) 2>&1
}
rm -f "$DOH/lane-posture/dv.plan"; : > "$LOG"
out="$(dprobe free)"
grep -q 'state=plan-upgrade-required' <<<"$out" && grep -q 'model=swe-2-high' "$LOG" && ok "doctor: probe asks swe-2-high and reads the plan tier" || bad "doctor: probe: $out / $(cat "$LOG")"
grep -q 'Devin plan: Free, glm-5.2 / swe-2-high need Pro; using swe-2-flash' <<<"$out" \
  && ok "doctor: names the Free plan, the Pro-only models and the model in use" || bad "doctor: $out"
[ -n "$(rec)" ] && ok "doctor: records the Free plan" || bad "doctor: nothing recorded"
: > "$LOG"; out="$(dprobe pro)"
grep -q 'model=swe-2-high' "$LOG" && ok "doctor: with Free recorded, the re-probe still asks swe-2-high" || bad "doctor: re-probe skipped: $(cat "$LOG")"
grep -q 'state=up' <<<"$out" && [ -z "$(rec)" ] && ok "doctor: Pro probe answering clears the record (upgrade noticed)" || bad "doctor: record kept after Pro answered: $out"

echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
