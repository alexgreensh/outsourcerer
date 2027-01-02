#!/usr/bin/env bash
# Review attempts keep the direct ship commits they were given, including on restart.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
root="$(mktemp -d "${TMPDIR%/}/review-revisions.XXXXXX")" || exit 1
trap 'rm -rf "$root"' EXIT
export HOME="$root/home" OSRC_HOME="$root/state" OSRC_JOBS_FORCE=1
mkdir -p "$HOME" "$OSRC_HOME/disk-policy"
echo 'OSRC_DISK_MIN_GB=0' > "$OSRC_HOME/disk-policy/settings"
OSRC_SOURCED=1 . "$HERE/../outsourcerer.sh" >/dev/null || exit 1
_task_bg_launch() {
  local job="20261231-000000-$RANDOM"
  mkdir -p "$OSRC_JOBS/$job"
  echo done > "$OSRC_JOBS/$job/status"
  echo "$job"
}
_factory_done_check() { echo passed; }
_factory_review_verdict() { echo PASS; }
_FF_AUTO_LAND=0; _FF_DEADLINE=0
cmd_plan new p --no-repo >/dev/null || exit 1
a="$(_task_new p '{"title":"one","shape":"ship"}')" || exit 1
b="$(_task_new p '{"title":"two","shape":"ship"}')" || exit 1
_task_update p "$a" '.state="done" | .head_sha="aaa111"' || exit 1
_task_update p "$b" '.state="done" | .head_sha="bbb222"' || exit 1
review() {
  local id
  id="$(_task_new p "$(jq -nc --args '{title:"review",shape:"scout",deps:$ARGS.positional}' "$@")")" || return 1
  _task_update p "$id" '.require_verdict=true' || return 1
  cmd_task start "$id" --plan p >&2 || return 1
  echo "$id"
}
pass=0 fail=0
check() {
  local name="$1"
  shift
  if "$@"; then echo "PASS $name"; pass=$((pass+1))
  else echo "FAIL $name"; fail=$((fail+1)); fi
}
is_state() { _task_get p "$1" | jq -e --arg state "$2" '.state==$state' >/dev/null; }
pair="$(review "$a" "$b")" || exit 1
pair_claimed() {
  _task_get p "$pair" | jq -e --arg a "$a" --arg b "$b" \
    '.reviewed_heads == {($a):"aaa111", ($b):"bbb222"} and (has("reviewed_head") | not)' >/dev/null
}
check 'the claim binds both ship inputs' pair_claimed
cmd_task done "$pair" --plan p || exit 1
_task_update p "$b" '.head_sha="ccc333"' || exit 1
refused() {
  local out
  if out="$( "$@" 2>&1 )"; then echo "accepted: $out"; return 1; fi
  echo "$out"
  [[ "$out" == *"$b"* && "$out" == *bbb222* && "$out" == *ccc333* && "$out" == *"outsourcerer plan run --plan p"* ]] || false
}
check 'landing one build detects a changed sibling after PASS' refused _land_reviews_current p "$a" aaa111 0
_ff_reconcile p || exit 1
check 'a completed review reopens before a dependent land can start' is_state "$pair" todo
_task_update p "$b" '.head_sha="bbb222"' || exit 1
single="$(review "$b")" || exit 1
_task_update p "$b" '.head_sha="ccc333"' || exit 1
check 'force cannot attach a verdict to the replacement' refused cmd_task done "$single" --plan p --force
check 'manual completion refuses to approve the replacement' refused cmd_task done "$single" --plan p
check 'the stale manual review can start again' is_state "$single" todo

# The scheduler may get an old plan snapshot. Only the locked state can authorize a verdict.
stale_verdict() {
  local id="$1" verdict="$2" job tasks
  _task_update p "$b" '.head_sha="bbb222"' || return 1
  cmd_task start "$id" --plan p >/dev/null || return 1
  job="$(_task_get p "$id" | jq -r .job)"
  printf 'VERDICT: %s\n' "$verdict" > "$OSRC_JOBS/$job/last.txt"
  _task_update p "$id" '.state="verifying"' || return 1
  tasks="$(_task_list p)" || return 1
  _task_update p "$b" '.head_sha="ccc333"' || return 1
  _ff_verify p "$id" "$tasks" || return 1
  is_state "$a" done && is_state "$b" done && _task_get p "$id" | jq -e \
    '.state=="todo" and .job=="" and (.review_rounds // 0)==0 and .verdict_failed==null
      and (.result | contains("bbb222") and contains("ccc333"))' >/dev/null
}
check 'a stale pair PASS cannot approve either build' stale_verdict "$pair" PASS
check 'a stale pair FAIL cannot hold the review' stale_verdict "$pair" 'FAIL - old work'
check 'a stale single FAIL cannot send a replacement back for edits' stale_verdict "$single" 'FAIL - old work'

