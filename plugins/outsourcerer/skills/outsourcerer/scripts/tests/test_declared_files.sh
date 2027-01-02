#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu
_OSRC_FACTORY_DIR="$(cd "$(dirname "$0")/.." && pwd)"
root="$(mktemp -d "${TMPDIR%/}/scope-test.XXXXXXXX")"
trap 'rm -rf "$root"' EXIT
export OSRC_HEARTBEAT_DISABLED=1 HOME="$root" OSRC_HOME="$root/osrc"
pd="$OSRC_HOME/plans/p"
wt="$root/repo"
mkdir -p "$pd/tasks" "$wt/src" "$wt/src2"
cd "$wt"
git init -q
git config user.email test@example.invalid
git config user.name Test
touch old gone mode src/ok src/move
git add .
git commit -qm base
base="$(git rev-parse HEAD)"
git mv old 'new name'
git mv src/move moved
git rm -q gone
touch src2/extra
odd=$'odd\n\t"name'
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) test ! -e "$odd"; odd="" ;;
  *) touch "$odd" ;;
esac
echo ok >src/ok
git add .
# Keep real mode and symlink entries even on filesystems without either feature.
git update-index --chmod=+x mode
git update-index --add --cacheinfo 120000 "$(printf src/ok | git hash-object -w --stdin)" link
git commit -qm changes
git checkout -- mode link
source "$_OSRC_FACTORY_DIR/lib/jq-text.sh"
source "$_OSRC_FACTORY_DIR/factory-land.sh"
_plan_lock() { touch "$root/locked"; }
_plan_unlock() { test -f "$root/locked"; }
fail=0
miss() { echo "FAIL $*" >&2; fail=1; }
_factory_job_ok() { return 0; }
_land_attempt_start() { echo "$3"; }
_land_commit_leftovers() { return 0; }
_crew_worktree_clean() { git diff --quiet HEAD; }
_factory_scan_range() { return 1; }
gate() {
  _factory_gate_reset
  printf '{"id":"t1","files":%s,"strict":%s}\n' "$1" "$2" >"$pd/tasks/t1.json"
  rc=0
  _factory_gate_ship "$wt" "$base" j "" "$root" "$pd" t1 || rc=$?
  _factory_evidence_json t1 ship j verdict "$_FG_REASON" >"$root/result"
  test "$rc" = "$3" || miss "$1 expected $3 got $rc $_FG_REASON"
}
gate '["src"]' false 0
jq -e --arg odd "$odd" '.scope.status=="warning" and (.scope.outside|sort)==(["gone","link","mode","moved","new name",$odd,"old","src2/extra"] - [""])' "$root/result"
gate '["src"]' true 1
jq -e '.scope.status=="blocked" and (.reason|contains("strict"))' "$root/result"
echo '{"id":"t2","files":["src2/"],"state":"running"}' >"$pd/tasks/t2.json"
gate '["src"]' false 1
jq -e '.scope.conflicts=={"src2/extra":["t2"]} and (.reason|contains("t2"))' "$root/result"
echo '{"id":"t2","files":["src2"],"state":"done"}' >"$pd/tasks/t2.json"
gate '["src"]' false 0
jq -e '.scope.status=="warning" and .scope.conflicts=={}' "$root/result"
gate '[]' true 0
jq -e '.scope.status=="not declared"' "$root/result"
gate '["src/","src2","gone","link","mode","moved","new name","old","odd\n\t\"name"]' true 0
jq -e '.scope.status=="clean" and .scope.outside==[]' "$root/result"
gate '["."]' true 0
jq -e '.scope.status=="clean"' "$root/result"
git branch release "$base"
git tag release "$base"
_factory_declared_files "$wt" "$pd" t1 release || miss 'Git warning broke scope JSON'
mkdir -p "$OSRC_HOME/plans/other/tasks"
echo '{"id":"t3","state":"todo","files":["."]}' >"$OSRC_HOME/plans/other/tasks/t3.json"
gate '["src"]' false 0
jq -e '.scope.conflicts=={}' "$root/result"
echo '{"id":"t2","state":"todo","files":[".//link/./child","src2//extra"]}' >"$pd/tasks/t2.json"
gate '["src"]' false 1
jq -e '.scope.conflicts=={"link":["t2"],"src2/extra":["t2"]}' "$root/result" || miss ancestor
for bad in '[]' '{"id":"t2","files":"src"}' '{"id":"t2","files":[1]}'; do
  echo "$bad" >"$pd/tasks/t2.json"
  gate '["src"]' false 1
  jq -e '.reason|contains("t2")' "$root/result" || miss damaged
done
echo '{"id":"t2","state":"done"}' >"$pd/tasks/t2.json"

