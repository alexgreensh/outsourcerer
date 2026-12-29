#!/usr/bin/env bash
# sealed-run-requires: process-inspection
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# Regression guard for the free Devin lane: stale CLI processes must not wedge it,
# paid-tier quota text must not mark it down, and every liveness request is bounded
# without relying on a platform-specific timeout executable.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

TEST_ROOT="$(mktemp -d "${TMPDIR%/}/osrc-devin-guard.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
export OSRC_HOME="$TEST_ROOT/state"
export OSRC_JOBS="$OSRC_HOME/jobs"
mkdir -p "$OSRC_JOBS" "$TEST_ROOT/bin"

# Load only the functions under test. Production dependencies are stubbed where
# the test does not exercise them directly.
_mkdir_private() { mkdir -p "$1"; }
_kill_tree() { kill -TERM "$1" 2>/dev/null || true; }
eval "$(sed -n '/^_mtime() {/,/^}/p' "$SRC")"
# _mtime lives in lib/limits.sh (extracted from the engine); pull it from there too so the
# orphan-freshness check below has a real definition regardless of which file currently owns it.
eval "$(sed -n '/^_mtime() {/,/^}/p' "$SCRIPT_DIR/../lib/limits.sh")"
eval "$(sed -n '/^_timeout() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_elapsed_secs() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_pid_descends_from() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_pid_owned_by_live_job() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_pid_start_valid() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_pid_start_identity() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_pid_start_projection() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_pid_start_file_match() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_pid_owned_by_dead_job() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_process_rows() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_orphan_pids() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_zombie_preflight() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^_devin_is_free_model() {/,/^}/p' "$SCRIPT_DIR/../lib/devin-free.sh")"
eval "$(sed -n '/^_devin_free_own_quota() {/,/^}/p' "$SCRIPT_DIR/../lib/devin-free.sh")"   # moved lib-side
eval "$(sed -n '/^_devin_probe_classify() {/,/^}/p' "$SRC")"
# the classifier consults the plan-tier constant (lib/devin-free.sh); carry it so the extracted function sees the real RE
eval "$(grep -m1 '^_DEVIN_PLAN_TIER_RE=' "$SCRIPT_DIR/../lib/devin-free.sh")"
eval "$(sed -n '/^_devin_probe_pick() {/,/^}/p' "$SCRIPT_DIR/../lib/devin-free.sh")"
eval "$(sed -n '/^_devin_saved_catalog_denies() {/,/^}/p' "$SCRIPT_DIR/../lib/devin-free.sh")"
_devin_catalog_rawf() { printf '%s' "$TEST_ROOT/no-catalog"; }   # none saved
eval "$(sed -n '/^_osrc_devin_free_for_spend() {/,/^}/p' "$SCRIPT_DIR/../lib/spend.sh")"   # the probe's strict proof
eval "$(sed -n '/^_devin_free_ids_get() {/,/^}/p' "$SCRIPT_DIR/../lib/spend.sh")"
_devin_catalog_free_ids() { return 1; }   # offline: only the two static Free ids prove Free
_OSRC_DV_FREE_IDS=""; _OSRC_DV_FREE_IDS_GOT=""   # the lib's own initializer (the probe pick now asks whether the catalog answered)
eval "$(sed -n '/^_devin_free_probe() {/,/^}/p' "$SRC")"
_keycard_exec() { shift; "$@"; }   # the filter has its own suite (test_keycards)
_devin_plan_pro_only() { return 1; }   # no plan record in this suite
_model_excluded() { return 1; }   # no exclude list in this suite (the probe-model pick consults it)

# Restricted sandboxes can deny process-table reads. Inject only the state
# discriminator in that environment so the timeout branches remain testable.
timeout_ps_mock=0
if ! ps -o state= -p "$$" >/dev/null 2>&1; then
  timeout_ps_mock=1
  ps() { printf '%s\n' "${OSRC_TEST_PS_STATE:-}"; }
fi

# A real fake executable exercises the bash-native bound and exact swe-2-high call.
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case " $* " in' \
  '  *" --model swe-2-high "*) printf '\''PONG\n'\''; exit 0 ;;' \
  '  *) exit 9 ;;' \
  'esac' > "$TEST_ROOT/bin/devin"
