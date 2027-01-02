#!/usr/bin/env bash
# Cash cap is real or it refuses (torture 0.19.0 H1 H2 H3 M1 M2 M3):
#  H1 a metered lane whose spend cannot be read while the job runs refuses the cap (job + lane default)
#  H2 missing / truncated lib, no jq, or an unwritable job dir refuses instead of running uncapped
#  H3 a parked job resumes exactly once (sequential and racing resumes)
#  M1 `lane cash-cap` confirmation on a subscription lane is one clean line (bash 3.2 parse)
#  M2 session/continue refusal never recommends `bg ... session ...`
#  M3 second-opinion / image refuse --cash-cap instead of ignoring it
# No network, no real delegate.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T" OSRC_HOME="$T/home" OSRC_POLL=1 OSRC_NOINIT_SECS=60
mkdir -p "$OSRC_HOME"
. "$DIR/../outsourcerer.sh" >/dev/null 2>&1
export OSRC_JOBS="$OSRC_HOME/jobs" OSRC_LEDGER="$OSRC_HOME/ledger.jsonl"
mkdir -p "$OSRC_JOBS" "$T/work"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
job() { mkdir -p "$OSRC_JOBS/$1"; printf '{"id":"%s","verb":"explore","lane":"%s","model":"stub","cwd":"%s"}\n' "$1" "$2" "$T/work" > "$OSRC_JOBS/$1/meta.json"; }
cat > "$T/ran.sh" <<'EOF'
#!/usr/bin/env bash
: > "$OSRC_JOB_DIR/DELEGATE_RAN"; echo "OSRC::DONE ok"
EOF
chmod +x "$T/ran.sh"
refused() {  # <job> <rc> -> rc0 when the job was refused before its delegate ran
  [ "$2" != 0 ] && [ ! -e "$OSRC_JOBS/$1/DELEGATE_RAN" ] && [ "$(cat "$OSRC_JOBS/$1/status" 2>/dev/null)" = failed ] \
    && grep -q '^cash-cap-refused:' "$OSRC_JOBS/$1/reason" 2>/dev/null
}

# ---- H1: metered lanes with no live spend reading refuse the cap ------------------------------
job trc tokenrouter
OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/trc" 60 120 30 -- "$T/ran.sh" >/dev/null 2>"$T/trc.err"; rc=$?
if refused trc "$rc" && grep -q 'cannot read' "$OSRC_JOBS/trc/reason"; then ok "H1 tokenrouter job with --cash-cap refused before it runs, saying why"; else bad "H1 tokenrouter rc=$rc status=$(cat "$OSRC_JOBS/trc/status" 2>/dev/null) reason=$(cat "$OSRC_JOBS/trc/reason" 2>/dev/null) ran=$([ -e "$OSRC_JOBS/trc/DELEGATE_RAN" ] && echo yes)"; fi
job gic gi
OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/gic" 60 120 30 -- "$T/ran.sh" >/dev/null 2>&1; rc=$?
refused gic "$rc" && ok "H1 gi (metered, no live meter) refused" || bad "H1 gi rc=$rc ran=$([ -e "$OSRC_JOBS/gic/DELEGATE_RAN" ] && echo yes)"
( osrc_lane_cash_cap tokenrouter 5 ) >"$T/ld.out" 2>&1 && bad "H1 lane cash-cap accepted on tokenrouter: $(cat "$T/ld.out")" \
  || { grep -q 'cannot read' "$T/ld.out" && ok "H1 lane cash-cap refuses a metered lane it cannot read, saying why" || bad "H1 lane msg: $(cat "$T/ld.out")"; }
# a lane default written before the fix (or by hand) is refused at launch too, not ignored
printf 'tokenrouter 3\n' > "$OSRC_HOME/lane-cash-caps"
job trd tokenrouter
( unset OSRC_CASH_CAP; OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/trd" 60 120 30 -- "$T/ran.sh" ) >/dev/null 2>&1; rc=$?
refused trd "$rc" && grep -q 'lane cash-cap tokenrouter --clear' "$OSRC_JOBS/trd/reason" && ok "H1 standing default on an unreadable lane refuses and names the clear command" || bad "H1 lane default rc=$rc reason=$(cat "$OSRC_JOBS/trd/reason" 2>/dev/null)"
rm -f "$OSRC_HOME/lane-cash-caps"
# the or lane stays capped (live per-generation meter)
job orok or
( OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore _osrc_cashcap_arm "$OSRC_JOBS/orok" -- x explore t ) 2>/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .applied "$OSRC_JOBS/orok/cashcap.json" 2>/dev/null)" = true ] && ok "H1 or lane still arms an applied cap" || bad "H1 or rc=$rc"

