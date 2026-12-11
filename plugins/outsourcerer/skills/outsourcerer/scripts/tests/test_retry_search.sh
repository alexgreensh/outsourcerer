#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_retry_search.sh -- retries that search, not repeat (lib/attempts.sh).
#   1. the archive helpers: check-count parsing, best attempt (most passing, ties to latest), the
#      "Tried already" section, idempotent recording.
#   2. factory task retry: a failed attempt is archived, the next brief lists every approach tried,
#      and the next worktree branches from the best earlier attempt's commit (not the base); a moved
#      base falls back to the base; a manual `task retry` archives too.
#   3. loop verify --worktree, end to end with a fake delegate: every attempt is archived, the prompt
#      carries "Tried already", and an attempt that goes backwards is undone before the next one.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP: git not installed"; exit 0; }

TMP="$(mktemp -d "${TMPDIR%/}/test-retry-search.XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
export GIT_CEILING_DIRECTORIES="$(dirname "$TMP")"
HOME="$TMP/home"; export HOME; mkdir -p "$HOME"
trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME"
mkdir -p "$OSRC_HOME/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
export OSRC_FLEET_SUPERVISION=0 OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

LIB="$TMP/lib.sh"
cat > "$LIB" <<EOF
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
_task_bg_launch() {
  local wd="\$1"; shift
  local id="20261211-120000-\$(printf '%06d' \$RANDOM)\${RANDOM}"
  mkdir -p "\$OSRC_JOBS/\$id"; echo running > "\$OSRC_JOBS/\$id/status"
  printf '%s|%s\n' "\$id" "\${OSRC_WORKTREE_BASE:-}" >> "$TMP/launches"
  echo "\$id"
}
EOF
L() { bash -c ". \"$LIB\"; $1"; }
O() { bash "$SRC" "$@"; }
check "the attempt archive library loads with the script" "L 'type _att_best >/dev/null && type _att_loop_restore >/dev/null'"

# ------------------------------------------------------------------ 1. helpers
printf '===== 3 failed, 12 passed in 0.4s =====\n' > "$TMP/py.out"
printf 'Tests:       1 failed, 5 passed, 6 total\n' > "$TMP/jest.out"
printf 'ok 1 - a\nnot ok 2 - b\nok 3 - c\n' > "$TMP/tap.out"
printf 'just some noise\n' > "$TMP/none.out"
check "check counts: pytest summary"    "[ \"\$(L '_att_counts $TMP/py.out')\" = '12 3' ]"
check "check counts: jest summary"      "[ \"\$(L '_att_counts $TMP/jest.out')\" = '5 1' ]"
check "check counts: TAP lines"         "[ \"\$(L '_att_counts $TMP/tap.out')\" = '2 1' ]"
check "check counts: no counts is 0 0"  "[ \"\$(L '_att_counts $TMP/none.out')\" = '0 0' ]"
A="$TMP/a.tsv"
L "_att_add $A 1 r1 h1 1 4 2 'd1' 'approach one' 'boom'; _att_add $A 2 r2 h2 1 6 0 'd2' 'approach two' ''
   _att_add $A 3 r3 '' '' 0 0 '' 'never ran' 'launch failed'; _att_add $A 4 r4 h4 1 6 1 'd4' 'approach four' 'x'
   _att_add $A 9 r2 hX 0 99 0 '' 'dup' ''"
check "recording the same job twice keeps one line"  "[ \"\$(L '_att_count $A')\" = 4 ]"
check "best = most passing, ties go to the latest, attempts without a commit never win" \
  "[ \"\$(L '_att_best $A' | tr '\t' '|')\" = '4|h4|6' ]"
tried="$(L "_att_tried $A 4")"
check "Tried already lists every attempt's approach and check result" \
  "grep -q '^## Tried already' <<<\"\$tried\" && grep -q 'Attempt 1: approach one. Check: check exit 1, 4 passed, 2 failed. Failure: boom. Change: d1.' <<<\"\$tried\" \
   && grep -q 'Attempt 3: never ran. Check: check did not run.' <<<\"\$tried\" && grep -q 'Attempt 4 (your starting point)' <<<\"\$tried\""
check "Tried already asks for a different approach" "grep -q 'Do NOT resubmit' <<<\"\$tried\""
check "no archive, no section" "[ -z \"\$(L '_att_tried $TMP/missing.tsv')\" ]"

# ------------------------------------------------------------------ 2. factory task retry
REPO="$TMP/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q -b main 2>/dev/null || { git -C "$REPO" init -q; git -C "$REPO" checkout -q -b main; }
echo hi > "$REPO/a.txt"; git -C "$REPO" add a.txt; git -C "$REPO" commit -q -m init
BASE="$(git -C "$REPO" rev-parse HEAD)"
( cd "$REPO" && O plan new alpha --goal 'fix the parser' >/dev/null 2>&1 )
O task add 'fix parser' --plan alpha --shape ship --check 'sh check.sh' --retries 5 >/dev/null 2>&1
TJ="$OSRC_HOME/plans/alpha/tasks/t1.json"; TD="$OSRC_HOME/plans/alpha/tasks/t1"
check "setup: the ship task exists" "[ -f \"$TJ\" ]"