chmod +x "$TEST_ROOT/bin/devin"
PATH="$TEST_ROOT/bin:$PATH"
probe_out="$(OSRC_DEVIN_PROBE_SECS=2 _devin_free_probe)"; probe_rc=$?
probe_state="$(_devin_probe_classify "$probe_rc" "$probe_out")"
[ "$probe_state" = "up" ] && ok "bounded swe-2-high probe response classifies the free lane UP" \
  || bad "probe classified '$probe_state' (rc=$probe_rc, output=$probe_out), expected up"

# The image lane sends its prompt over stdin. Bash normally redirects an async
# command's stdin to /dev/null, so the native bound must preserve fd 0 explicitly.
stdin_out="$(printf 'image prompt' | _timeout 2 sh -c 'IFS= read -r value; printf "%s" "$value"')"
[ "$stdin_out" = "image prompt" ] \
  && ok "bash-native bound preserves piped stdin for Codex prompt consumers" \
  || bad "bash-native bound dropped piped stdin (got: $stdin_out)"

# A timer racing a child at the exact boundary must distinguish a zombie from
# a genuinely running process and preserve the child's successful status.
boundary_rc=0
OSRC_TEST_MODE=1 OSRC_TEST_PS_STATE=Z _timeout 1 sh -c 'sleep 1; exit 0' >/dev/null || boundary_rc=$?
[ "$boundary_rc" = 0 ] \
  && ok "timeout boundary preserves an already-successful child exit" \
  || bad "successful boundary child was overwritten with rc=$boundary_rc"

# Once the watchdog finds a live child at expiry, a TERM trap cannot turn that
# timeout into a false success by exiting zero.
term_trap_rc=0
OSRC_TEST_MODE=1 OSRC_TEST_PS_STATE=S _timeout 1 sh -c 'trap "exit 0" TERM; while :; do sleep 1; done' >/dev/null || term_trap_rc=$?
[ "$term_trap_rc" = 124 ] \
  && ok "timeout reports 124 when an expired child traps TERM and exits zero" \
  || bad "TERM-trapping expired child returned rc=$term_trap_rc instead of 124"

# A fast successful child is never converted into a timeout result.
fast_rc=0
_timeout 2 true >/dev/null || fast_rc=$?
[ "$fast_rc" = 0 ] \
  && ok "fast successful child is never reported as timed out" \
  || bad "fast successful child returned rc=$fast_rc instead of 0"
[ "$timeout_ps_mock" = 0 ] || unset -f ps

# A manual old process, including the --model= form, is not outsourcerer's to reap.
printf '%s %s %s %s %s\n' "$$" "1" "3600" "devin" "devin --model=glm-5-2 -p task" > "$TEST_ROOT/ps.rows"
orphans="$(OSRC_DEVIN_PS_FILE="$TEST_ROOT/ps.rows" OSRC_DEVIN_ZOMBIE_MINS=30 _devin_orphan_pids)"
[ -z "$orphans" ] \
  && ok "old manual devin --model= process is never claimed or reaped" \
  || bad "manual PID $$ was falsely claimed as an outsourcerer orphan (rows: $orphans)"
mkdir -p "$OSRC_JOBS/live-job"
printf '%s\n' "$$" > "$OSRC_JOBS/live-job/pid"
owned_rows="$(OSRC_DEVIN_PS_FILE="$TEST_ROOT/ps.rows" OSRC_DEVIN_ZOMBIE_MINS=30 _devin_orphan_pids)"
[ -z "$owned_rows" ] \
  && ok "an aged devin PID owned by a live outsourcerer job is preserved" \
  || bad "owned PID $$ was falsely classified as orphaned (rows: $owned_rows)"

