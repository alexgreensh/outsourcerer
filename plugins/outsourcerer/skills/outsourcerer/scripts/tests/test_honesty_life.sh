#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_honesty_life.sh -- the honesty guard wired into a lane's life (lib/honesty_life.sh):
#   1. brief: every worker brief from _task_brief carries the honesty block (ship: no weakening,
#      HONESTY H0x answer line; both: "Not verified" list)
#   2. READY: proof run records honesty findings (default observe, ok), a per-ID enforce in the base
#      guards.conf fails the proof, the review queue item carries the findings, the review note names each
#   3. mid-run: supervise's per-target observe runs the guard when the lane's tip moves past its pinned
#      base and appends ONE `honesty` event per new finding key; same head or an old key = no new event;
#      no pinned base or `honesty = off` = nothing; a real `supervise <id>` wakes with the EVENT line
# Local git repos only, no network, no model, no tmux.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-honlife.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
TMP="$(cd "$TMP" && pwd -P)"; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

export OSRC_HOME="$TMP/state" HOME="$TMP/home" GIT_CEILING_DIRECTORIES="$TMP" CLAUDE_CODE_SESSION_ID="sess-honlife"
export OSRC_SELF=osrc OSRC_PROOF_NO_SEND=1 OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset OSRC_LANE OSRC_GUARDS_BASE
mkdir -p "$OSRC_HOME" "$HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
for fn in _osrc_honesty_brief _osrc_honesty_midrun _osrc_honesty_findings _task_brief cmd_proof _osrc_review_enqueue _sv_observe_emit; do
  type -t "$fn" >/dev/null || { echo "FAIL: $fn not loaded"; exit 1; }
done
ok "lib/honesty_life.sh loads with the engine"
P() { ( cmd_proof "$@" ); }
O() { env -u OSRC_SOURCED bash "$SRC" "$@"; }   # the CLI itself (OSRC_SOURCED would make it a no-op)

# A repo whose lane adds a pytest skip (H03) to a test that main already has.
mkrepo() { # <dir>
  mkdir -p "$1/tests" && ( cd "$1" && git init -q -b main \
    && printf 'def test_fetch():\n    assert 1 == 1\n' > tests/test_api.py && git add -A && git commit -q -m base \
    && git checkout -q -b lane )
}
skip_commit() { ( cd "$1" && printf 'import pytest\n\n\n@pytest.mark.skip(reason="flaky")\ndef test_fetch():\n    assert 1 == 1\n' > tests/test_api.py \
  && git commit -qam "${2:-skip it}" ); }

echo "=== 1. the worker brief carries the honesty block ==="
R0="$TMP/plan-repo"; mkdir -p "$R0" && ( cd "$R0" && git init -q -b main && echo a > a && git add -A && git commit -q -m i )
( cd "$R0" && O plan new hon --goal 'g' >/dev/null 2>&1 \
  && O task add 'build it' --shape ship --prompt 'do x' --check 'true' >/dev/null 2>&1 \
  && O task add 'look around' --prompt 'map y' >/dev/null 2>&1 )
bs="$(cat "$(_task_brief hon t1)" 2>/dev/null)"; bc="$(cat "$(_task_brief hon t2)" 2>/dev/null)"
grep -q '^## Honesty' <<<"$bs" && grep -q 'never the check weaker' <<<"$bs" && grep -q 'HONESTY H0x <file>: <reason>' <<<"$bs" \
  && grep -q '"Not verified" list' <<<"$bs" && ok "ship brief: no weakening, HONESTY answer line, Not verified list" || bad "ship brief: $bs"
grep -q '^## Honesty' <<<"$bc" && grep -q '"Not verified" list' <<<"$bc" && ! grep -q 'HONESTY H0x' <<<"$bc" \
  && ok "scout brief: Not verified list, no commit-body rule (it changes nothing)" || bad "scout brief: $bc"
n="$(grep -c '' <<<"$(_osrc_honesty_brief ship)")"
[ "$n" -le 6 ] && ok "the block stays short ($n lines)" || bad "block is $n lines"

