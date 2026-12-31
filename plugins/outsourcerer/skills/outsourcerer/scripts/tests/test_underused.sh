#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_underused.sh -- serial orchestration is the bug: a one-lane launch of several independent
# deliverables gets the FAN OUT nudge with a runnable split file, and supervise raises
# EVENT underused (rate-capped, deduped) while ready plan work or a splittable lane waits under the cap.
# OFFLINE ONLY: real task store and plan files in a scratch OSRC_HOME; jobs are fake status files;
# cores/load/memory come through the cap seams; nothing launches.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/osrc-test-underused.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/state" HOME="$TMP/home" GIT_CEILING_DIRECTORIES="$TMP"; mkdir -p "$OSRC_HOME" "$HOME"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FACTORY_GATE=off OSRC_FACTORY_PROFILE=/nonexistent
unset OSRC_FACTORY_PARALLEL OSRC_FACTORY_PARALLEL_MAX CLAUDE_CODE_SESSION_ID OSRC_PLAN_OWNER
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
SCRIPT_PATH="$SRC"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
_osrc_fp_ncpu() { printf 8; }; _osrc_fp_load1() { printf 0; }; _osrc_fo_mem_mb() { printf 65536; }

# ------------------------------------------------------------------ 6. the launch nudge
BRIEF='Ship the release prep.

1. Fix the hub chart legend colours
2. Add a --json flag to `lane ls`
3. Write the 0.19 changelog entry
4. Then run the full suite on the result of the three above
   - nested detail stays with its parent
5. Rename the disk gate env var | keep the old one as an alias'
err="$( _wake_on_finish_hint job-a1 --model x "$BRIEF" 2>&1 >/dev/null )"
f="$OSRC_HOME/splits/job-a1.tasks"
grep -q '^>>>   FAN OUT: this one lane got 4 independent deliverables (of 5 listed); run them side by side instead: .* plan start split-job-a1 '"$f"'$' <<<"$err" \
  && ok "a brief with 4 independent deliverables gets one FAN OUT line with the exact plan start command" || bad "nudge: $err"
grep -q '^d4 | Then run the full suite on the result of the three above | after=d3$' "$f" && grep -q '^d5 | Rename the disk gate env var / keep the old one as an alias$' "$f" \
  && ! grep -q nested "$f" && ok "the split file marks the dependent item after= and keeps the parser's '|' out of task text" || bad "split file: $(cat "$f")"
rows="$(_osrc_fs_parse "$f" 2>&1)" && [ "$(printf '%s\n' "$rows" | grep -c .)" = 5 ] \
  && grep -q 'In parallel now: 4 of 5' <<<"$(_osrc_fo_report "$rows" 8)" \
  && ok "plan start's own parser accepts the split file: 4 of 5 start together" || bad "parse split: $rows"