# Exercise the reap logic with a fake process table and mocked killer. No live
# Devin process or real PID is started or signaled by this unit test.
rm -rf "$OSRC_JOBS/live-job"
printf '%s %s %s %s %s\n' 424242 1 3600 devin 'devin --model glm-5-2 -p task' > "$TEST_ROOT/ps.rows"
mkdir -p "$OSRC_JOBS/dead-job"
printf '%s\n' 424242 > "$OSRC_JOBS/dead-job/pid"
printf '%s\n' 999999 > "$OSRC_JOBS/dead-job/supervisor_pid"
_pid_start_file_match(){ [ "$(cat "$2" 2>/dev/null)" = 'Sun Aug 9 12:34:56 2026' ]; }
# Ownership is proven through _pid_start_file_match now: fake the LIVE identity the same way the
# old _pid_start_identity stub did, by comparing the record against the faked value, so the
# reuse case below (a different recorded start) still reads as "not ours".
printf '%s\n' 'Sun Aug 9 12:34:56 2026' > "$OSRC_JOBS/dead-job/pid_start"
: > "$OSRC_JOBS/dead-job/out.log"
touch -t 202001010000 "$OSRC_JOBS/dead-job/out.log"
_kill_tree(){ printf '%s\n' "$1" >> "$TEST_ROOT/killed-pids"; }
OSRC_DEVIN_PS_FILE="$TEST_ROOT/ps.rows" OSRC_DEVIN_ZOMBIE_MINS=30 _devin_zombie_preflight 2>/dev/null
[ "$(cat "$TEST_ROOT/killed-pids" 2>/dev/null)" = 424242 ] \
  && ok "zombie preflight reaps only the mocked old unowned Devin model PID" \
  || bad "zombie preflight did not invoke bounded cleanup for the mocked orphan"

# A stale dead-job record must not claim a different process that reused its PID.
: > "$TEST_ROOT/killed-pids"
printf '%s\n' 'Mon Jan 1 00:00:00 2001' > "$OSRC_JOBS/dead-job/pid_start"
OSRC_DEVIN_PS_FILE="$TEST_ROOT/ps.rows" OSRC_DEVIN_ZOMBIE_MINS=30 _devin_zombie_preflight 2>/dev/null
[ ! -s "$TEST_ROOT/killed-pids" ] \
  && ok "dead-job PID reuse with a different start time is never reaped" \
  || bad "stale dead-job record reaped a PID-reused process"
printf '%s\n' 'Sun Aug 9 12:34:56 2026' > "$OSRC_JOBS/dead-job/pid_start"

# Even proven ownership cannot override current output activity.
: > "$TEST_ROOT/killed-pids"
touch "$OSRC_JOBS/dead-job/out.log"
OSRC_DEVIN_PS_FILE="$TEST_ROOT/ps.rows" OSRC_DEVIN_ZOMBIE_MINS=30 _devin_zombie_preflight 2>/dev/null
[ ! -s "$TEST_ROOT/killed-pids" ] \
  && ok "proven orphan with fresh out.log is preserved as active" \
  || bad "actively-producing proven orphan was reaped"

# The identity mock above must not leak into the ownership cases below: restore the real
# helper from the source.
unset -f _pid_start_file_match
eval "$(sed -n '/^_pid_start_file_match() {/,/^}/p' "$SRC")"

# The canonical paid-ACU refusal is not a free-lane-down verdict.
quota_text='Your weekly usage quota has been exhausted'
quota_state="$(_devin_probe_classify 1 "$quota_text")"
[ "$quota_state" = "paid-tier-exhausted" ] \
  && ok "paid weekly quota exhaustion does not classify the free model as down" \
  || bad "paid quota classified '$quota_state', expected paid-tier-exhausted"

own_quota_text='The weekly quota for swe-2-high has been exhausted'
own_quota_state="$(_devin_probe_classify 1 "$own_quota_text" swe-2-high)"
[ "$own_quota_state" = "free-model-quota-exhausted" ] \
  && ok "a free model's own weekly quota exhaustion selects another free model" \
  || bad "free-model quota classified '$own_quota_state'"

retargeted_quota_text='The weekly quota for swe-2-flash-high has been exhausted'
retargeted_quota_state="$(_devin_probe_classify 1 "$retargeted_quota_text" swe-2-flash-high)"
[ "$retargeted_quota_state" = "free-model-quota-exhausted" ] \
  && ok "retargeted SWE probe classifies quota against its actual model" \
  || bad "retargeted SWE probe classified '$retargeted_quota_state'"