# fake_attempt <n-passed> <approach> -> dispatch, commit work on the job branch, fail the check, retry.
fake_attempt() {
  local np="$1" ap="$2" jid start c
  jid="$(L '_task_dispatch alpha t1' 2>/dev/null | tail -n 1)"
  start="$(grep "^$jid|" "$TMP/launches" | cut -d'|' -f2)"
  git -C "$REPO" branch -q "outsourcerer/$jid" "$start"
  git -C "$REPO" worktree add -q "$TMP/wt-$jid" "outsourcerer/$jid" 2>/dev/null
  echo "$ap" > "$TMP/wt-$jid/work-$jid.txt"; git -C "$TMP/wt-$jid" add . && git -C "$TMP/wt-$jid" commit -q -m "$ap"
  c="$(git -C "$TMP/wt-$jid" rev-parse HEAD)"
  printf 'done\n' > "$OSRC_JOBS_DIR/$jid/status"; printf 'I tried: %s\n' "$ap" > "$OSRC_JOBS_DIR/$jid/last.txt"
  mkdir -p "$TD"; printf '%s passed, 1 failed\n' "$np" > "$TD/check.out"
  jq -cn --arg j "$jid" '{job:$j,check:{rc:1}}' > "$TD/evidence.json"
  L "_task_update alpha t1 '.state = \"verifying\" | .head_sha = \"$c\"'" >/dev/null 2>&1
  L "_ff_fail_or_retry alpha t1 'the done check said no: t1 not done: the check failed in the worktree (exit 1): sh check.sh'" >/dev/null 2>&1
  printf '%s %s %s\n' "$jid" "$start" "$c"
}
OSRC_JOBS_DIR="$OSRC_HOME/jobs"
read -r J1 S1 C1 <<<"$(fake_attempt 3 'rewrote the tokenizer')"
check "the first attempt starts from the base" "[ \"$S1\" = \"$BASE\" ]"
check "a retried attempt is archived with its job, commit, check counts, approach and change" \
  "[ \"\$(cut -f1-6 \"$TD/attempts.tsv\" | tr '\t' '|')\" = \"1|$J1|$C1|1|3|1\" ] && grep -q 'I tried: rewrote the tokenizer' \"$TD/attempts.tsv\" && grep -q '1 file changed' \"$TD/attempts.tsv\""
check "the retry is back in line" "[ \"\$(jq -r .state \"$TJ\")\" = todo ]"
read -r J2 S2 C2 <<<"$(fake_attempt 1 'patched the grammar table')"
check "the retry branches from the best earlier attempt's commit, not the base" "[ \"$S2\" = \"$C1\" ]"
b="$(cat "$TD/brief.md")"
check "the retry brief lists what was tried, marks the starting point, and says where it starts" \
  "grep -q '^## Tried already' <<<\"\$b\" && grep -q 'Attempt 1 (your starting point): I tried: rewrote the tokenizer. Check: check exit 1, 3 passed, 1 failed' <<<\"\$b\" \
   && grep -q 'Your worktree starts from attempt 1 (commit ${C1:0:12})' <<<\"\$b\" && grep -q '^## Earlier attempt' <<<\"\$b\""
read -r J3 S3 C3 <<<"$(fake_attempt 3 'third try')"
check "a worse attempt (1 passed) does not become the start: attempt 1 (3 passed) still is" "[ \"$S3\" = \"$C1\" ]"
b="$(cat "$TD/brief.md")"
check "the brief lists both earlier approaches" "grep -q 'Attempt 1 (your starting point)' <<<\"\$b\" && grep -q 'Attempt 2: I tried: patched the grammar table. Check: check exit 1, 1 passed' <<<\"\$b\""
jid4="$(L '_task_dispatch alpha t1' 2>/dev/null | tail -n 1)"
check "a tie (attempt 3 also 3 passed) goes to the latest" "[ \"\$(grep \"^$jid4|\" \"$TMP/launches\" | cut -d'|' -f2)\" = \"$C3\" ]"
# The base moves on (another task landed): an old attempt that lacks it is not a safe start.
echo more > "$REPO/b.txt"; git -C "$REPO" add b.txt; git -C "$REPO" commit -q -m 'base moved'
NEWBASE="$(git -C "$REPO" rev-parse HEAD)"
check "an attempt not built on the current base is skipped: start from the base" \
  "[ \"\$(L '_att_task_start alpha t1 $REPO $NEWBASE')\" = \"$NEWBASE\" ]"
# Manual retry of a task that failed for good archives its last attempt too.
O task add 'other' --plan alpha --shape ship --check 'true' >/dev/null 2>&1
L "_task_update alpha t2 '.state = \"failed\" | .job = \"JMANUAL\" | .result = \"failed after 1 attempt(s): the check failed\"'" >/dev/null 2>&1
mkdir -p "$OSRC_JOBS_DIR/JMANUAL"; echo 'swapped the regex engine' > "$OSRC_JOBS_DIR/JMANUAL/last.txt"
O task retry t2 --plan alpha >/dev/null 2>&1
check "task retry by hand archives the failed attempt" \
  "grep -q 'JMANUAL' \"$OSRC_HOME/plans/alpha/tasks/t2/attempts.tsv\" && grep -q 'swapped the regex engine' \"$OSRC_HOME/plans/alpha/tasks/t2/attempts.tsv\""