# ---- H2: fail closed ----------------------------------------------------------------------------
cp -R "$DIR/.." "$T/inst1"; rm -f "$T/inst1/lib/cashcap.sh"
# A new process (no sentinel inherited from this shell) with $0 = the copied install, so its lib/ loads.
fresh() { bash -c 'c=("$@"); set --; . "$0" >/dev/null 2>&1; "${c[@]}"' "$@"; }
fresh "$T/inst1/outsourcerer.sh" _osrc_spend_libs_ok && bad "H2 libs_ok passes with lib/cashcap.sh missing" || ok "H2 missing cashcap.sh fails the spend-lib check"
fresh "$T/inst1/outsourcerer.sh" _osrc_spend_gate x >/dev/null 2>&1; rc=$?
[ "$rc" = 70 ] && ok "H2 missing cashcap.sh turns the spend gate into a refusal (rc 70)" || bad "H2 gate rc=$rc"
cp -R "$DIR/.." "$T/inst2"; L="$T/inst2/lib/cashcap.sh"; head -n "$(( $(wc -l < "$L") / 2 ))" "$L" > "$L.cut" && mv "$L.cut" "$L"
fresh "$T/inst2/outsourcerer.sh" _osrc_spend_libs_ok && bad "H2 libs_ok passes with a truncated cashcap.sh" || ok "H2 truncated cashcap.sh fails the spend-lib check"
# lib/strays.sh holds the one way a supervisor stops a job, so without it a cap could not stop anything.
cp -R "$DIR/.." "$T/inst3"; fresh "$T/inst3/outsourcerer.sh" _osrc_spend_libs_ok && ok "H2 a whole copy passes the lib check" || bad "H2 a whole copy fails the lib check"
L="$T/inst3/lib/strays.sh"; head -n "$(( $(wc -l < "$L") / 2 ))" "$L" > "$L.cut" && mv "$L.cut" "$L"
fresh "$T/inst3/outsourcerer.sh" _osrc_spend_libs_ok && bad "H2 libs_ok passes with a truncated strays.sh" || ok "H2 truncated strays.sh fails the lib check"
rm -f "$L"; fresh "$T/inst3/outsourcerer.sh" _osrc_spend_gate x >/dev/null 2>&1; rc=$?
[ "$rc" = 70 ] && ok "H2 missing strays.sh turns the spend gate into a refusal (rc 70)" || bad "H2 strays gate rc=$rc"
( export _OSRC_LIBEND_STRAYS=1 _OSRC_LIBEND_CAPS=1; fresh "$T/inst3/outsourcerer.sh" _osrc_spend_libs_ok ) && bad "H2 an inherited marker hides a missing strays.sh" || ok "H2 an inherited marker does not hide a missing strays.sh"
fresh "$T/inst3/outsourcerer.sh" cmd_image -m gpt-image "a cat" >"$T/img.out" 2>&1; rc=$?
[ "$rc" != 0 ] && grep -q 'no image was started' "$T/img.out" && ok "H2 missing strays.sh refuses an image too" || bad "H2 image rc=$rc $(head -c 200 "$T/img.out")"
job nostop or
( unset _OSRC_LIBEND_STRAYS; OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/nostop" 60 120 30 -- "$T/ran.sh" ) >/dev/null 2>&1; rc=$?
[ "$rc" = 1 ] && [ ! -e "$OSRC_JOBS/nostop/DELEGATE_RAN" ] && [ "$(cat "$OSRC_JOBS/nostop/status")" = failed ] && grep -q '^install-incomplete:' "$OSRC_JOBS/nostop/reason" \
  && ok "H2 a supervisor without strays.sh starts nothing" || bad "H2 supervisor without strays.sh rc=$rc ran=$([ -e "$OSRC_JOBS/nostop/DELEGATE_RAN" ] && echo yes)"
# An update can stop between any two files: each one that stops a job must manage without lib/strays.sh.
for f in cashcap watchdog; do
  out="$(bash -c '_kill_job() { echo "stop $1 $2"; }; . "$0" >/dev/null 2>&1; _osrc_strays_kill jd 42' "$T/inst3/lib/$f.sh" 2>&1)"
  [ "$out" = "stop jd 42" ] && ok "H2 $f.sh alone can still stop a job" || bad "H2 $f.sh alone cannot stop a job: $out"
done
fresh "$DIR/../outsourcerer.sh" type _osrc_strays_kill 2>/dev/null | grep -q _osrc_strays_note && ok "H2 a whole install uses the full stop" || bad "H2 a whole install kept the short stop"
job nojq or
( have() { [ "$1" != jq ] && command -v "$1" >/dev/null; }; OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/nojq" 60 120 30 -- "$T/ran.sh" ) >/dev/null 2>&1; rc=$?
refused nojq "$rc" && ok "H2 no jq: capped job refused, not run uncapped" || bad "H2 nojq rc=$rc ran=$([ -e "$OSRC_JOBS/nojq/DELEGATE_RAN" ] && echo yes)"
job ro or
( OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore; export OSRC_CASH_CAP OSRC_JOB_VERB; chmod 500 "$OSRC_JOBS/ro"; _osrc_cashcap_arm "$OSRC_JOBS/ro" -- x explore t ) >/dev/null 2>&1; rc=$?
chmod 700 "$OSRC_JOBS/ro"
[ "$rc" != 0 ] && [ ! -e "$OSRC_JOBS/ro/cashcap.json" ] && ok "H2 unwritable cashcap.json: arm refuses (rc $rc)" || bad "H2 write-fail arm rc=$rc"
job nolib or
( unset -f _osrc_cashcap_arm; OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/nolib" 60 120 30 -- "$T/ran.sh" ) >/dev/null 2>&1; rc=$?
refused nolib "$rc" && ok "H2 supervise with the arm function gone refuses a capped job" || bad "H2 nolib rc=$rc ran=$([ -e "$OSRC_JOBS/nolib/DELEGATE_RAN" ] && echo yes)"

# ---- H3: one resume per parked job --------------------------------------------------------------
park() {  # <job> -> a job parked at a $2 cap after $2.10
  job "$1" or
  printf '{"cap":2,"applied":true,"carry":0,"lane":"or","parked":true,"spent_at_park":2.1}\n' > "$OSRC_JOBS/$1/cashcap.json"
  printf '%s\0' "fix the parser" > "$OSRC_JOBS/$1/cashcap.argv"; printf 'or\n' > "$OSRC_JOBS/$1/cashcap.provider"
}
cat > "$T/self.sh" <<'EOF'
#!/usr/bin/env bash
[ "$PWD" -ef "$HOME/work" ] || exit 1
: > "$OSRC_JOBS/$OSRC_CAP_PARENT/.resume.claim/armed"
sleep "${SELF_SLEEP:-0}"; echo launched >> "$RESUME_LOG"; echo "job leg-$$"
EOF
chmod +x "$T/self.sh"
park unknown
jq '.unpriced_calls=1' "$OSRC_JOBS/unknown/cashcap.json" > "$T/state" && cp "$T/state" "$OSRC_JOBS/unknown/cashcap.json"
( OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume unknown --cash-cap 9 ) 2>"$T/unknown.err"; rc=$?
[ "$rc" != 0 ] && grep -qi unpriced "$T/unknown.err" && ok "resume refuses partial spend" || bad "unpriced resume"
park late
echo gen-123-late > "$OSRC_JOBS/late/out.log"
( OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume late --cash-cap 9 ) 2>"$T/late.err"; rc=$?
[ "$rc" != 0 ] && grep -qi unpriced "$T/late.err" && ok "resume checks calls beyond the poll limit" || bad "missed late call"
(
  mkdir -p "$T/over"; : > "$T/over/out.log"
  _osrc_cashcap_park() { echo "$7" > "$T/trigger"; }
  OSRC_CASHCAP_OVER_PCT=10 _cap_wrap "$T/over" 0 10 12 limit cash poll
) 2>/dev/null; rc=$?
[ "$rc" = 3 ] && [ "$(cat "$T/trigger")" = overshoot ] && ok "first poll stops overshoot" || bad "first overshoot"
(
  park stale
  d="$OSRC_JOBS/stale"
  OSRC_CAP_LAUNCHER=123 _cap_claim "$d" "$d/cashcap.json" || exit 1
  [ "$(cat "$d/.resume.claim/launcher")" = 123 ] || exit 1
  _factory_owner_dead() { [ "$1" = 456 ]; }
  if _cap_recover_claim "$d"; then exit 1; fi
  echo 456 > "$d/.resume.claim/launcher"
  _cap_recover_claim "$d" && [ ! -e "$d/.resume.claim" ]
) && ok "only a dead launcher loses its unbound claim" || bad "unbound claim recovery"
(
  park collecting
  d="$OSRC_JOBS/collecting"
  _osrc_cleanup_guard() { touch "$T/removed"; }
  mkdir "$d/.resume.claim"
  if _cap_gc_remove "$d" pin; then exit 1; fi
  [ ! -e "$T/removed" ] || exit 1
  : > "$d/.resume.claim/armed"
  _cap_gc_remove "$d" pin && [ -e "$T/removed" ]
) && ok "collection rechecks a claim before removal" || bad "collection during resume"
(
  park legacy; job follow or
  d="$OSRC_JOBS/legacy"; mkdir "$d/.resume.claim"; echo date > "$d/.resume.claim/at"
  if _cap_cleanup_owner legacy; then exit 1; fi
  echo '{"resumed":true}' > "$d/cashcap.json"
  echo '{"resumed_from":"legacy"}' > "$OSRC_JOBS/follow/cashcap.json"
  echo running > "$OSRC_JOBS/follow/status"
  if _cap_cleanup_owner legacy; then exit 1; fi
  echo done > "$OSRC_JOBS/follow/status"
  [ "$(_cap_cleanup_owner legacy)" = legacy ]
) && ok "legacy cleanup waits for the continuation" || bad "legacy cleanup"
(
  park prior; job next or
  d="$OSRC_JOBS/prior"; jd="$OSRC_JOBS/next"; pd="$OSRC_HOME/plans/retry"
  mkdir -p "$pd/tasks" "$pd/token-legs" "$d/.resume.claim"
  echo '{}' > "$pd/plan.json"
  echo next > "$d/.resume.claim/job"
  for leg in "$d" "$jd"; do echo retry/t1 > "$leg/task_ref"; echo a > "$leg/task_attempt"; done
  echo '{"job":"prior","id":"t1","jobs":["prior"],"state":"held","hold":{"generated":true,"reason":"cash-cap-parked"},"attempt_token":"a"}' > "$pd/tasks/t1.json"
  echo '{"applied":true,"resumed_from":"prior","cap":5,"carry":2.1}' > "$jd/cashcap.json"
  OSRC_CAP_PARENT=prior
  # Publish cancel exactly when the lock wait ends. Model the token meter
  # reserving a leg before the supervisor sees that cancellation.
  (
    _plan_lock() { : > "$jd/cancel-requested"; }
    _plan_unlock() { :; }
    _plan_can_claim() { :; }
    _token_start() { : > "$pd/token-legs/next"; _token_active=1; }
    if _token_arm "$jd" x explore task; then exit 1; fi
    [ ! -e "$pd/token-legs/next" ]
  ) || exit 1
  jq -e '.job=="prior"' "$pd/tasks/t1.json" && [ ! -f "$d/.resume.claim/armed" ] &&
    jq -e '.resumed!=true' "$d/cashcap.json" || exit 1
  rm "$jd/cancel-requested"
  (
    _osrc_job_cancel_requested() { jq -e '.job=="next"' "$pd/tasks/t1.json" >/dev/null; }
    if _cap_ack "$jd"; then exit 1; fi
    jq -e '.job=="prior" and .state=="held"' "$pd/tasks/t1.json"
  ) || exit 1
  : > "$pd/token-legs/next"
  ( _cap_attach "$jd" "$d" ) || exit 1
  jq -e '.job=="next"' "$pd/tasks/t1.json" || exit 1
  echo 456 > "$jd/resume-started"
  _factory_owner_dead() { [ "$1" = 456 ]; }
  cp "$pd/tasks/t1.json" "$pd/transferred"
  jq '.state="canceled"' "$pd/transferred" > "$pd/tasks/t1.json"
  if _cap_recover_claim "$d"; then exit 1; fi
  jq -e '.state=="canceled"' "$pd/tasks/t1.json" && [ -e "$pd/token-legs/next" ] || exit 1
  cp "$pd/transferred" "$pd/tasks/t1.json"
  _cap_recover_claim "$d" && [ ! -e "$pd/token-legs/next" ] && [ ! -d "$d/.resume.claim" ] &&
    jq -e '.job=="prior" and .jobs==["prior"] and .state=="held" and .hold.generated' "$pd/tasks/t1.json"
) && ok "cancel or crash before dispatch preserves the parked task" || bad "resume transfer recovery"
# Callers pass their own names into the task filter. A plain name bound around it hides theirs.
names="$(sed -n '/^_task_update_locked()/,/^}/p' "$DIR/../factory-tasks.sh" | grep -oE ' as \\?\$[A-Za-z_]+' | grep -v '__' || true)"
[ -z "$names" ] && ok "the shared task update binds only reserved names" || bad "the shared task update binds $names"
park p1
( RESUME_LOG="$T/p1.log" OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume p1 --cash-cap 5 ) >/dev/null 2>&1
( RESUME_LOG="$T/p1.log" OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume p1 --cash-cap 9 ) >/dev/null 2>"$T/p1b.err"; rc=$?
n="$(wc -l < "$T/p1.log" 2>/dev/null | tr -d ' ')"
[ "$n" = 1 ] && [ "$rc" != 0 ] && grep -q 'already resumed' "$T/p1b.err" && ok "H3 second resume of one parked job refused" || bad "H3 sequential launches=$n rc=$rc err=$(cat "$T/p1b.err")"
park p2
for i in 1 2 3 4; do ( RESUME_LOG="$T/p2.log" SELF_SLEEP=1 OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume p2 --cash-cap 5 ) >/dev/null 2>&1 & done; wait
n="$(wc -l < "$T/p2.log" 2>/dev/null | tr -d ' ')"
[ "$n" = 1 ] && ok "H3 four racing resumes launch exactly one leg" || bad "H3 racing launches=$n"
# Ubuntu 26.04's mkdir (uutils) can report success for a directory another process just made. With a
# mkdir that always does, the claim must still elect one resume (CI run 48893907623 launched three).
park p4
mkdir() { command mkdir -p "$@"; }
for i in 1 2 3 4; do ( RESUME_LOG="$T/p4.log" SELF_SLEEP=1 OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume p4 --cash-cap 5 ) >/dev/null 2>&1 & done; wait
unset -f mkdir
n="$(wc -l < "$T/p4.log" 2>/dev/null | tr -d ' ')"
[ "$n" = 1 ] && ok "H3 racing resumes launch one leg even when mkdir accepts an existing directory" || bad "H3 racing launches with a lying mkdir=$n"
park p3
cat > "$T/selffail.sh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$T/selffail.sh"
( OSRC_CASHCAP_SELF="$T/selffail.sh" osrc_cashcap_resume p3 --cash-cap 5 ) >/dev/null 2>&1
( RESUME_LOG="$T/p3.log" OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume p3 --cash-cap 5 ) >/dev/null 2>&1
[ "$(wc -l < "$T/p3.log" 2>/dev/null | tr -d ' ')" = 1 ] && ok "H3 a resume whose launch failed releases the claim for a retry" || bad "H3 retry after failed launch"

# ---- M1: lane cash-cap confirmation on a subscription lane ------------------------------------
out="$( osrc_lane_billing() { printf subscription; }; osrc_lane_cash_cap cc 4 2>&1 )"; rc=$?
[ "$rc" = 0 ] && [ "$out" = 'lane cash-cap: cc jobs park at $4 (billing now: subscription; no cash is spent here, so the cap stays idle until the lane bills)' ] \
  && ok "M1 subscription-lane confirmation is one clean line" || bad "M1 rc=$rc out=[$out]"
osrc_lane_cash_cap cc --clear >/dev/null 2>&1

# ---- M2 / M3: verbs that cannot be capped refuse, with honest advice --------------------------
for v in session continue cont; do
  ( unset OSRC_JOB_DIR; _osrc_cashcap_argv "$v" --cash-cap 3 "hello there" ) >/dev/null 2>"$T/m2.err"; rc=$?
  if [ "$rc" != 0 ] && ! grep -q "bg --cash-cap 3 $v" "$T/m2.err" && grep -qi 'session' "$T/m2.err"; then ok "M2 $v refusal does not recommend bg $v"; else bad "M2 $v rc=$rc err=$(cat "$T/m2.err")"; fi
done
for v in second-opinion second image; do
  ( unset OSRC_JOB_DIR; _osrc_cashcap_argv "$v" --cash-cap 3 "a prompt" ) >/dev/null 2>"$T/m3.err"; rc=$?
  [ "$rc" != 0 ] && grep -q -- '--cash-cap' "$T/m3.err" && ok "M3 $v refuses --cash-cap" || bad "M3 $v rc=$rc err=$(cat "$T/m3.err")"
done
( _osrc_cashcap_argv bg --cash-cap 3 edit x ) >/dev/null 2>&1 && ok "bg still takes --cash-cap" || bad "bg refused"

printf 'passed=%s failed=%s\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
