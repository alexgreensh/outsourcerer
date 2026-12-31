#!/usr/bin/env bash
# Per-job cash cap (lib/cashcap.sh): a stub PAID lane reports its running cost while the real
# _supervise watchdog polls it. Proves warn at 80%, wrap-up request at 100%, the park (status, reason,
# note, cashcap.json), the ledger row, lane defaults, the foreground refusal, the resume command and
# the prompt block. No network, no real delegate.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T" OSRC_HOME="$T/home" OSRC_POLL=1 OSRC_NOINIT_SECS=60
mkdir -p "$OSRC_HOME"
. "$DIR/../outsourcerer.sh" >/dev/null 2>&1
export OSRC_JOBS="$OSRC_HOME/jobs" OSRC_LEDGER="$OSRC_HOME/ledger.jsonl"
mkdir -p "$OSRC_JOBS" "$T/work"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
job() { mkdir -p "$OSRC_JOBS/$1"; printf '{"id":"%s","verb":"explore","lane":"%s","model":"stub","cwd":"%s"}\n' "$1" "$2" "$T/work" > "$OSRC_JOBS/$1/meta.json"; }
cc() { jq -r "$2" "$OSRC_JOBS/$1/cashcap.json" 2>/dev/null; }

# The stub paid lane: prints a cumulative OSRC::COST line every second (+$step), and when
# $OSRC_JOB_DIR/WRAPUP_NOW appears, answers with a wrap-up note (unless told to ignore it).
cat > "$T/paid-lane.sh" <<'EOF'
#!/usr/bin/env bash
step="$1"; mode="${2:-cooperate}"; spent=0; i=0
echo "OSRC::PROGRESS 1/3 reading the code"
while [ "$i" -lt 60 ]; do
  # Like the prompt asks: check for the wrap-up request BEFORE each step, so no step is spent after it.
  if [ "$mode" != ignore ] && [ -f "$OSRC_JOB_DIR/WRAPUP_NOW" ]; then
    printf 'OSRC::WRAPUP\nDone: edited files 1-%s\nLeft: file %s onward and the tests\nResume: continue at file %s\nOSRC::WRAPUP_END\n' "$i" "$((i+1))" "$((i+1))"
    [ "$mode" = exit ] && exit 0
    sleep 300; exit 0
  fi
  i=$((i+1)); spent="$(awk -v s="$spent" -v d="$step" 'BEGIN{printf "%.2f", s+d}')"
  echo "OSRC::COST $spent"
  echo "OSRC::PROGRESS 2/3 editing file $i"
  sleep 1
done
EOF
chmod +x "$T/paid-lane.sh"

