#!/usr/bin/env bash
# test_verdict.sh — a check's result becomes learning (lib/verdict.sh): the exit-code map, loops,
# task checks, the history fold, and advise acting on it. Offline; the delegate is a mock.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
TMP="$(mktemp -d)"; export HOME="$TMP" OSRC_HOME="$TMP/home"; mkdir -p "$OSRC_HOME"
trap 'rm -rf "$TMP"' EXIT
unset OPENROUTER_API_KEY OSRC_RUN_ID OSRC_LOOP_RUN_ID OSRC_TASK_CLASS OSRC_REPO_KEY OSRC_STREAM
. "$SRC" >/dev/null 2>&1; set +e
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2', want '$3'"; }
rows() { cat "$OSRC_HOME"/outcomes-*.jsonl 2>/dev/null | jq -r 'select(.outcome!="completed_unverified") | "\(.outcome)|\(.reason//"")|\(.lane)|\(.model)|\(.task_class)"'; }
wipe() { rm -f "$OSRC_HOME"/outcomes-*.jsonl "$OSRC_LEDGER"; }

# === exit codes: only a check that ran and said no is a failure ===
vo() { _verdict_outcome "$@" | tr '\t' '|'; }
printf 'sh: jest: command not found\nmake: *** [test] Error 127\n' > "$TMP/hid"; printf '1 failing: expected 2\n' > "$TMP/real"
eq "rc 0 passes" "$(vo 0)" "passed|"; eq "rc 1 fails" "$(vo 1 "$TMP/real")" "failed|test_failure"
eq "rc 124 is a timeout" "$(vo 124)" "blocked|timeout"; eq "rc 137 is a kill" "$(vo 137)" "blocked|external_kill"
for c in 125 126 127; do eq "rc $c is not the worker's fault" "$(vo $c)" "blocked|missing_tool"; done
eq "a missing command behind make" "$(vo 2 "$TMP/hid")" "blocked|missing_tool"
awk 'BEGIN { print "PASS: command not found"; for(i=1;i<40;i++) print "ok"; print "FAIL: expected 2" }' > "$TMP/long"
eq "ignore diagnostics before the final 40 lines" "$(vo 1 "$TMP/long")" "failed|test_failure"
_verdict_outcome "" >/dev/null && bad "no check ran, yet a verdict" || ok "no check, no verdict"

# === loops: the row names the model that ran, not the one asked for ===
cat > "$TMP/mock.sh" <<MOCK
#!/usr/bin/env bash
[ -n "\${MOCK_SILENT:-}" ] && exit 1
printf '%s\n' "{\"run_id\":\"\$OSRC_LOOP_RUN_ID\",\"verb\":\"fallback\",\"model\":\"a->b\"}" >> "$OSRC_LEDGER"
printf '%s\n' "{\"run_id\":\"\$OSRC_LOOP_RUN_ID\",\"verb\":\"edit\",\"lane\":\"cx\",\"model\":\"really-ran\"}" >> "$OSRC_LEDGER"
echo x >> "$TMP/tries"
MOCK
chmod +x "$TMP/mock.sh"; SCRIPT_PATH="$TMP/mock.sh"; cd "$TMP"
T="fix a bug in the api endpoint and add unit test"
( cmd_loop verify --check "echo try \$(wc -l < '$TMP/tries'); [ \$(wc -l < '$TMP/tries') -ge 2 ]" --max 3 "$T" ) >/dev/null 2>&1
eq "loop verify: one failed row, then one passed row" "$(rows | paste -sd ' ' -)" "failed|test_failure|cx|really-ran|code passed||cx|really-ran|code"
wipe; ( cmd_loop verify --check "exit 127" --max 1 "$T" ) >/dev/null 2>&1
eq "loop verify: a missing check command is not a failure" "$(rows)" "blocked|missing_tool|cx|really-ran|code"
wipe; ( export MOCK_SILENT=1; cmd_loop verify --check "false" --max 1 "$T" ) >/dev/null 2>&1
eq "loop verify: nobody known to have run, no row" "$(rows)" ""
wipe; ( cmd_loop_escalate --ladder "haiku,opus" --check true --max 2 "$T" ) >/dev/null 2>&1
eq "loop escalate records its verdict" "$(rows)" "passed||cx|really-ran|code"