# The persisted-job classifier must make the same distinction. Historically it
# converted this exact paid message into RETRY-DIFFERENT-LANE/quota-exhausted
# for every Devin model, including a free model.
quota_job="$OSRC_JOBS/paid-text-on-free-glm"
mkdir -p "$quota_job"
printf '%s\n' '{"id":"paid-text-on-free-glm","lane":"dv","provider":"devin","model":"swe-2-high","cwd":""}' > "$quota_job/meta.json"
printf '%s\n' failed > "$quota_job/status"
printf '%s\n' 1 > "$quota_job/exit"
printf '%s\n' 'Error: Your weekly usage quota has been exhausted' > "$quota_job/out.log"
: > "$quota_job/last.txt"
classify_out="$(OSRC_HOME="$OSRC_HOME" OSRC_JOBS="$OSRC_JOBS" bash "$SRC" classify paid-text-on-free-glm 2>/dev/null)"
case "$classify_out" in
  RETRY-DIFFERENT-LANE*) bad "post-hoc classifier marked a free model quota-exhausted ($classify_out)" ;;
  *) ok "post-hoc classifier does not gate a free model on paid quota text" ;;
esac

own_quota_job="$OSRC_JOBS/own-quota-on-free-glm"
mkdir -p "$own_quota_job"
printf '%s\n' '{"id":"own-quota-on-free-glm","lane":"dv","provider":"devin","model":"swe-2-high","cwd":""}' > "$own_quota_job/meta.json"
printf '%s\n' failed > "$own_quota_job/status"
printf '%s\n' 1 > "$own_quota_job/exit"
printf '%s\n' 'Error: The weekly quota for swe-2-high has been exhausted' > "$own_quota_job/out.log"
: > "$own_quota_job/last.txt"
own_classify_out="$(OSRC_HOME="$OSRC_HOME" OSRC_JOBS="$OSRC_JOBS" bash "$SRC" classify own-quota-on-free-glm 2>/dev/null)"
case "$own_classify_out" in
  RETRY-DIFFERENT-LANE*$'\t'free-model-quota-exhausted) ok "free model own-quota retries on the other free lane" ;;
  *) bad "free model own-quota classified '$own_classify_out'" ;;
esac

grep -q '_devin_guard_before_delegation "$MODEL"' "$SRC" \
  && ok "foreground and continue delegations invoke the Devin guard" \
  || bad "Devin delegation path does not invoke the guard"
[ "$(grep -c '_devin_guard_before_delegation "\$MODEL"' "$SRC")" -ge 4 ] \
  && ok "the guard covers one-shot, continue, and both interactive session launch paths" \
  || bad "not every Devin launch path is guarded"
grep -q '^  _devin_zombie_preflight$' "$SRC" \
  && ok "doctor invokes the zombie reap preflight" \
  || bad "doctor does not invoke the zombie reap preflight"
grep -qF "paid Devin models exhausted; Free models: %s. Retry on one of those.\\n' \"\$(_live_free_names)\"" "$SRC" \
  && ok "paid-model failures explicitly name the live Free models" \
  || bad "paid quota failure still presents as blanket Devin exhaustion"

# The implementation must be bash-native even on hosts where coreutils is installed.
# Match executable invocations, including a command at the start of a line or after a pipe,
# while allowing the internal _timeout helper and prose that merely says "timeout".
if grep -Eq '(^|[;&|[:space:]])g?timeout[[:space:]]+[0-9]' "$SRC"; then
  bad "outsourcerer still invokes an external timeout/gtimeout binary"
else
  ok "no external timeout/gtimeout binary is used"
fi