# 1. cooperative delegate: warn, ask, note, park.
job coop or
start=$(date +%s)
OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore OSRC_CASHCAP_GRACE=900 _supervise "$OSRC_JOBS/coop" 60 120 600 -- "$T/paid-lane.sh" 0.5 >/dev/null 2>"$T/coop.err"
rc=$?; el=$(( $(date +%s) - start ))
if [ "$rc" = 3 ] && [ "$(cat "$OSRC_JOBS/coop/status")" = blocked ] && grep -q '^cash-cap-parked: spent \$' "$OSRC_JOBS/coop/reason"; then ok "cooperative job parks blocked rc3 with a cash-cap reason (${el}s)"; else bad "coop rc=$rc status=$(cat "$OSRC_JOBS/coop/status") reason=$(cat "$OSRC_JOBS/coop/reason" 2>/dev/null)"; fi
if [ "$(cc coop .parked)" = true ] && [ "$(cc coop .note_from)" = delegate ] && [ "$(cc coop .park_trigger)" = note ] && [ "$(cc coop .cap)" = 2 ]; then ok "cashcap.json records cap, park and a delegate-written note"; else bad "coop cashcap.json: $(cat "$OSRC_JOBS/coop/cashcap.json")"; fi
if grep -q '^Left: file' "$OSRC_JOBS/coop/wrapup.md" && grep -q 'resume coop --cash-cap 4.00' "$OSRC_JOBS/coop/wrapup.md" && cmp -s "$OSRC_JOBS/coop/wrapup.md" "$OSRC_JOBS/coop/last.txt"; then ok "wrapup.md holds the delegate's Done/Left/Resume note + resume command, and is the job's result"; else bad "coop wrapup: $(cat "$OSRC_JOBS/coop/wrapup.md" 2>/dev/null)"; fi
if grep -q '"kind":"limit".*"target":"coop".*cash-cap:\$2 spent' "$OSRC_HOME/lanes/events.jsonl" && grep -q 'cash-cap parked' "$OSRC_HOME/lanes/events.jsonl"; then ok "80% warning and park both land as EVENT limit rows"; else bad "coop events: $(cat "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null)"; fi
if [ "$(grep -c '"target":"coop".*cash-cap:\$2 spent' "$OSRC_HOME/lanes/events.jsonl")" = 1 ]; then ok "80% warning fires once"; else bad "80% warning count"; fi
# The cap is checked once per watchdog poll, so the stub's $0.50/s can run past $2 before the note
# lands. What must hold: it parked only after reaching the cap, and the record is the TRUE spend
# (the highest cost the lane reported), never the cap figure.
sp="$(cc coop .spent_at_park)"; top="$(grep -oE '^OSRC::COST [0-9.]+' "$OSRC_JOBS/coop/out.log" | awk '{print $2}' | sort -n | tail -1)"
if awk -v s="$sp" -v t="$top" 'BEGIN{exit !(s>=2 && s==t)}'; then ok "parked after reaching the cap and recorded the true spend (\$$sp of \$2)"; else bad "coop spent_at_park=$sp top=$top"; fi
[ -f "$OSRC_JOBS/coop/WRAPUP_NOW" ] && bad "WRAPUP_NOW left behind" || ok "WRAPUP_NOW cleared after the park"

# 2. delegate that ignores the request: the overshoot bound (cap+10%) must be what parks it. Grace is set
# far past the stub's own 60s life, so only the overshoot path can produce park_trigger=overshoot; a broken
# bound ends as trigger=exit instead. No wall-clock assertion (load-independent).
job deaf or
OSRC_CASH_CAP=2 OSRC_JOB_VERB=explore OSRC_CASHCAP_GRACE=900 _supervise "$OSRC_JOBS/deaf" 60 120 60 -- "$T/paid-lane.sh" 0.5 ignore >/dev/null 2>&1
rc=$?; pid="$(cat "$OSRC_JOBS/deaf/pid")"
if [ "$rc" = 3 ] && [ "$(cc deaf .note_from)" = log ] && [ "$(cc deaf .park_trigger)" = overshoot ] && grep -q 'built from its log' "$OSRC_JOBS/deaf/wrapup.md" && grep -q 'OSRC::PROGRESS 2/3 editing file' "$OSRC_JOBS/deaf/wrapup.md"; then ok "deaf delegate parked by the overshoot bound with a log-built note"; else bad "deaf rc=$rc from=$(cc deaf .note_from) trigger=$(cc deaf .park_trigger)"; fi
kill -0 "$pid" 2>/dev/null && bad "deaf delegate still alive after park" || ok "parked delegate process is stopped"

# 3. delegate exits on its own right after the note: still a park, not a finish. It normally lands on the
# exit path (trigger=exit); a poll that catches the note in the microseconds before exit parks it via the
# note path (trigger=note). Both are the correct park; anything else (unparked, grace, overshoot) fails.
job quits or
OSRC_CASH_CAP=1 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/quits" 60 120 60 -- "$T/paid-lane.sh" 0.5 exit >/dev/null 2>&1
rc=$?
if [ "$rc" = 3 ] && [ "$(cc quits .parked)" = true ] && [ "$(cc quits .note_from)" = delegate ] && case "$(cc quits .park_trigger)" in exit|note) true ;; *) false ;; esac; then ok "delegate that stops after its note is parked, not graded done"; else bad "quits rc=$rc status=$(cat "$OSRC_JOBS/quits/status") $(cat "$OSRC_JOBS/quits/cashcap.json" 2>/dev/null)"; fi