_task_update p "$pair" '.state="done" | .reviewed_heads={($a):"aaa111"}' --arg a "$a" || exit 1
missing() {
  local out
  out="$(_land_reviews_current p "$a" aaa111 1 2>&1)" && return 1
  [[ "$out" == *"$b"*missing*ccc333*"fresh review"* ]] || false
}
check 'an incomplete map blocks forced landing' missing
_task_update p "$pair" '.deps=[$a] | .reviewed_head="aaa111" | del(.reviewed_heads)' --arg a "$a" || exit 1
check 'a matching legacy single-build head still counts' _land_reviews_current p "$a" aaa111 0

landed_legacy() {
  _task_update p "$pair" '.state="done" | del(.reviewed_heads,.reviewed_head,.review_target)' || return 1
  _task_update p "$a" '.landed=true' && _ff_reconcile p && is_state "$pair" done || return 1
  ( _land_reviews_current p "$a" fff666 0 ) >/dev/null 2>&1 && return 1
  _task_update p "$a" 'del(.landed)' && _ff_reconcile p && is_state "$pair" todo
}
check 'an old review stays finished once its build landed, and approves nothing new' landed_legacy

legacy_manual() {
  local out
  _task_update p "$single" '.state="running" | del(.reviewed_heads,.reviewed_head,.review_target)' || return 1
  out="$(cmd_task done "$single" --plan p 2>&1)" && return 1
  [[ "$out" == *"reviewed missing"*ccc333*"fresh review"* ]] && is_state "$single" todo
}
check 'a manual PASS cannot fill a missing legacy commit' legacy_manual

recover_check() {
  local job
  cmd_task start "$single" --plan p >/dev/null || return 1
  job="$(_task_get p "$single" | jq -r .job)"
  echo 'VERDICT: PASS' > "$OSRC_JOBS/$job/last.txt"
  _task_update p "$single" '.state="verifying" | .verifying_pid=$p | .verifying_start="earlier process"
    | .verifying_at=$now' --arg p "$$" --argjson now "$(date +%s)" || return 1
  _task_update p "$b" '.head_sha="ddd444"' || return 1
  _ff_reconcile p || return 1
  _task_get p "$single" | jq -e '.state=="todo" and (.result | contains("ccc333") and contains("ddd444"))' >/dev/null
}
check 'a replacement checker rejects the old PASS after PID reuse' recover_check

missing_input() {
  local out
  _task_update p "$b" 'del(.head_sha)' || return 1
  out="$(cmd_task start "$single" --plan p 2>&1)" && return 1
  [[ "$out" == *"$b"*"current missing"* ]] && is_state "$single" held
}
check 'a missing build head prevents dispatch' missing_input

forced_build() {
  local repo="$root/build" build reviewer sha
  git init -q "$repo" && git -C "$repo" -c user.name=test -c user.email=t@example.org commit -qm work --allow-empty || return 1
  sha="$(git -C "$repo" rev-parse HEAD)" || return 1
  build="$(_task_new p '{"title":"manual","shape":"ship"}')" || return 1
  _task_update p "$build" '.state="failed" | .worktree=$w | .branch="work"' --arg w "$repo" || return 1
  cmd_task done "$build" --plan p --force || return 1
  reviewer="$(review "$build")" && cmd_task done "$reviewer" --plan p || return 1
  _task_get p "$reviewer" | jq -e --arg sha "$sha" '.reviewed_head==$sha' >/dev/null || return 1
  mv "$repo" "$root/archived" && _ff_reconcile p && is_state "$reviewer" done || return 1
  mv "$root/archived" "$repo" && git -C "$repo" -c user.name=test -c user.email=t@example.org commit -qm next --allow-empty || return 1
  _ff_reconcile p && is_state "$reviewer" todo
}
check 'manual completion pins the build, cleanup keeps approval, new work reopens it' forced_build

unclaimed() {
  local state id input
  input="$(_task_new p '{"title":"ready","shape":"ship"}')" || return 1
  _task_update p "$input" '.state="done" | .head_sha="aaa111"' || return 1
  id="$(_task_new p "$(jq -nc --arg a "$input" '{title:"check",deps:[$a]}')")" || return 1
  for state in held canceled failed; do
    _task_update p "$id" '.state=$s | .require_verdict=true | .attempts=0' --arg s "$state" || return 1
    _land_review_refusal p "$input" aaa111 0 >/dev/null && return 1
    _land_review_refusal p "$input" aaa111 1 || return 1
    _task_update p "$id" '.attempts=1' || return 1
    _land_review_refusal p "$input" aaa111 1 >/dev/null && return 1
  done
  return 0
}
check 'force skips only unclaimed reviews regardless of stop reason' unclaimed
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
