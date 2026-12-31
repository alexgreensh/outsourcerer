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
record_outcome completed_unverified "" "" "$J" cx m1 code 123
_verdict_job "$J" 1 h1 "$TMP/real" 1; _verdict_job "$J" 1 h1 "$TMP/real" 1
eq "polling the same check twice writes one row" "$(rows)" "failed|test_failure|cx|m1|code"
_verdict_job "$J" 0 h2 "" 0; eq "someone else's later commit is not this worker's pass" "$(rows | wc -l | tr -d ' ')" 1
_verdict_job "$J" 0 h1 "" 0; eq "same commit, check now passes" "$(rows | tail -1)" "passed||cx|m1|code"
J2=20261228-000002-aaaaaaaaaaaa; mkdir -p "$OSRC_JOBS/$J2"; record_outcome completed_unverified "" "" "$J2" cx m1 code 123
_verdict_job "$J2" 0 h1 "" 1; eq "a pass the gate refused is not a pass" "$(rows | wc -l | tr -d ' ')" 2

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