test -f "$root/locked" || miss lock
(
  python3() { echo '{"status":"warning","note":null}'; }
  _factory_declared_files "$wt" "$pd" t1 && exit 1
  test -z "$_FG_SCOPE_NOTE"
) || miss null
(
  jq() { command jq "$@" | sed $'s/$/\r/'; return "${PIPESTATUS[0]}"; }
  _factory_declared_files "$wt" "$pd" t1 || exit 1
  case "$_FG_SCOPE_NOTE" in *$'\r'*) exit 1 ;; esac
) || miss CRLF
# Go through task creation, the actual done contract, and both handoff views.
(
  set +eu
  OSRC_SOURCED=1 . "$_OSRC_FACTORY_DIR/outsourcerer.sh" || exit 1
  set -e
  _factory_job_ok() { return 0; }
  _factory_scan_range() { return 1; }
  _land_commit_leftovers() { return 0; }
  _land_attempt_start() { echo "$3"; }
  git branch target "$base"
  _plan_cli_new demo --goal demo --repo "$wt"
  _task_cli_add build --plan demo --shape ship --files src
  _task_cli_add review --plan demo --deps t1 --files docs --strict
  jq -e '.strict==true' "$OSRC_HOME/plans/demo/tasks/t2.json"
  _task_update demo t1 '.job="j" | .worktree=$w | .base_sha=$b | .state="done"' --arg w "$wt" --arg b "$base"
  jq '.base_branch="target" | .base_ref="refs/heads/target"' "$OSRC_HOME/plans/demo/plan.json" >"$root/plan"
  mv "$root/plan" "$OSRC_HOME/plans/demo/plan.json"
  _task_update demo t1 '.branch="worker"'
  _FDC_SUMMARY_ONLY=1 _factory_done_check demo t1 >"$root/summary" || exit 1
  _scope_done_line t1 | grep -F 'outside declared files'
  _task_update demo t1 '.result=$r' --arg r "$(cat "$root/summary")"
  jq -e '.scope.status=="warning"' "$OSRC_HOME/plans/demo/tasks/t1/evidence.json"
  (
    _task_update() { return 1; }
    ev="$OSRC_HOME/plans/demo/tasks/t1/evidence.json"
    _scope_save_evidence demo t1 "$ev" '{"scope":null}' && exit 1
    jq -e '.scope.status=="warning"' "$ev"
  )
  _plan_cli_show demo >"$root/status"
  grep -F 'outside declared files' "$root/status"
  brief="$(_task_brief demo t2)"
  grep -F 'outside declared files' "$brief"
  for view in "$brief" "$root/status"; do
    test "$(grep -o 'outside declared files' "$view" | wc -l)" -eq 1 || miss "duplicate $view"
  done
  grep -A1 'outside declared files' "$brief" | tail -1 | grep -q '^$' || miss paragraph
  (
    _effective_lane() { echo "$2"; }
    osrc_lane_billing() { echo "$1 $2" >"$root/billing"; echo free; }
    echo 'build | work | strict=true | provider=devin | model=gpt-5.4' >"$root/prices"
    PROVIDER=other _plan_price_notice demo "$(_osrc_fs_parse "$root/prices")"
    grep -Fx 'devin gpt-5.4' "$root/billing"
  ) || miss billing
  _task_update demo t1 '.retries=1'
  _task_update demo t2 '.state="verifying" | .require_verdict=true | .reviewed_head=$h | .job="review"' --arg h "$(git rev-parse HEAD)"
  # Replay the journal as if the process stopped just before unlinking it.
  rm() {
    case "$*" in *review-transaction.json) cp "$OSRC_HOME/plans/demo/review-transaction.json" "$root/journal" ;; esac
    command rm "$@"
  }
  _FF_VERDICT_LINE='VERDICT: FAIL - fix bug' _ff_review_failed demo t2 "$(_task_list demo)" || miss review
  unset -f rm
  cp "$root/journal" "$OSRC_HOME/plans/demo/review-transaction.json"
  _ff_pair_recover demo || miss replay
  if grep -F review-recovery-skipped "$OSRC_HOME/plans/demo/events.jsonl"; then miss 'false recovery skip'; fi
  _task_get demo t1 | jq -e '.state=="todo" and .evidence=="" and (has("scope_note")|not)' || miss stale
  _task_update demo t2 '.files=["src2"]'
  _wake_append() { printf '%s\n' "$1" >"$root/event"; }
  _wake_drain() { cat "$root/event"; }
  _heartbeat_log_append() { printf '%s\n' "$1" >"$root/wake"; }
  _heartbeat_emit_attached() { :; }
  _wake_ack() { :; }
  fake="$(printf 't1 not done: blocked: outside declared files: \033[31m\302\233\n%03000d' 0)"
  (
    _task_update() { printf '%s\n' "$@" >"$root/hold-args"; _FACTORY_LAST_TO=held; }
    _ff_hold demo t1 "$fake" >"$root/hold-line"
    for saved in "$root/hold-line" "$root/hold-args"; do
      ! grep -F $'\033' "$saved" && ! grep -F $'\302\233' "$saved" || exit 1
    done
  ) || miss 'controls reached hold'
  (
    export OSRC_HEARTBEAT_WAKE='printf "%s" "$1" >"$HOME/notified"' OSRC_VOCAB_GUARD=0
    _wake_notify_external "$(jq -cn --arg s "$fake" '{task_summary:$s,scope_blocked:"true"}')"
    [ "$(wc -c < "$HOME/notified")" -le 160 ] || exit 1
    _wake_notify_external "$(jq -cn --arg s "$fake" '{task_summary:($s+"end"),scope_blocked:true}')"
    grep -q 'end$' "$HOME/notified" && ! grep -F $'\302\233' "$HOME/notified"
  ) || miss 'notify cap or controls'
  for fn in _scope_land_summary _scope_check_summary; do
    clean="$("$fn" "$fake")"
    limit=200; [ "$fn" != _scope_land_summary ] || limit=600
    [ "${#clean}" -le "$limit" ] && ! jq -en --arg s "$clean" '$s|test("[\\x00-\\x1f\\x7f-\\x9f]")' >/dev/null || miss "$fn"
  done
  retry="$(jq -cn --arg s "$fake" '{result:$s}' | _scope_retry_result example)"
  [ "${#retry}" -lt 2200 ] || miss 'forged retry'
  for fn in _factory_wake _ff_wake; do
    "$fn" demo t1 failed "$fake"
    jq -e '(.scope_blocked != true) and (.task_summary | test("[\\x00-\\x1f\\x7f-\\x9f]") | not)' "$root/event" || miss "$fn"
    _wake_consume
    [ "$(wc -c < "$root/wake")" -lt 300 ] || miss 'forged wake'
  done
  (
    _task_get() { echo '{"state":"done"}'; }
    _task_update() { :; }
    cmd_land() { printf 'land: blocked: \033\302\233\n%0700d, "last" (t2)\n' 0; return 78; }
    _FF_SETUP="" _ff_auto_land demo t1 >/dev/null || exit 1
    _wake_consume
    grep -F '"last" (t2)' "$root/wake" >/dev/null || exit 1
    _ff_hold() { printf '%s' "$3" >"$root/held"; }
    _FF_SETUP="" _ff_land_stage demo t3 t1 || exit 1
    grep -F '"last" (t2)' "$root/held" >/dev/null || exit 1
    ! grep -F $'\033' "$root/held" || exit 1
  ) || miss 'auto-land wake lost owner'
  for attempt in 1 2; do
    _task_update demo t1 '.state="verifying"|.attempts=$n|.job="j"|.worktree=$w|.base_sha=$b|.strict=true' \
      --argjson n "$attempt" --arg w "$wt" --arg b "$base"
    _ff_verify demo t1 "$(_task_list demo)" || miss verify
    _task_get demo t1 | jq -r .result | grep -F 'src2/extra" (t2)' || miss result
    if [ "$attempt" = 1 ]; then
      grep -F 'src2/extra" (t2)' "$(_task_brief demo t1)" || miss brief
    else
      _task_get demo t1 | jq -r .hold.reason | grep -F 'src2/extra" (t2)' || miss hold
      _wake_consume || miss delivery
      grep -F 'src2/extra" (t2)' "$root/wake" || miss wake
      grep -F 'new name' "$root/wake" || miss 'other outside files'
      _plan_cli_show demo >"$root/failed"
      test "$(grep -o 'blocked (strict)' "$root/failed" | wc -l)" -eq 1 || miss 'duplicate failed scope'
      grep -F 'src2/extra" (t2)' "$root/failed" || miss 'missing status owner'
    fi
  done
  _task_update demo t1 '.worktree="missing"'
  _factory_done_check demo t1 && exit 1
  file="$OSRC_HOME/plans/demo/tasks/t1.json"
  jq -e '(.scope_note // "")==""' "$file" || miss early
  _task_update demo t1 '.scope_note="old" | .evidence=""'
  jq -e 'has("scope_note")|not' "$file" || miss retry
  _task_update demo t1 '.scope_note="old" | .evidence="old"'
  _review_force_done demo t1 manual
  jq -e 'has("scope_note")|not' "$file" || miss force
  for path in ../bad /bad src/../bad; do
    if ( _task_cli_add bad --plan demo --files "$path" ); then miss "$path"; fi
  done
  echo 'build | work | files=src//./ok | strict=true | hold=wait' >"$root/list"
  ( cmd_plan_start listed "$root/list" ) || test "$?" = 3
  jq -e '.strict and .files==["src/ok"]' "$OSRC_HOME/plans/listed/tasks/t1.json" || miss start
  exit "$fail"
)