# ------------------------------------------------------------------ 3. loop verify --worktree
LR="$TMP/loop-repo"; mkdir -p "$LR"
git -C "$LR" init -q -b main 2>/dev/null || { git -C "$LR" init -q; git -C "$LR" checkout -q -b main; }
echo x > "$LR/seed"; git -C "$LR" add seed; git -C "$LR" commit -q -m init
# The check: one test per file t1..t3; prints pytest-style counts, passes when all three exist.
cat > "$TMP/check.sh" <<'EOF'
p=0; f=0; for n in 1 2 3; do if [ -f "t$n" ]; then p=$((p+1)); else f=$((f+1)); fi; done
echo "$f failed, $p passed"; [ "$f" = 0 ]
EOF
# The delegate: attempt 1 makes t1 t2 (2 passed), attempt 2 deletes t2 (1 passed: went backwards),
# attempt 3 adds t3 (with t1 t2 back only if the loop restored attempt 1's tree).
cat > "$TMP/delegate" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$TMP/dcount" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$TMP/dcount"
for a in "\$@"; do last="\$a"; done; printf '%s\n' "\$last" > "$TMP/prompt-\$n"
case "\$n" in
  1) touch t1 t2; echo "Added t1 and t2 as fixtures." ;;
  2) rm -f t2; echo "Removed t2, it looked redundant." ;;
  *) touch t3; echo "Added t3." ;;
esac
EOF
chmod +x "$TMP/delegate"
out="$(cd "$LR" && bash -c ". \"$LIB\"; SCRIPT_PATH=\"$TMP/delegate\"; _new_job_id() { printf 'loopA'; }; cmd_loop verify -m fake --max 4 --worktree --check 'sh $TMP/check.sh' 'make all three tests pass'" 2>"$TMP/loop.err")"
LD="$OSRC_HOME/loops/loopA"
check "the loop succeeds on attempt 3" "[ \"\$out\" = success ] && [ \"\$(cat \"$TMP/dcount\")\" = 3 ]"
check "every failed loop attempt is archived with counts and the worker's account" \
  "[ \"\$(cut -f1,5,6 \"$LD/attempts.tsv\" | tr '\t\n' '|;')\" = '1|2|1;2|1|2;' ] && grep -q 'Removed t2, it looked redundant.' \"$LD/attempts.tsv\""
check "a loop attempt that went backwards is undone: attempt 3 started from attempt 1's tree" \
  "grep -q 'starts from attempt 1' \"$TMP/loop.err\" && grep -q 'Your working tree was reset to attempt 1' \"$TMP/prompt-3\""
p3="$(cat "$TMP/prompt-3")"
check "the third prompt carries Tried already with both earlier approaches and the starting point" \
  "grep -q '^## Tried already' <<<\"\$p3\" && grep -q 'Attempt 1 (your starting point): Added t1 and t2 as fixtures.' <<<\"\$p3\" && grep -q 'Attempt 2: Removed t2' <<<\"\$p3\""
check "the feedback after the reset is the best attempt's check output" "grep -q '1 failed, 2 passed' <<<\"\$p3\""
p2="$(cat "$TMP/prompt-2")"
check "the second prompt has the check output and attempt 1 in Tried already, no reset" \
  "grep -q 'Acceptance check output:' <<<\"\$p2\" && grep -q 'Attempt 1: Added t1' <<<\"\$p2\" && ! grep -q 'reset to attempt' <<<\"\$p2\""
check "the first prompt is the bare task" "[ \"\$(cat \"$TMP/prompt-1\")\" = 'make all three tests pass' ]"
# A reset also rewrites the saved feedback, so `loop resume` hands over the best attempt's output.
RD="$TMP/rdir"; mkdir -p "$RD"; RW="$TMP/rwt"; mkdir -p "$RW"; git -C "$RW" init -q; echo s > "$RW/s"; git -C "$RW" add s; git -C "$RW" commit -q -m s
L "cd $RW; touch good; echo '0 failed, 9 passed' > $RD/check-1.out; _att_loop_record $RD 1 1 $RW
   rm good; echo '5 failed, 4 passed' > $RD/check-2.out; echo '5 failed, 4 passed' > $RD/feedback; _att_loop_record $RD 2 1 $RW
   _att_loop_restore $RD 2 $RW 'latest' > $RD/fb.out" 2>/dev/null
check "a reset restores the tree and rewrites the saved feedback to the best attempt's output" \
  "[ -f \"$RW/good\" ] && grep -q '9 passed' \"$RD/feedback\" && grep -q '9 passed' \"$RD/fb.out\" && [ \"\$(cat \"$RD/start\")\" = 1 ]"
check "snapshots leave no refs behind in the user's repo" "[ -z \"\$(git -C \"$LR\" for-each-ref refs/outsourcerer)\" ]"

echo "retry search: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