# 4. free lane: cap recorded idle, job runs to its own end.
job freebie local
cat > "$T/short.sh" <<'EOF'
#!/usr/bin/env bash
echo "OSRC::COST 9.00"; echo "work"; echo "OSRC::DONE finished"
EOF
chmod +x "$T/short.sh"
OSRC_CASH_CAP=1 OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/freebie" 60 120 30 -- "$T/short.sh" >/dev/null 2>&1
rc=$?
if [ "$rc" = 0 ] && [ "$(cc freebie .applied)" = false ] && grep -q 'bills free' "$OSRC_JOBS/freebie/cashcap.json"; then ok "free lane: cap recorded as idle with the reason, job not parked"; else bad "freebie rc=$rc $(cat "$OSRC_JOBS/freebie/cashcap.json" 2>/dev/null)"; fi

# 5. no cap anywhere: nothing armed.
job nocap or
OSRC_JOB_VERB=explore _supervise "$OSRC_JOBS/nocap" 60 120 30 -- "$T/short.sh" >/dev/null 2>&1
[ ! -e "$OSRC_JOBS/nocap/cashcap.json" ] && ok "no cap set: no cashcap state" || bad "nocap armed a cap"

# 6. lane default + its verb.
out="$(osrc_lane_cash_cap or 1.5 2>&1)"
job lanedef or
( unset OSRC_CASH_CAP; OSRC_JOB_VERB=explore _osrc_cashcap_arm "$OSRC_JOBS/lanedef" -- x explore "task" ) 2>/dev/null
if [ "$(cc lanedef .cap)" = 1.5 ] && [ "$(cc lanedef .source)" = lane ] && grep -q 'park at \$1.5' <<<"$out"; then ok "lane cash-cap default applies to a job with no --cash-cap"; else bad "lanedef: $out / $(cat "$OSRC_JOBS/lanedef/cashcap.json" 2>/dev/null)"; fi
osrc_lane_cash_cap or --clear >/dev/null 2>&1
osrc_lane_cash_cap >/dev/null 2>&1; [ -z "$(_osrc_cashcap_lane_default or)" ] && ok "lane cash-cap --clear removes the default" || bad "clear"
( osrc_lane_cash_cap or abc ) >/dev/null 2>&1 && bad "malformed lane cap accepted" || ok "malformed lane cap refused"

# 7. ledger row carries cap and park.
OSRC_LEDGER_FORCE=1 OSRC_JOB_DIR="$OSRC_JOBS/coop" OSRC_RUN_ID=coop record_ledger or stub mid explore "job:coop" "2.05" or
row="$(tail -1 "$OSRC_LEDGER")"
if [ "$(printf '%s' "$row" | jq -r '[.cash_cap, .parked, .park_reason, (.cash_spent_at_park > 0)] | map(tostring) | join(",")')" = "2,true,cash-cap,true" ]; then ok "ledger row records the cap and the park"; else bad "ledger row: $row"; fi
OSRC_LEDGER_FORCE=1 OSRC_RUN_ID=plain record_ledger or stub mid explore "job:plain" "0.10" or
[ "$(tail -1 "$OSRC_LEDGER" | jq -r 'has("cash_cap")')" = false ] && ok "uncapped rows unchanged" || bad "uncapped row grew cap fields"