# === finished jobs ===
wipe; J=20261228-000001-aaaaaaaaaaaa; JD="$OSRC_JOBS/$J"; mkdir -p "$JD"
_verdict_job "$J" 0 h1 "" 0; eq "no ending row yet: nothing guessed" "$(rows)$(ls "$JD")" ""
echo '{"head_sha":"h1"}' > "$JD/worktree.json"
record_outcome completed_unverified "" "" "$J" cx m1 code 123
_verdict_job "$J" 1 h1 "$TMP/real" 1; _verdict_job "$J" 1 h1 "$TMP/real" 1
eq "polling the same check twice writes one row" "$(rows)" "failed|test_failure|cx|m1|code"
_verdict_job "$J" 0 h2 "" 0; eq "someone else's later commit is not this worker's pass" "$(rows | wc -l | tr -d ' ')" 1
_verdict_job "$J" 0 h1 "" 0; eq "same commit, check now passes" "$(rows | tail -1)" "passed||cx|m1|code"
J2=20261228-000002-aaaaaaaaaaaa; mkdir -p "$OSRC_JOBS/$J2"; record_outcome completed_unverified "" "" "$J2" cx m1 code 123
echo '{"head_sha":"h1"}' > "$OSRC_JOBS/$J2/worktree.json"
_verdict_job "$J2" 0 h1 "" 1; eq "a pass the gate refused is not a pass" "$(rows | wc -l | tr -d ' ')" 2

J3=20261228-000003-aaaaaaaaaaaa; mkdir -p "$OSRC_JOBS/$J3"
D3="$OSRC_JOBS/$J3"
echo '{"head_sha":"h3"}' > "$D3/worktree.json"
printf '{"run_id":"%s","verb":"edit","lane":"cc","model":"old","task_class":"fix","repo_key":"321"}\n' "$J3" > "$OSRC_LEDGER"
_verdict_job "$J3" 1 h3 "$TMP/real" 1
eq "ledger alone cannot grade a job" "$(cat "$D3/.verdict-pending" 2>/dev/null)" "failed h3 test_failure"
record_outcome completed_unverified "" "" "$J3" cx actual fix 234
_verdict_job "$J3" 0 unrelated "" 0
eq "first check with known worker rejects unrelated head" "$(rows | wc -l | tr -d ' ')" 2
_verdict_job "$J3" flush
eq "pending failure uses ending row repo" "$(_verdict_rows "$J3" | jq -r 'select(.outcome=="failed")|.repo_key')" 234

fixture_job() {
  jid="job-$1"; dir="$OSRC_JOBS/$jid"; mkdir -p "$dir"
}
ending() { record_outcome completed_unverified "" "" "$jid" cx actual fix 234; }
grades() { _verdict_rows "$jid" | jq -r 'select(.outcome!="completed_unverified")|.outcome'; }
fixture_job outsider
_verdict_job "$jid" 0 outsider "" 0
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
ending; _verdict_job "$jid" flush
eq "flush checks the receipt that arrived after the check" "$(grades)" ""
_verdict_job "$jid" 1 worker "" 1
eq "real check replaces unrelated pending head" "$(grades)" failed

fixture_job newer
_verdict_job "$jid" 0 worker "" 0
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
echo 'worker harness' > "$dir/harness-commit"
_verdict_job "$jid" 1 harness "" 1
ending; _verdict_job "$jid" flush
eq "new harness check replaces earlier pending pass" "$(grades)" failed

fixture_job missing
ending; _verdict_job "$jid" 0 worker "" 0
eq "no credit without a receipt" "$(grades)" ""
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
_verdict_job "$jid" flush
eq "receipt permits a later flush" "$(grades)" passed

fixture_job partial
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
: > "$dir/verdict"; : > "$dir/.verdict-pending"
ending; _verdict_job "$jid" 0 worker "" 0
eq "empty markers do not wedge a recheck" "$(grades)" passed
: > "$dir/verdict"
_verdict_job "$jid" 0 worker "" 0
eq "lost verdict marker cannot duplicate a committed result" "$(grades)" passed

fixture_job rollover
ending; echo '{"head_sha":"worker"}' > "$dir/worktree.json"
(
  current="$(_outcomes_current)"
  _outcomes_current() {
    if [ -f "$dir/next" ]; then echo "$OSRC_HOME/outcomes-209912.jsonl"
    else touch "$dir/next"; echo "$current"; fi
  }
  _verdict_job "$jid" 0 worker "" 0
  _verdict_job "$jid" 0 worker "" 0
) 2>"$dir/errors"
eq "month rollover writes once and stays quiet" "$(grades)$(cat "$dir/errors")" passed

fixture_job legacy
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
( _outcomes_current() { echo "$OSRC_HOME/outcomes.jsonl"; }; ending )
LC_ALL=C _verdict_job "$jid" 0 worker "" 0
LC_ALL=C _verdict_job "$jid" flush
eq "legacy ending row gets one durable verdict" "$(grades) $(cat "$dir/verdict" 2>/dev/null)" "passed passed worker"