# --- dead-job ownership must be locale-consistent: ps LOCALIZES lstart, so a pid_start written
# by the previous release under a non-English locale must still prove the candidate IS that
# job's recorded child (else the orphan reaper misses its own lane-blocker, or worse, claims a
# recycled pid). Real sleep, killed by pid. Not `locale -a | grep -q`: under pipefail the
# early-exiting grep SIGPIPEs the large output; capture and match instead.
# The dead supervisor is a child we forked and REAPED ourselves (osrc_test_dead_pid): provably gone,
# and its pid cannot come back without a full pid-space wrap. Root cause of the macOS CI flake
# (run 43751567057, both cases "got ''"): the old harness scanned down from the sleep's pid for the
# first pid kill -0 rejected, and kill -0 also rejects a pid whose process is still being created.
# That "dead" supervisor was alive a moment later, so the product (correctly) declined to call the
# job orphaned. Reproduced on macOS: 3/300 picks were alive 20 ms later under fork churn.
# On any future failure, _ow_why prints the evidence the CI log needs.
_ow_dead="$(osrc_test_dead_pid)"
sleep 60 & _ow_pid=$!
_ow_why() {
  local d="$1" sup="dead"
  kill -0 "$_ow_dead" 2>/dev/null && sup="ALIVE"
  printf '      | why: candidate=%s alive=%s supervisor=%s(%s) record=[%s] live_c=[%s] live_plain=[%s]\n' \
    "$_ow_pid" "$(kill -0 "$_ow_pid" 2>/dev/null && echo yes || echo no)" "$_ow_dead" "$sup" \
    "$(cat "$d/pid_start" 2>/dev/null)" "$(LC_ALL=C ps -o lstart= -p "$_ow_pid" 2>&1)" "$(ps -o lstart= -p "$_ow_pid" 2>&1)"
}
_locs="$(locale -a 2>/dev/null)"
case "$_locs" in
  *"fr_FR.UTF-8"*)
    mkdir -p "$OSRC_JOBS/ow-fr"
    echo "$_ow_pid" > "$OSRC_JOBS/ow-fr/pid"
    echo "$_ow_dead" > "$OSRC_JOBS/ow-fr/supervisor_pid"
    LC_TIME=fr_FR.UTF-8 ps -o lstart= -p "$_ow_pid" 2>/dev/null | tr -s ' ' > "$OSRC_JOBS/ow-fr/pid_start"
    got="$(_devin_pid_owned_by_dead_job "$_ow_pid" 2>/dev/null)"
    [ "$got" = "$OSRC_JOBS/ow-fr" ] \
      && ok "a plain-locale (fr_FR) pid_start still proves dead-job ownership" \
      || { bad "fr_FR pid_start did not match its own live process (got '$got') — the reaper would miss its own lane-blocker"; _ow_why "$OSRC_JOBS/ow-fr"; }
    rm -rf "$OSRC_JOBS/ow-fr"
    ;;
  *) echo "SKIP: fr_FR.UTF-8 locale not installed; plain-locale ownership case not exercised" ;;
esac
mkdir -p "$OSRC_JOBS/ow-c"
echo "$_ow_pid" > "$OSRC_JOBS/ow-c/pid"; echo "$_ow_dead" > "$OSRC_JOBS/ow-c/supervisor_pid"
LC_ALL=C ps -o lstart= -p "$_ow_pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]][[:space:]]*/ /g' > "$OSRC_JOBS/ow-c/pid_start"
got="$(_devin_pid_owned_by_dead_job "$_ow_pid" 2>/dev/null)"
[ "$got" = "$OSRC_JOBS/ow-c" ] \
  && ok "a C-locale pid_start (current writer) proves dead-job ownership" \
  || { bad "C-locale pid_start did not match (got '$got')"; _ow_why "$OSRC_JOBS/ow-c"; }
rm -rf "$OSRC_JOBS/ow-c"
mkdir -p "$OSRC_JOBS/ow-rec"
echo "$_ow_pid" > "$OSRC_JOBS/ow-rec/pid"; echo "$_ow_dead" > "$OSRC_JOBS/ow-rec/supervisor_pid"
printf 'Thu Jan  1 00:00:00 2020\n' > "$OSRC_JOBS/ow-rec/pid_start"
got="$(_devin_pid_owned_by_dead_job "$_ow_pid" 2>/dev/null)"
[ -z "$got" ] \
  && ok "a recorded start that differs (recycled pid) is NOT claimed as ours" \
  || bad "differing start record claimed the candidate: '$got'"
rm -rf "$OSRC_JOBS/ow-rec"
kill -KILL "$_ow_pid" 2>/dev/null; wait "$_ow_pid" 2>/dev/null; _ow_pid=""

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