err="$( _wake_on_finish_hint job-a2 "1. only one thing
2. then the next thing" 2>&1 >/dev/null )"
! grep -q 'FAN OUT' <<<"$err" && [ ! -f "$OSRC_HOME/splits/job-a2.tasks" ] && ok "a short or sequential brief gets no nudge and no file" || bad "false nudge: $err"
err="$( _wake_on_finish_hint job-review "$BRIEF
End with VERDICT: SHIP or DO NOT SHIP." 2>&1 >/dev/null )"
! grep -q 'FAN OUT' <<<"$err" && [ ! -f "$OSRC_HOME/splits/job-review.tasks" ] && ok "a review that ends in one verdict is not split" || bad "review nudge: $err"
# Bullets that describe the job (rules, proof, files, examples in a code block) are not jobs.
paths='Inspect these paths.
- lib/a.sh
- `src/folder/file`
- "folder with spaces/notes.txt"
- README.md
- C:\project\guide.txt
- Fix lib/a.sh'
[ "$(_osrc_fo_items "$paths")" = "$(printf 'ind\tFix lib/a.sh')" ] && ok "paths alone are not tasks" || bad "file list counted as work"
RULED='## Rules for this lane
- Work only in this folder.
- Do not push.
- Commit when green.
## Build
1. the search command
2. the coverage check
## Proof
- empty input
- broken input
**Files you own:**
- lib/a.sh
- lib/b.sh
```
- an example line
```'
err="$( _wake_on_finish_hint job-ruled "$RULED" 2>&1 >/dev/null )"
! grep -q 'FAN OUT' <<<"$err" && [ ! -f "$OSRC_HOME/splits/job-ruled.tasks" ] && ok "rules, checks, files and examples are not counted as jobs" || bad "ruled brief: $err"
err="$( _wake_on_finish_hint job-ruled3 "$RULED
## Also build
- the cost line
- the export
- do not touch the parser" 2>&1 >/dev/null )"
grep -q 'got 4 independent deliverables (of 4' <<<"$err" && ! grep -qE 'push|lib/a|empty input|parser' "$OSRC_HOME/splits/job-ruled3.tasks" && ok "the real jobs around them still are" || bad "ruled brief with 4 jobs: $err"
printf '%s\n' "$BRIEF" > "$TMP/brief.md"
err="$( _wake_on_finish_hint job-a3 --prompt-file "$TMP/brief.md" 2>&1 >/dev/null )"
grep -q 'FAN OUT: this one lane got 4' <<<"$err" && ok "a brief passed as a file path is read" || bad "brief file: $err"
err="$( OSRC_FANOUT_NUDGE=0 _wake_on_finish_hint job-a4 "$BRIEF" 2>&1 >/dev/null )"
! grep -q 'FAN OUT' <<<"$err" && ok "OSRC_FANOUT_NUDGE=0 turns the nudge off" || bad "nudge off: $err"
err="$( _wake_on_finish_hint job-a5 2>&1 >/dev/null </dev/null )"
grep -q 'WAKE   : to be told when it finishes' <<<"$err" && ! grep -q 'FAN OUT' <<<"$err" && ok "the WAKE line still prints, with or without launch args" || bad "wake: $err"
[ "$(grep -c '_wake_on_finish_hint "$id" "$@"' "$SRC")" -ge 3 ] && grep -q '_wake_on_finish_hint "$_ad_sess" "$@"' "$SRC" \
  && ok "every bg and auto-detach launch path hands its launch args to the nudge" || bad "launch paths do not pass args"

# ------------------------------------------------------------------ 6b. plain session start / send (H14)
# SKILL.md: a brief with several deliverables launched as one `session start` prints FAN OUT. A session
# gets its brief through `session send` or as the argument of `session start`, so the real dispatcher must
# nudge on both. tmux and the typing path are stubbed: the
# dispatcher, its arg parsing and the nudge are the real code.
_h14() { # <session-subcommand args...> -> stderr of the real session() dispatcher
  ( tmux() { return 0; }; have() { return 0; }; _osrc_disk_session_gate() { return 0; }
    _osrc_session_cap_send() { :; }; _osrc_session_send_model_gate() { :; }; _osrc_session_send_report() { echo sent; }
    _session_parse_allow_effort() { _AE_ARGS=("$@"); _AE_FLAG=""; }
    parse_model() { die "stub: start stops after the nudge"; }
    OSRC_PLATFORM=mac OUTSOURCERER_TMUX=h14-lane; SESSION_NAME=h14-lane
    session "$@" ) 2>&1 >/dev/null
}
err="$(_h14 send "$BRIEF")"
grep -q '^>>>   FAN OUT: this one lane got 4 independent deliverables (of 5 listed); run them side by side instead: .* plan start split-h14-lane '"$OSRC_HOME/splits/h14-lane.tasks"'$' <<<"$err" \
  && [ -s "$OSRC_HOME/splits/h14-lane.tasks" ] \
  && ok "H14: session send of a 4-deliverable brief prints FAN OUT and writes the split file" || bad "H14 send: $err"