for sig in INT TERM; do
  fixture_job "signal-$sig"
  echo 'passed worker' > "$dir/.verdict-pending"
  (
    # Interrupt the flush at its pending read while the driver stays alive.
    read() {
      if [ "$*" = "-r oc head reason" ]; then
        python3 -I -c 'import os,signal,sys; os.kill(os.getppid(),getattr(signal,"SIG"+sys.argv[1]))' "$sig"
      fi
      builtin read "$@"
    }
    _verdict_job "$jid" flush
  )
  rc=$?
  expected=130; [ "$sig" = INT ] || expected=143
  if [ "$rc" = "$expected" ] && [ ! -d "$dir/.verdict.lock" ]; then ok "$sig releases verdict lock"
  else bad "$sig cleanup (rc=$rc)"; fi
done

fixture_job incomplete
echo '{"head_sha":"worker"}' > "$dir/worktree.json"
record_outcome completed_unverified "" "" "$jid" cx actual "" 234
_verdict_job "$jid" 1 worker "" 1
eq "incomplete ending row cannot teach" "$(grades)" ""
eq "missing check log cannot blame worker" "$(vo 1 "$TMP/no-log")" "blocked|missing_tool"

# === the fold ===
fold() { _history_fold code 123 "$OSRC_HOME"/outcomes-*.jsonl | sort; }
eq "a flaky run counts once, by its newest verdict" "$(fold)" "H|cx|1.05|1.00|1.00|global|0"
wipe; for i in 1 2 3 4 5 6; do record_outcome passed "" "" "g$i" cx good code 123; record_outcome failed test_failure "" "b$i" cx poor code 123; done
echo '{"broken' >> "$(_outcomes_current)"; record_outcome blocked provider_error "" p1 gm x code 123
eq "good and poor models on one lane are told apart" "$(fold | cut -d'|' -f1-4 | LC_ALL=C sort | paste -sd ' ' -)" "HM|cx|good|1.18 HM|cx|poor|0.80 H|cx|0.83|12.00 H|gm|1.00|0.00"
eq "provider failures count without any graded run" "$(fold | grep '^H|gm')" "H|gm|1.00|0.00|0.00|none|1"
eq "explanation prefers the model's own history" "$(_history_pick "$(fold)" cx good@high)" "1.18|6.00|6.00|repo (this model)"
eq "explanation falls back to the lane, scope intact" "$(_history_pick "$(fold)" cx other)" "0.83|12.00|6.00|repo"

# === the scorer: a model's own record beats its lane's average ===
sc() { printf '%s\n' 'P|g|good@high|cx|mid' 'P|p|poor|cx|mid' 'P|n|new|cx|mid' 'H|cx|0.90|9|5|repo|0' 'HM|cx|good|1.20|6|6|repo' 'HM|cx|poor|0.80|6|0|repo' \
  | awk -F'|' -v OFS='|' -v thr=0 "$_OSRC_VW_AWK$_OSRC_SCORE_AWK" | awk -F'|' '$1=="R"{printf "%s=%.0f ",$2,$6}'; }
eq "same lane, same tier: good up, poor down, unknown gets the lane's" "$(sc)" "g=48 p=32 n=36 "

# === advise acts on it, and a denied model stays denied ===
export OSRC_BENCH_JSON="$TMP/none.json" OSRC_MODELS_JSON="$TMP/none2.json" OSRC_ADVISE_CONSERVE=0 OSRC_LANE_LIMIT_GATE=0
wipe; r="$(cmd_advise --json "$T" 2>/dev/null | jq -r '.recommendation|[.alias,.lane,.model]|@tsv')"
IFS=$'\t' read -r al ln id <<<"$r"
for i in 1 2 3 4 5 6 7 8; do record_outcome passed "" "" "a$i" "$ln" "${id%@*}" code 123; done
j="$(cmd_advise --json "$T" 2>/dev/null)"
eq "advise reports what $al earned on $ln" "$(jq -r '[.recommendation.alias,.history.multiplier,.history.scope]|join(" ")' <<<"$j")" "$al 1.20 global (this model)"
j="$(OSRC_MODEL_DENYLIST="$id" cmd_advise --json "$T" 2>/dev/null)"; got="$(jq -r '.recommendation.model // empty' <<<"$j")"
[ -n "$id" ] && [ -n "$got" ] && [ "$got" != "$id" ] && ok "a denied model stays denied once history exists" || bad "history un-denied '$id' (got '$got')"
echo "== $pass passed, $fail failed"; [ "$fail" = 0 ]