# 8. spend reading: ledger rows for this run count; a lower OSRC::COST cannot lower it.
job readr or
printf '{"cap":5,"applied":true,"carry":0.25,"lane":"or"}\n' > "$OSRC_JOBS/readr/cashcap.json"
printf 'OSRC::COST 3.00\nOSRC::COST 0\n{"type":"result","total_cost_usd":1.2}\n' > "$OSRC_JOBS/readr/out.log"
s1="$(_osrc_cashcap_spent "$OSRC_JOBS/readr")"
printf '{"run_id":"readr","cost_usd":"~4.5"}\n' >> "$OSRC_LEDGER"
s2="$(_osrc_cashcap_spent "$OSRC_JOBS/readr")"
if [ "$s1" = 3.250000 ] && [ "$s2" = 4.750000 ]; then ok "spent = carry + max(log, ledger): forged-down COST ignored, ledger row counted"; else bad "spent s1=$s1 s2=$s2"; fi
_or_gen_cost() { case "$1" in gen-1-aa) printf '0.70' ;; gen-2-bb) printf '0.90' ;; *) return 0 ;; esac; }
job orl or
printf '{"cap":5,"applied":true,"carry":0,"lane":"or"}\n' > "$OSRC_JOBS/orl/cashcap.json"
printf '{"id":"gen-1-aa"}\n{"id":"gen-2-bb"}\n{"id":"gen-3-cc"}\n' > "$OSRC_JOBS/orl/out.log"
s3="$(_osrc_cashcap_spent "$OSRC_JOBS/orl")"
if [ "$s3" = 1.600000 ] && [ "$(wc -l < "$OSRC_JOBS/orl/.cashcap.gens" | tr -d ' ')" = 2 ]; then ok "OpenRouter lane metered live per generation (unpublished gen retried later)"; else bad "or live s3=$s3"; fi

# 8b. ids OpenRouter never prices: asked once per poll, in rotation, and the job parks if they stay so.
_or_gen_cost() { printf '%s %s\n' "$1" "${2:-}" >> "$T/asked"; case "$1" in gen-9-*) printf '0.50' ;; *) return 0 ;; esac; }
job stuck or
printf '{"cap":5,"applied":true,"carry":0,"lane":"or","parked":false}\n' > "$OSRC_JOBS/stuck/cashcap.json"
{ for i in 1 2 3 4 5; do printf '{"id":"gen-%s-bad"}\n' "$i"; done; printf '{"id":"gen-9-aa"}\n{"id":"gen-9-bb"}\n'; } > "$OSRC_JOBS/stuck/out.log"
: > "$T/asked"; _osrc_cashcap_spent "$OSRC_JOBS/stuck" >/dev/null
[ "$(wc -l < "$T/asked" | tr -d ' ')" = 5 ] && [ "$(cut -d' ' -f2 "$T/asked" | sort -u)" = 1 ] && ok "one try per id, five ids per poll" || bad "first poll asked: $(tr '\n' ',' < "$T/asked")"
s4="$(_osrc_cashcap_spent "$OSRC_JOBS/stuck")"
[ "$s4" = 1.000000 ] && ok "five unpriceable ids do not hide later spend" || bad "rotation: spent $s4, want 1.000000"
( OSRC_CASHCAP_UNPRICED_TRIES=2 OSRC_CASHCAP_UNPRICED_SECS=300 _osrc_cashcap_poll "$OSRC_JOBS/stuck" "" ) 2>/dev/null
[ ! -f "$OSRC_JOBS/stuck/WRAPUP_NOW" ] && ok "a price that is only late does not park the job" || bad "parked before the wait was over"
export OSRC_CASHCAP_UNPRICED_TRIES=2 OSRC_CASHCAP_UNPRICED_SECS=0 OSRC_CASHCAP_GRACE=0
_osrc_cashcap_poll "$OSRC_JOBS/stuck" "" 2>/dev/null; rc1=$?
_osrc_cashcap_poll "$OSRC_JOBS/stuck" "" 2>/dev/null; rc2=$?
if [ "$rc1/$rc2" = 0/3 ] && [ "$(cat "$OSRC_JOBS/stuck/status")" = blocked ] && [ "$(cc stuck .unpriced_calls)" = 5 ] && grep -q '5 OpenRouter call(s) had no readable price' "$OSRC_JOBS/stuck/reason"; then ok "ids that stay unpriced park the job and the reason says so"; else bad "stuck rc=$rc1/$rc2 $(cat "$OSRC_JOBS/stuck/reason" 2>/dev/null) $(cat "$OSRC_JOBS/stuck/cashcap.json")"; fi
printf 'gen-1500000000-old 9 %s\n' "$(date +%s)" > "$OSRC_JOBS/stuck/.cashcap.miss"
[ "$(_osrc_cashcap_unpriced "$OSRC_JOBS/stuck")" = 0 ] && ok "an old id quoted in the log never parks a job" || bad "an old quoted id counts as this job's spend"
unset OSRC_CASHCAP_UNPRICED_TRIES OSRC_CASHCAP_UNPRICED_SECS OSRC_CASHCAP_GRACE