rm -f "$OSRC_HOME/splits/h14-lane.tasks"
err="$(_h14 start -m opus "$BRIEF")"
grep -q '^>>>   FAN OUT: this one lane got 4 independent deliverables' <<<"$err" \
  && ok "H14: session start handed a 4-deliverable brief prints FAN OUT" || bad "H14 start: $err"
rm -f "$OSRC_HOME/splits/h14-lane.tasks"
err="$(_h14 start -m opus)"; err2="$(_h14 send "fix the typo in README")"
! grep -q 'FAN OUT' <<<"$err$err2" && [ ! -f "$OSRC_HOME/splits/h14-lane.tasks" ] \
  && ok "H14: a bare session start and a one-line send get no nudge" || bad "H14 false nudge: $err $err2"
err="$(OSRC_FANOUT_NUDGE=0 _h14 send "$BRIEF")"
! grep -q 'FAN OUT' <<<"$err" && ok "H14: OSRC_FANOUT_NUDGE=0 silences the session nudge too" || bad "H14 off: $err"

# ------------------------------------------------------------------ 5. EVENT underused (plan work)
SID=orch-1; EV="$OSRC_HOME/lanes/events.jsonl"
mkdir -p "$OSRC_HOME/owners/$SID"
_plan_cli_new pu >/dev/null 2>&1 || bad "plan new"
for k in a b c; do _task_cli_add "$k" --prompt "do $k" --plan pu >/dev/null 2>&1; done
_task_cli_add d --prompt "do d" --plan pu --deps t1 >/dev/null 2>&1
OSRC_PLAN_OWNER="$SID" _plan_set_current pu use >/dev/null 2>&1
rows() { jq -c 'select(.kind == "underused")' "$EV" 2>/dev/null; }
_sv_underused "$SID" 1000
r="$(rows)"
[ "$(printf '%s\n' "$r" | grep -c .)" = 1 ] && jq -e '.target == "plan:pu" and .owner == "orch-1" and (.detail | test("^3 ready task\\(s\\) wait \\(t1 t2 t3\\) while 0 of 4 lanes run"))' <<<"$r" >/dev/null \
  && jq -e --arg s "$SRC" '.next == ($s + " plan run pu --once")' <<<"$r" >/dev/null \
  && ok "3 ready tasks (not the one waiting on after=), 0 running, cap 4: EVENT underused, NEXT is the exact plan run" || bad "plan event: $r"
_sv_underused "$SID" 1010
[ "$(rows | grep -c .)" = 1 ] && ok "rate cap: a second check within 120s adds nothing" || bad "rate cap: $(rows)"
_sv_underused "$SID" 1200
[ "$(rows | grep -c .)" = 1 ] && ok "dedupe: the same ready set is not repeated inside the remind window" || bad "dedupe: $(rows)"
_sv_underused "$SID" 3100
[ "$(rows | grep -c .)" = 2 ] && ok "after the remind window the same unresolved set is reported again" || bad "remind: $(rows)"
_task_cli_add e --prompt "do e" --plan pu >/dev/null 2>&1
_sv_underused "$SID" 3300
[ "$(rows | grep -c .)" = 3 ] && grep -q 't1 t2 t3 t5' <<<"$(rows | tail -1)" && ok "a changed ready set is new: reported at the next check" || bad "new set: $(rows | tail -1)"
for t in t1 t2 t3 t5; do _task_update pu "$t" '.state = "running"' >/dev/null 2>&1; done
_task_cli_add f --prompt "do f" --plan pu >/dev/null 2>&1
OSRC_FACTORY_PARALLEL=4 _sv_underused "$SID" 3500
[ "$(rows | grep -c .)" = 3 ] && ok "lanes at the cap (4 of 4 running): ready work waiting is not underuse" || bad "at cap: $(rows | tail -1)"
_sv_underused "$SID" 3520
[ "$(rows | grep -c .)" = 3 ] && ok "the at-cap check still counted against the rate cap" || bad "rate after cap"
_task_update pu t5 '.state = "done"' >/dev/null 2>&1
gate() { OSRC_FACTORY_GATE="$TMP/gate.sh" _sv_underused "$SID" "$1"; }
printf '#!/bin/sh\necho "busy"; exit 1\n' > "$TMP/gate.sh"; chmod +x "$TMP/gate.sh"
gate 3700   # cap 6 from plan size, 4 running, t6 ready: only the gate stops it
[ "$(rows | grep -c .)" = 3 ] && ok "a resource gate saying 'not now' is not underuse: no event" || bad "gate: $(rows | tail -1)"
OSRC_SUPERVISE_UNDERUSED=0 _sv_underused "$SID" 9000
[ "$(rows | grep -c .)" = 3 ] && ok "OSRC_SUPERVISE_UNDERUSED=0 turns the check off" || bad "off"
_sv_underused "$SID" 9100
[ "$(rows | grep -c .)" = 4 ] && grep -q '1 ready task(s) wait (t6) while 3 of 6 lanes run' <<<"$(rows | tail -1)" \
  && ok "derived cap 6 for a 6-task plan with 3 running: the waiting task is underuse" || bad "cap 6: $(rows | tail -1)"