echo "=== 2. READY: proof records findings, per-ID modes decide, the review queue carries them ==="
R="$TMP/r1"; mkrepo "$R"; skip_commit "$R"; H="$(git -C "$R" rev-parse HEAD)"
P base lane1 --dir "$R" main >/dev/null 2>&1
P run --lane lane1 --dir "$R" --cmd 'echo "1 passed, 0 failed"' >/dev/null 2>&1; rc=$?
PF="$OSRC_HOME/proof/lane1/proof.json"
[ "$rc" = 0 ] && [ "$(jq -r '.ok, .reviewer_required, ([.guards.failed[] | select(.guard=="honesty") | .findings[] | .id + "|" + .mode] | join(","))' "$PF" | tr '\n' ' ')" = "true true H03|observe " ] \
  && ok "default observe: proof passes, H03 recorded in proof.json, reviewer required" || bad "observe proof rc=$rc $(jq -c '{ok,reviewer_required,guards}' "$PF")"
grep -q 'honesty: 1 honesty finding' <<<"$(jq -r .stamp "$PF")" && ok "the stamp names the honesty reason" || bad "stamp: $(jq -r .stamp "$PF")"
note="$(osrc_proof_review_note lane1 "$H")"
grep -q "^honesty H03 tests/test_api.py:4 .*(H03-[0-9a-f]\{8\}, observe); unanswered$" <<<"$note" && ok "review note lists the finding with key, mode and answered state" || bad "note: $note"
_OSRC_RV_BRANCH=lane _OSRC_RV_URL="$R" _osrc_review_enqueue lane1 "$H" >/dev/null 2>&1
IT="$OSRC_HOME/review/items/lane1-${H:0:7}.json"
[ "$(jq -r '[.honesty[] | .id + " " + .file] | join(",")' "$IT" 2>/dev/null)" = "H03 tests/test_api.py" ] \
  && ok "the review queue item carries the honesty findings" || bad "item: $(cat "$IT" 2>/dev/null)"
_osrc_review_write_brief "lane1-${H:0:7}" >/dev/null 2>&1
grep -q "Reviewer must check: honesty H03 tests/test_api.py:4" "$OSRC_HOME/review/lane1-${H:0:7}.md" 2>/dev/null \
  && ok "the reviewer's brief names the finding" || bad "review brief: $(head -12 "$OSRC_HOME/review/lane1-${H:0:7}.md" 2>/dev/null)"

R2="$TMP/r2"; mkrepo "$R2"
( cd "$R2" && git checkout -q main && mkdir -p .outsourcerer && printf 'honesty.H03 = enforce\n' > .outsourcerer/guards.conf \
  && git add -A && git commit -q -m conf && git checkout -q lane && git merge -q main )
skip_commit "$R2"
P base lane2 --dir "$R2" main >/dev/null 2>&1
P run --lane lane2 --dir "$R2" --cmd 'echo "1 passed, 0 failed"' >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && [ "$(jq -r '.ok, .guards.passed' "$OSRC_HOME/proof/lane2/proof.json" | tr '\n' ' ')" = "false false " ] \
  && ok "honesty.H03 = enforce in the base guards.conf fails the proof" || bad "enforce rc=$rc $(jq -c '{ok,why}' "$OSRC_HOME/proof/lane2/proof.json")"
( cd "$R2" && git commit -q --allow-empty -m "done" -m "HONESTY H03 tests/test_api.py: the endpoint is flaky upstream, ticket filed" )
P run --lane lane2 --dir "$R2" --cmd 'echo "1 passed, 0 failed"' >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && grep -q "lane answered: the endpoint is flaky" <<<"$(osrc_proof_review_note lane2)" \
  && ok "an answered finding passes enforce and the note carries the lane's reason" || bad "answered rc=$rc $(osrc_proof_review_note lane2)"