# 9. argv: --cash-cap stripped into env; foreground verbs refused; bad amounts refused.
( _osrc_cashcap_argv --provider cc bg --cash-cap 3 edit "fix it" && printf '%s|' "$OSRC_CASH_CAP" "${_OSRC_CC_ARGV[@]}" ) > "$T/argv.out" 2>/dev/null
[ "$(cat "$T/argv.out")" = '3|--provider|cc|bg|edit|fix it|' ] && ok "--cash-cap N stripped from argv into OSRC_CASH_CAP" || bad "argv: $(cat "$T/argv.out")"
( _osrc_cashcap_argv bg edit --cash-cap=2.5 "x" && printf '%s' "$OSRC_CASH_CAP" ) > "$T/argv2.out" 2>/dev/null
[ "$(cat "$T/argv2.out")" = 2.5 ] && ok "--cash-cap=N form" || bad "argv2: $(cat "$T/argv2.out")"
( unset OSRC_JOB_DIR; _osrc_cashcap_argv --provider cc run --cash-cap 3 "x" ) >/dev/null 2>"$T/fg.err" && bad "foreground run accepted a cash cap" || { grep -q 'bg --cash-cap 3 run' "$T/fg.err" && ok "foreground run refuses --cash-cap and names the bg form" || bad "fg msg: $(cat "$T/fg.err")"; }
( _osrc_cashcap_argv bg --cash-cap 0 edit x ) >/dev/null 2>&1 && bad "zero cap accepted" || ok "zero / malformed cap refused"
[ "$( ( _osrc_cashcap_argv bg edit "talk about --cash-cap= later" && echo found ) 2>/dev/null)" = found ] && bad "task text read as a flag" || ok "task text mentioning the flag is left alone"