_pa_set pu '.mode = "off"'; rm -f "$OSRC_HOME/supervise/$SID/underused.seen"; _sv_underused "$SID" 9500
[ "$(rows | grep -c .)" = 4 ] && ok "a plan paused with plan auto off is not underuse: no event" || bad "paused: $(rows | tail -1)"
_pa_set pu '.mode = "on"'
_plan_options='{"cash_cap":"2"}' _plan_save_options pu
_sv_underused "$SID" 9800
[ "$(rows | grep -c .)" = 4 ] && ok "reserved cash prevents parallel launch advice" || bad "capped plan nudge"
_sv_underused other-orch 9000
[ "$(rows | grep -c .)" = 4 ] && ok "another orchestrator with no current plan gets nothing from this plan" || bad "other owner: $(rows | tail -1)"

# ------------------------------------------------------------------ 5. EVENT underused (one lane, many deliverables)
SID2=orch-2; mkdir -p "$OSRC_HOME/owners/$SID2" "$OSRC_JOBS/job-a1"
echo running > "$OSRC_JOBS/job-a1/status"; : > "$OSRC_HOME/owners/$SID2/job-a1"
echo pu/t1 > "$OSRC_JOBS/job-a1/task_ref"
_sv_underused "$SID2" 4600
[ "$(rows | grep -c .)" = 4 ] && ok "a capped worker is not split into another plan" || bad "worker nudge"
: > "$OSRC_JOBS/job-a1/task_ref"
_sv_underused "$SID2" 5000
r="$(rows | tail -1)"
jq -e --arg s "$SRC" --arg f "$OSRC_HOME/splits/job-a1.tasks" '.target == "job-a1" and .owner == "orch-2"
  and (.detail | test("one lane carries 5 deliverables while 1 of [0-9]+ lanes run")) and .next == ($s + " plan start split-job-a1 " + $f)' <<<"$r" >/dev/null \
  && ok "a running lane with a split file: EVENT underused, NEXT is the exact plan start" || bad "lane event: $r"
echo done > "$OSRC_JOBS/job-a1/status"; n0="$(rows | grep -c .)"
_sv_underused "$SID2" 9000
[ "$(rows | grep -c .)" = "$n0" ] && ok "a finished lane is not nagged" || bad "finished lane: $(rows | tail -1)"

# ------------------------------------------------------------------ the supervise loop calls it
grep -q '_sv_underused "$sid" "$now"' "$SCRIPT_DIR/../lib/supervise.sh" && ok "supervise's poll loop runs the underused check for its orchestrator" || bad "supervise hook missing"

echo "underused: $pass passed, $fail failed"
[ "$fail" = 0 ]
