#!/usr/bin/env bash
# sealed-run-requires: process-inspection
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_plan_auto.sh -- a started plan advances by itself, and raises an event when it cannot (lib/plan-auto.sh).
# Real CLI, real task store, real git, real land and real supervise. Only the worker launch is faked:
# the engine wrapper below replaces _task_bg_launch, so a "job" is a job dir the test finishes itself.
# OSRC_TEST_SRC=<scripts dir> runs it against another copy of the code (to prove it red on an old one).
# Run: nice -n 19 bash test_plan_auto.sh
set -uo pipefail
export OSRC_CARD_GUARD=0
HERE="$(cd "$(dirname "$0")" && pwd)"; SD="${OSRC_TEST_SRC:-$HERE/..}"; SD="$(cd "$SD" && pwd)"
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-plan-auto.XXXXXX")" || { echo "FAIL: scratch" >&2; exit 1; }
keepers() { cat "$OSRC_HOME"/plans/*/keeper.lock/owner 2>/dev/null | awk '{print $1}'; }
trap 'for p in $(cat "$TMP"/*/plans/*/keeper.lock/owner 2>/dev/null | awk "{print \$1}"); do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; sleep 0.3; rm -rf "$TMP"' EXIT
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; }
until_ok() { local n="$1" i=0; shift; while [ "$i" -lt "$n" ]; do "$@" && return 0; sleep 1; i=$((i+1)); done; return 1; }

export HOME="$TMP/home" GIT_CEILING_DIRECTORIES="$TMP"; mkdir -p "$HOME"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export OSRC_FACTORY_GATE=off OSRC_STREAM=1 OSRC_BLIND_TURN_GUARD=0 OSRC_NO_ADVISE=1 OSRC_FREE_CATALOG_CHECK=0
export OSRC_PLAN_ADVANCE_SECS=1 OSRC_SUPERVISE_SETTLE=1 OSRC_SUPERVISE_POLL=1
export CLAUDE_CODE_SESSION_ID=orch-1
unset TMUX TMUX_PANE OSRC_SESSION_REGISTRY OSRC_HEARTBEAT_DISABLED OSRC_FLEET_SUPERVISION OSRC_PLAN_AUTO OUTSOURCERER_DEPTH OSRC_JOB_DIR OSRC_TASK_REF
# The engine with a fake worker launch. Its job runs until the test finishes it.
export ENGINE_SD="$SD" OSRC_PLAN_KEEPER_EXE="$TMP/osrc"
cat > "$TMP/osrc" <<'EOS'
#!/bin/bash
_args=("$@"); set --
OSRC_SOURCED=1; . "$ENGINE_SD/outsourcerer.sh"
SCRIPT_PATH="$OSRC_PLAN_KEEPER_EXE"
_osrc_free_kb() { echo $(( 500 * 1048576 )); }
_task_bg_launch() {
  local wd="$1" j; j="20260101-000000-$(printf '%s' "$OSRC_TASK_ATTEMPT" | cksum | awk '{print $1}')"
  mkdir -p "$OSRC_JOBS/$j"; date +%s > "$OSRC_JOBS/$j/started_at"
  printf '%s\n' "${CLAUDE_CODE_SESSION_ID:-none}" > "$OSRC_JOBS/$j/launched_for"
  if [ "$OSRC_WORKTREE" = 1 ]; then
    git -C "$wd" worktree add -q -b "outsourcerer/$j" "$wd/.outsourcerer/worktrees/$j" "$OSRC_WORKTREE_BASE" >&2 || return 1
    jq -cn --arg p "$wd/.outsourcerer/worktrees/$j" --arg b "outsourcerer/$j" --arg s "$OSRC_WORKTREE_BASE" '{path:$p,branch:$b,base_sha:$s}' > "$OSRC_JOBS/$j/worktree.json"
  fi
  echo running > "$OSRC_JOBS/$j/status"; echo "$j"
}
set +e; main "${_args[@]}"
EOS
chmod +x "$TMP/osrc"
newhome() { export OSRC_HOME="$TMP/$1"; mkdir -p "$OSRC_HOME/disk-policy"; printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"; }
O() { ( cd "$R" && "$TMP/osrc" "$@" ); }
T() { jq -r "$3" "$OSRC_HOME/plans/$1/tasks/$2.json" 2>/dev/null; }
is() { [ "$(T "$1" "$2" "$3")" = "$4" ]; }
finish() { # <plan> <tid> [status]
  local jd; jd="$OSRC_HOME/jobs/$(T "$1" "$2" .job)"
  printf 'the work is finished\nOSRC::DONE finished\n' > "$jd/last.txt"; cp "$jd/last.txt" "$jd/out.log"
  echo 0 > "$jd/exit"; echo "${3:-done}" > "$jd/status"; }
sup() { "$TMP/osrc" supervise --once 2>/dev/null; }
gone() { [ -z "$(keepers)" ]; }
R="$TMP/repo"; git init -q -b main "$R"; echo base > "$R/f.txt"; echo .outsourcerer > "$R/.gitignore"
git -C "$R" add -A; git -C "$R" commit -qm init

# Each scenario has its own state directory and spends its time waiting, so they run side by side.
sc_finishes() {
echo "=== a job that finishes while nobody calls plan run ==="
newhome a
O plan new p1 --no-repo >/dev/null 2>&1
O task add "first" --shape scout --plan p1 >/dev/null 2>&1; O task add "second" --shape scout --deps t1 --plan p1 >/dev/null 2>&1
O plan run p1 --once >/dev/null 2>&1
is p1 t1 .state running && ok "t1 is running" || no "t1 state $(T p1 t1 .state)"
finish p1 t1
until_ok 40 is p1 t1 .state done && ok "t1 was checked and is done, with no call" || no "t1 still $(T p1 t1 .state) after its job finished"
until_ok 40 is p1 t2 .state running && ok "t2 started by itself" || no "t2 is $(T p1 t2 .state)"
# The task is running a moment before its job is recorded on it.
owned() { [ "$(cat "$OSRC_HOME/jobs/$(T p1 t2 .job)/launched_for" 2>/dev/null)" = orch-1 ]; }
until_ok 20 owned && ok "its job belongs to the session that started the plan" || no "t2's job has the wrong owner"
[ "$(keepers | wc -l | tr -d ' ')" = 1 ] && ok "one driver for the plan" || no "drivers: $(keepers | tr '\n' ' ')"
kpid="$(keepers)"
O plan run p1 --once >/dev/null 2>&1; rc=$?
[ "$rc" = 124 ] && ok "a hand-run pass still works next to the driver" || no "plan run --once exit $rc"
# A driver killed outright is replaced by any supervise poll.
[ -z "$kpid" ] || kill -9 "$kpid" 2>/dev/null
[ ! -e "$OSRC_HOME/plans/p1/keeper.spawn" ] || touch -t 202001010000 "$OSRC_HOME/plans/p1/keeper.spawn"
sup >/dev/null; [ -z "$(T p1 t2 .job)" ] || finish p1 t2
until_ok 40 is p1 t2 .state done && ok "a killed driver is replaced and the plan goes on" || no "t2 still $(T p1 t2 .state) after its driver died"
fin() { grep -q '"kind":"done","target":"plan.p1"' "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null; }
until_ok 20 fin && ok "the finished plan is reported" || no "no done event for the plan"
until_ok 20 gone && ok "the driver ends with the plan" || no "driver still there: $(keepers)"
}

sc_conflict_land() {
echo "=== a land conflict is an event with the exact next command, until it is settled ==="
newhome b
O plan new p2 --repo "$R" --base main >/dev/null 2>&1
O task add "change f" --shape ship --check true --retries 0 --plan p2 >/dev/null 2>&1
O plan run p2 --once --auto-land >/dev/null 2>&1
wt="$(T p2 t1 .worktree)"; [ -d "$wt" ] || { echo "FAIL: setup: no worktree for t1: $(T p2 t1 .)"; exit 1; }
echo mine > "$wt/f.txt"; git -C "$wt" commit -qam "t1 changes f"
echo theirs > "$R/f.txt"; git -C "$R" commit -qam "main changes f"
finish p2 t1
conflict() { case "$(T p2 t1 .land_error)" in *conflict*) ;; *) return 1 ;; esac; }
until_ok 60 conflict && ok "the build was checked and its land tried, with no call" || no "t1: $(T p2 t1 '[.state,.land_error]|tostring')"
ev=""; got() { ev="$(sup)"; grep -q '^EVENT failed plan.p2 ' <<<"$ev"; }
until_ok 20 got && ok "supervise raises the conflict" || no "no event: $ev"
nx="$(grep -A1 '^EVENT failed plan.p2 ' <<<"$ev")"; grep -q "^NEXT git -C .*$(basename "$wt") rebase main && .* land t1 --plan p2\$" <<<"$nx" && ok "NEXT is the exact command" || no "NEXT: $ev"
export OSRC_SUPERVISE_REMIND=0; ev=""
until_ok 20 got && grep -q 'still unresolved' <<<"$ev" && ok "it repeats while unresolved" || no "no repeat: $ev"
unset OSRC_SUPERVISE_REMIND
grep -q 'plan.p2' <<<"$(printf '%s' '{"session_id":"orch-1"}' | "$TMP/osrc" stop-guard 2>/dev/null)" && ok "the turn cannot end with the plan unwatched" || no "stop guard let the turn end"
# Merged by other work: settled without another land.
git -C "$R" merge -q -s ours "$(T p2 t1 .branch)" -m "merged by hand"
settled() { grep -q ', finished' <<<"$("$TMP/osrc" plan auto status p2 2>/dev/null)"; }
until_ok 20 settled && ok "a build merged by other work is no longer reported" || no "still reported: $("$TMP/osrc" plan auto status p2 2>&1)"
}

sc_held() {
echo "=== a held task, a failed job, and switching it off ==="
newhome c
O plan new p3 --no-repo >/dev/null 2>&1
O task add "pick one" --shape scout --hold "which one?" --plan p3 >/dev/null 2>&1; O task add "other" --shape scout --retries 0 --plan p3 >/dev/null 2>&1
O plan run p3 --once >/dev/null 2>&1
got() { ev="$(sup)"; grep -q '^EVENT question plan.p3 .*which one' <<<"$ev"; }
until_ok 20 got && grep -q "^NEXT .* task release t1 --plan p3 --answer" <<<"$ev" && ok "a held task raises a question with its command" || no "held: $ev"
finish p3 t2 failed
failed() { grep -q 't2: failed' <<<"$("$TMP/osrc" plan auto status p3 2>/dev/null)"; }
until_ok 40 failed && ok "a failed job is settled and reported" || no "$("$TMP/osrc" plan auto status p3 2>&1)"
O plan auto off p3 >/dev/null 2>&1
export OSRC_SUPERVISE_REMIND=0; sup >/dev/null; n="$(grep -c '"target":"plan.p3"' "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null)"; sleep 2; sup >/dev/null; sup >/dev/null
[ "${n:-0}" -gt 0 ] && [ "$(grep -c '"target":"plan.p3"' "$OSRC_HOME/lanes/events.jsonl")" = "$n" ] && ok "plan auto off stops the reports" || no "reports after auto off (had ${n:-0})"
unset OSRC_SUPERVISE_REMIND
}

sc_undriven() {
echo "=== a plan nobody drives ==="
newhome d; export OSRC_PLAN_AUTO=0
O plan new p4 --no-repo >/dev/null 2>&1; O task add "only" --shape scout --plan p4 >/dev/null 2>&1
O plan run p4 --once >/dev/null 2>&1; finish p4 t1
got() { ev="$(sup)"; grep -q '^EVENT stalled plan.p4 ' <<<"$ev"; }
until_ok 10 got && ok "with the driver off, the finished job nobody checked is an event" || no "no event: $ev"
gone && ok "and no driver runs" || no "a driver runs although it is off"
next="$(grep -A1 '^EVENT stalled plan.p4 ' <<<"$ev" | sed -n 's/^NEXT //p')"
( cd "$R" && eval "$next" ) >/dev/null 2>&1
is p4 t1 .state done && ok "its NEXT command advances the plan" || no "after '$next' t1 is $(T p4 t1 .state)"
unset OSRC_PLAN_AUTO
}

sc_by_hand() {
echo "=== started by hand, no session id, and plans from before ==="
newhome e
O plan new p5 --no-repo >/dev/null 2>&1; O task add "one" --shape scout --plan p5 >/dev/null 2>&1; O task add "two" --shape scout --plan p5 >/dev/null 2>&1
( unset CLAUDE_CODE_SESSION_ID; O task start t1 --plan p5 ) >/dev/null 2>&1; finish p5 t1
until_ok 40 is p5 t1 .state done && ok "a task started by hand is checked" || no "t1 $(T p5 t1 .state)"
row() { grep '"target":"plan.p5"' "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null | grep '"kind":"idle"' | grep -c 'plan run p5 --once' >/dev/null; }
until_ok 20 row && ok "the other ready task is reported, not launched" || no "events: $(cat "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null)"
is p5 t2 .state todo && ok "it did not start by itself" || no "t2 $(T p5 t2 .state)"
O plan new old --no-repo >/dev/null 2>&1; O task add "stale" --shape scout --plan old >/dev/null 2>&1
sleep 3; is old t1 .state todo && [ ! -e "$OSRC_HOME/plans/old/auto.json" ] && ok "a plan nobody started is left alone" || no "old t1 $(T old t1 .state)"
}

sc_damaged() {
  newhome damaged
  O plan new broken --no-repo >/dev/null 2>&1 || { no "create broken"; return; }
  mkdir -p "$OSRC_HOME/owners/orch-1"
  local marker="$OSRC_HOME/owners/orch-1/plan.broken" mode="$OSRC_HOME/plans/broken/auto.json"
  : > "$marker"; printf '{' > "$mode"
  if ! O plan auto off broken && ! O plan auto on broken && [ -f "$marker" ] && [ "$(cat "$mode")" = '{' ]; then
    ok "failed mode changes preserve the record and owner"
  else no "reported success or lost owner on damaged auto.json"; fi
  printf '{"mode":"off"}' > "$mode"
  if ! OSRC_PLAN_AUTO=0 O plan auto on broken && [ "$(jq -r .mode "$mode")" = off ]; then
    ok "disabled driver refuses before saving on"
  else no "disabled driver left the plan enabled"; fi
}

SC="finishes conflict_land held undriven by_hand damaged"
for n in $SC; do ( trap - EXIT; "sc_$n"; echo "END" ) > "$TMP/$n.out" 2>&1 & done
wait
for n in $SC; do
  grep -v '^END$' "$TMP/$n.out"
  [ "$(tail -1 "$TMP/$n.out")" = END ] || { echo "FAIL: scenario $n stopped early" | tee -a "$TMP/$n.out"; }
done
pass="$(cat "$TMP"/*.out | grep -c '^PASS: ')"; fail="$(cat "$TMP"/*.out | grep -c '^FAIL: ')"
echo; echo "test_plan_auto: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