echo "=== 3. mid-run: one honesty EVENT per new finding key ==="
EV="$OSRC_HOME/lanes/events.jsonl"
hrows() { jq -r --arg t "$1" 'select(.kind == "honesty" and .target == $t) | .detail' "$EV" 2>/dev/null; }
R3="$TMP/r3"; mkrepo "$R3"
mkdir -p "$OSRC_HOME/done"; jq -n --arg c "$R3" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/mid1.json"
P base mid1 --dir "$R3" main >/dev/null 2>&1
_osrc_honesty_midrun mid1 1000 test
[ -z "$(hrows mid1)" ] && ok "no commit past the base yet: no event" || bad "early: $(hrows mid1)"
skip_commit "$R3"
_sv_observe_emit mid1 1001 test >/dev/null 2>&1
rows="$(hrows mid1)"
[ "$(grep -c . <<<"$rows")" = 1 ] && grep -q "^mid-run at [0-9a-f]\{7\}: H03 tests/test_api.py:4 skip" <<<"$rows" \
  && ok "first new commit: supervise's observe appends one honesty event naming the finding" || bad "rows: $rows"
[ "$(jq -r 'select(.kind=="honesty") | .next' "$EV" | head -1 | grep -c 'guards run --mode observe --base [0-9a-f]\{40\} --lane mid1')" = 1 ] \
  && [ "$(jq -r 'select(.kind=="honesty") | .id' "$EV" | head -1 | grep -c '^honesty-mid1-H03-[0-9a-f]\{8\}$')" = 1 ] \
  && ok "the event's NEXT shows the full findings; its row id is the finding key (delivery dedupe)" || bad "row: $(grep honesty "$EV" | head -1)"
_osrc_honesty_midrun mid1 1002 test
[ "$(hrows mid1 | grep -c .)" = 1 ] && ok "same head again: no new event" || bad "repeat: $(hrows mid1)"
( cd "$R3" && echo x > notes.txt && git add -A && git commit -q -m more )
_osrc_honesty_midrun mid1 1003 test
[ "$(hrows mid1 | grep -c .)" = 1 ] && ok "a new commit with only the old finding: deduped by key, no new event" || bad "dedupe: $(hrows mid1)"
( cd "$R3" && printf '#!/bin/sh\nmake test || true\n' > check.sh && mkdir -p scripts && printf 'pytest -q || true\n' > scripts/check_all.sh && git add -A && git commit -q -m bypass )
_osrc_honesty_midrun mid1 1004 test
rows="$(hrows mid1)"
[ "$(grep -c . <<<"$rows")" -ge 2 ] && [ "$(grep -c ': H03 ' <<<"$rows")" = 1 ] && grep -q ': H06 ' <<<"$rows" \
  && ok "a new finding (H06 || true on a check) adds its own event, H03 is not repeated" || bad "new key: $rows"

R4="$TMP/r4"; mkrepo "$R4"; skip_commit "$R4"
jq -n --arg c "$R4" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/mid2.json"
_osrc_honesty_midrun mid2 1005 test
[ -z "$(hrows mid2)" ] && ok "no pinned base: can't tell, no event" || bad "nobase: $(hrows mid2)"
R5="$TMP/r5"; mkrepo "$R5"
( cd "$R5" && git checkout -q main && mkdir -p .outsourcerer && printf 'honesty = off\n' > .outsourcerer/guards.conf \
  && git add -A && git commit -q -m conf && git checkout -q lane && git merge -q main )
skip_commit "$R5"; jq -n --arg c "$R5" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/mid3.json"
P base mid3 --dir "$R5" main >/dev/null 2>&1
_osrc_honesty_midrun mid3 1006 test
[ -z "$(hrows mid3)" ] && ok "honesty = off in the base guards.conf: no event" || bad "off: $(hrows mid3)"

R6="$TMP/r6"; mkrepo "$R6"; jq -n --arg c "$R6" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/mid4.json"
P base mid4 --dir "$R6" main >/dev/null 2>&1; skip_commit "$R6"
out="$(cd "$TMP" && OSRC_SUPERVISE_SETTLE=0 OSRC_SUPERVISE_MAX_SECS=30 O supervise mid4 2>/dev/null)"
grep -q "^EVENT honesty mid4 [0-9]* mid-run at [0-9a-f]\{7\}: H03 tests/test_api.py:4" <<<"$out" && grep -q "^NEXT cd .* guards run --mode observe" <<<"$out" \
  && ok "a real 'supervise mid4' wakes the orchestrator with the honesty EVENT/NEXT pair" || bad "supervise: $out"

echo
echo "test_honesty_life: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