# 10. resume: same verb + args, no stored consent, raised total cap, carry and note handed over.
printf '%s\0' "-m" "glm" "fix the parser" > "$OSRC_JOBS/coop/cashcap.argv"; printf 'or\n' > "$OSRC_JOBS/coop/cashcap.provider"
cat > "$T/self.sh" <<'EOF'
#!/usr/bin/env bash
[ "$PWD" -ef "$HOME/work" ] || exit 1
: > "$OSRC_JOBS/$OSRC_CAP_PARENT/.resume.claim/armed"
printf '%s|' "$@" > "$RESUME_OUT"; printf '\n%s %s %s\n' "$OSRC_CASH_CAP" "$OSRC_CASHCAP_CARRY" "$OSRC_CASHCAP_RESUME_FROM" >> "$RESUME_OUT"
EOF
chmod +x "$T/self.sh"
( osrc_cashcap_resume coop --cash-cap 1 ) >/dev/null 2>"$T/r1.err" && bad "resume below spent accepted" || { grep -q 'does not cover' "$T/r1.err" && ok "resume refuses a cap that does not cover what is spent" || bad "r1: $(cat "$T/r1.err")"; }
( osrc_cashcap_resume coop ) >/dev/null 2>"$T/r0.err" && bad "resume without a cap accepted" || { grep -q 'anything above that sends the next step' "$T/r0.err" && ok "resume without a cap states the least raise" || bad "r0: $(cat "$T/r0.err")"; }
RESUME_OUT="$T/resume.out" OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume coop --cash-cap 5 >/dev/null 2>&1
if [ "$(head -1 "$T/resume.out")" = '--provider|or|bg|explore|-m|glm|fix the parser|' ] && [ "$(tail -1 "$T/resume.out")" = "5 $(cc coop .spent_at_park) coop" ]; then ok "resume relaunches bg with the same verb/args, no stored consent, cap+carry+source in env"; else bad "resume: $(cat "$T/resume.out")"; fi
# A parked leg resumes once (torture H3), so the --spend-ok passthrough is checked on a second parked copy.
cp -R "$OSRC_JOBS/coop" "$OSRC_JOBS/coop2"; rm -rf "$OSRC_JOBS/coop2/.resume.claim"; jq '.resumed=false' "$OSRC_JOBS/coop/cashcap.json" > "$OSRC_JOBS/coop2/cashcap.json"
RESUME_OUT="$T/resume2.out" OSRC_CASHCAP_SELF="$T/self.sh" osrc_cashcap_resume coop2 --cash-cap 5 --spend-ok >/dev/null 2>&1
grep -q '^--provider|or|bg|explore|--spend-ok|-m|' "$T/resume2.out" && ok "--spend-ok on the resume command is passed through fresh" || bad "resume2: $(cat "$T/resume2.out")"
( osrc_cashcap_resume coop --cash-cap 5 ) >/dev/null 2>&1 && bad "parked job resumed twice" || ok "a parked job resumes once"
( osrc_cashcap_resume nocap --cash-cap 5 ) >/dev/null 2>&1 && bad "resumed a job that never parked" || ok "only cash-cap parks resume"

# 11. prompt: capped child gets the CASH CAP block; a resumed leg also gets the parked note.
job leg2 or
printf '{"cap":5,"applied":true,"carry":2,"lane":"or","resumed_from":"coop"}\n' > "$OSRC_JOBS/leg2/cashcap.json"
p="$(OSRC_JOB_DIR="$OSRC_JOBS/leg2" wrap_prompt mid "do the thing")"
if grep -q "$OSRC_JOBS/leg2/WRAPUP_NOW" <<<"$p" && grep -q 'Left: file' <<<"$p" && grep -q 'do the thing' <<<"$p"; then ok "capped job prompt carries the wrap-up rule and the parked leg's note"; else bad "prompt: $p"; fi
p0="$(OSRC_JOB_DIR="$OSRC_JOBS/nocap" wrap_prompt mid "do the thing")"; p1="$(unset OSRC_JOB_DIR; wrap_prompt mid "do the thing")"
[ "$p0" = "$p1" ] && ! grep -q 'CASH CAP' <<<"$p0" && ok "uncapped prompt unchanged" || bad "uncapped prompt changed"
pr="$(OSRC_JOB_DIR="$OSRC_JOBS/leg2" wrap_prompt raw "do the thing")"
grep -q 'WRAPUP_NOW' <<<"$pr" && ok "raw tier prompt carries the block too" || bad "raw prompt"

# 12. supervise names a park as a cash-cap limit, NEXT shows the note.
SV_K=""; SV_D=""; _sv_observe coop "$(date +%s)" >/dev/null 2>&1
if [ "$SV_K" = limit ] && grep -q 'parked at its cash cap' <<<"$SV_D" && grep -q 'result coop.*resume coop' <<<"$(_sv_next limit coop)"; then ok "supervise reports the park as a cash-cap limit with result+resume NEXT"; else bad "supervise K=$SV_K D=$SV_D"; fi

printf 'passed=%s failed=%s\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
