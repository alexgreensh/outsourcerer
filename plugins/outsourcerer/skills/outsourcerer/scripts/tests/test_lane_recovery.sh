#!/usr/bin/env bash
# Crash boundaries for remote check publication and review. No network.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(mktemp -d "${TMPDIR%/}/.lane-recovery.XXXXXX")" || exit 1
trap 'rm -rf "$root"' EXIT
export OSRC_HOME="$root/state" HOME="$root/home" OSRC_SOURCED=1 OSRC_NOW=1000000
mkdir -p "$OSRC_HOME/remote" "$HOME" || exit 1
set --
. "$here/../outsourcerer.sh" || exit 1
pass=0; fail=0
check_case() {
  if ( "$2" ); then echo "PASS: $1"; pass=$((pass+1))
  else echo "FAIL: $1"; fail=$((fail+1)); fi
}
head_sha=1234567890123456789012345678901234567890
fixture() {
  export OSRC_HOME="$root/$1"
  mkdir -p "$OSRC_HOME/remote" "$OSRC_HOME/proof" "$OSRC_HOME/outside"
  f="$OSRC_HOME/remote/demo.json"
  item="$OSRC_HOME/review/items/demo-1234567.json"
  jq -n --arg h "$head_sha" '{id:"demo",registration:"first",head:$h,branch:"topic",
    base:"main",last_poll_ts:1000000,head_ready:true,ready_head:$h,check:{head:$h,run:"run",state:"done",rc:0}}' > "$f"
}
dead_poller() {
  fixture dead
  lk="$OSRC_HOME/remote/demo.lock"
  ( _osrc_lock "$lk"; exit $? ) || return 1
  [ -s "$lk.mx/pid" ] && [ -d "$lk" ] || return 1
  _osrc_jq_set "$f" '.check.state="running"' || return 1
  _PR_RUN=run; _PR_REGISTRATION=first
  # A second attempt would be past the proof publication deadline.
  date() { if [ -f "$root/time" ]; then echo 121; else touch "$root/time"; echo 0; fi; }
  _osrc_proof_for_run demo touch "$root/published" && [ -f "$root/published" ]
}
ownerless() {
  fixture ownerless
  lk="$OSRC_HOME/remote/demo.lock"
  mkdir "$lk" || return 1
  if _osrc_lock "$lk"; then return 1; fi
  touch -t 200001010000 "$lk" && _osrc_lock "$lk" && _osrc_unlock "$lk"
}
live_owner() {
  fixture live
  lk="$OSRC_HOME/remote/demo.lock"
  mkdir "$lk" "$lk.mx" && echo "$$" > "$lk.mx/pid" || return 1
  touch -t 200001010000 "$lk" "$lk.mx" || return 1
  sleep() { :; }
  if _osrc_lock "$lk"; then return 1; fi
  [ -d "$lk" ] && [ "$(cat "$lk.mx/pid")" = "$$" ]
}
linked_checks() {
  fixture checks
  mkdir "$OSRC_HOME/outside/demo"
  ln -s "$OSRC_HOME/outside" "$OSRC_HOME/remote/checks"
  if ( _osrc_lane_rm demo ) >"$root/remove" 2>&1; then return 1; fi
  [ -d "$OSRC_HOME/outside/demo" ] && [ -f "$f" ] && grep -qi link "$root/remove"
}
linked_proof() {
  fixture proof
  touch "$OSRC_HOME/outside/base.json"
  ln -s "$OSRC_HOME/outside" "$OSRC_HOME/proof/demo"
  if osrc_proof_remote_register demo >"$root/register" 2>&1; then return 1; fi
  [ -f "$OSRC_HOME/outside/base.json" ] && grep -qi link "$root/register"
}
linked_targets() {
  fixture targets
  mkdir "$OSRC_HOME/remote/checks" "$OSRC_HOME/proof/demo" || return 1
  ln -s "$OSRC_HOME/outside" "$OSRC_HOME/remote/checks/demo" || return 1
  ln -s "$OSRC_HOME/outside/missing" "$OSRC_HOME/proof/demo/proof.json" || return 1
  if ( _osrc_lane_rm demo ) >"$root/target" 2>&1; then return 1; fi
  if _osrc_proof_clear_lane demo >"$root/file" 2>&1; then return 1; fi
  [ -f "$f" ] && [ -L "$OSRC_HOME/remote/checks/demo" ] && [ -L "$OSRC_HOME/proof/demo/proof.json" ] &&
    grep -qi link "$root/target" && grep -qi link "$root/file"
}
proof_parent() {
  fixture parent
  mv "$OSRC_HOME/proof" "$OSRC_HOME/real" && mkdir "$OSRC_HOME/real/demo" || return 1
  touch "$OSRC_HOME/real/demo/rounds.json"
  ln -s "$OSRC_HOME/real" "$OSRC_HOME/proof" || return 1
  if osrc_proof_remote_register demo >"$root/parent-error" 2>&1; then return 1; fi
  [ -f "$OSRC_HOME/real/demo/rounds.json" ] && grep -qi link "$root/parent-error"
}
runner_reused() {
  fixture reused
  _osrc_jq_set "$f" --argjson pid "$$" '.check |= (.state="running"|.pid=$pid|.pid_start="old"|del(.rc))'
  _osrc_lane_check_collect demo "$f" "$OSRC_NOW"
  jq -e '.check.state=="done" and .check.rc==125 and (.check.why | contains("result"))' "$f" >/dev/null
}
runner_match() {
  fixture match
  birth="$(TZ=UTC0 _pid_start_identity "$$")" || return 1
  _osrc_jq_set "$f" --argjson pid "$$" --arg birth "$birth" '.check |= (.state="running"|.pid=$pid|.pid_start=$birth|del(.rc))'
  _osrc_lane_check_collect demo "$f" "$OSRC_NOW"
  jq -e '.check.state=="running"' "$f" >/dev/null || return 1
  # A start time nobody can read (Git Bash, an older record) waits for twice the time limit, then ends.
  _osrc_jq_set "$f" --argjson now "$OSRC_NOW" 'del(.check.pid_start)|.check.ts=$now'
  _osrc_lane_check_collect demo "$f" "$OSRC_NOW"
  jq -e '.check.state=="running"' "$f" >/dev/null || return 1
  _osrc_lane_check_collect demo "$f" "$((OSRC_NOW + 2 * ${OSRC_CHECK_TIMEOUT:-900} + 61))"
  jq -e '.check.state=="done" and .check.rc==125' "$f" >/dev/null
}
linked_home() {
  local real="$OSRC_HOME" rc=0
  mkdir -p "$real/remote/checks/demo" "$real.d"
  ln -s "$real" "$real.d/home"
  OSRC_HOME="$real.d/home"
  { _osrc_checks_safe demo && _osrc_lane_cleanup checks demo && [ ! -e "$real/remote/checks/demo" ]; } || rc=1
  OSRC_HOME="$real"
  return "$rc"
}
busy_folder() {
  fixture busy
  mkdir -p "$OSRC_HOME/remote/checks/demo/run" || return 1
  # The first tries fail the way an open file does on Windows. The lane still goes, with a note.
  ( _osrc_lane_cleanup() { return 1; }; _osrc_lane_rm demo ) >"$root/busy.log" 2>&1 || return 1
  [ ! -e "$f" ] && grep -q "some check files stay" "$root/busy.log" && grep -q "lane demo removed" "$root/busy.log" || return 1
  fixture busy
  ( _osrc_lane_rm demo ) >"$root/busy.log" 2>&1 && [ ! -e "$OSRC_HOME/remote/checks/demo" ]
}
linked_events() {
  fixture linked-events
  mkdir -p "$OSRC_HOME/outside/demo" && ln -s "$OSRC_HOME/outside" "$OSRC_HOME/remote/.ev" || return 1
  if ( _osrc_lane_rm demo ) >"$root/events.log" 2>&1; then return 1; fi
  [ -d "$OSRC_HOME/outside/demo" ] && [ -f "$f" ] && grep -qi link "$root/events.log"
}
ends_with_lane() {
  fixture ends
  local wt="$OSRC_HOME/remote/checks/demo/run" t=$SECONDS rc=0
  mkdir -p "$wt"; ( sleep 1; rm -f "$f" ) &
  _OSRC_CHECK_LANE="$f" _osrc_run_timeout 60 "$wt" '[ -z "${_OSRC_CHECK_LANE:-}" ] && sleep 50' || rc=$?
  wait; [ "$rc" = 125 ] && [ -d "$wt" ] && [ $((SECONDS - t)) -lt 40 ]
}
loads_alone() {
  local name
  for name in proof remote review; do
    ( cd "$here/../lib" && env -i PATH="$PATH:." HOME="$HOME" /bin/bash -c ". $name.sh && declare -F _osrc_proof_safe >/dev/null" ) || return 1
  done
}
gone_before_start() {
  fixture early
  local wt="$OSRC_HOME/remote/checks/demo/run" t=$SECONDS rc=0
  mkdir -p "$wt"
  _OSRC_CHECK_LANE="$OSRC_HOME/none.json" _osrc_run_timeout 30 "$wt" "sleep 25; touch '$root/ran'" || rc=$?
  [ "$rc" = 125 ] && [ ! -e "$root/ran" ] && [ $((SECONDS - t)) -lt 20 ]
}
busy_queue() {
  fixture busyq
  mkdir -p "${item%/*}"; _osrc_jq_set "$f" '.check=null|.done_when=""'
  ( osrc_proof_remote_ready() { return 1; }; _osrc_review_enqueue() { return 1; }
    _osrc_lane_check_and_enqueue demo "$f" "$head_sha" 1 )
  [ ! -e "$item" ] || return 1
  _osrc_lane_check_collect demo "$f" 2
  jq -e '.state=="queued"' "$item" >/dev/null || return 1
  _osrc_jq_set "$item" '.state="dropped"'; _osrc_lane_check_collect demo "$f" 3
  jq -e '.state=="dropped"' "$item" >/dev/null
}
hand_queued() { # a tip that is not READY, reviewed by hand, comes back
  fixture hand
  local repo="$root/hand-repo" a b busy
  git init -q -b topic "$repo" || return 1
  save() { git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "$1" && git -C "$repo" rev-parse HEAD; }
  a="$(save one)" && b="$(save two)" && git -C "$repo" reset -q --hard "$a" || return 1
  item="$OSRC_HOME/review/items/demo-${a:0:7}.json"; mkdir -p "${item%/*}"
  _osrc_jq_set "$f" --arg h "$a" --arg u "$repo" '.check=null|.head=$h|.url=$u|.transport="git"|.head_ready=false|.ready_head=""'
  _osrc_review_enqueue demo "$a" /custom.md manual || return 1
  for busy in 1 0; do
    git -C "$repo" reset -q --hard "$b" && _osrc_lane_poll demo force
    jq -e '.state=="superseded"' "$item" >/dev/null || return 1
    _osrc_jq_set "$item" '.needs_final=true'
    git -C "$repo" reset -q --hard "$a"
    if [ "$busy" = 1 ]; then
      ( _osrc_review_enqueue() { return 1; }; _osrc_lane_poll demo force )
      jq -e '.state=="superseded"' "$item" >/dev/null || return 1
    fi
    _osrc_lane_poll demo force
    jq -e --arg h "$a" '.head==$h and .head_ready==false' "$f" >/dev/null || return 1
    jq -e '.state=="queued" and .needs_final and .source=="manual" and .brief=="/custom.md" and (.stale|not)' "$item" >/dev/null || return 1
  done
  # A drop waits its turn: refused while the queue is held, kept afterwards.
  if ( _osrc_lock() { return 1; }; cmd_review drop "demo-${a:0:7}" ) >/dev/null 2>&1; then return 1; fi
  jq -e '.state=="queued"' "$item" >/dev/null || return 1
  # The lane was replaced while the drop waited: the new review stays.
  if ( _osrc_lock() { _osrc_jq_set "$item" '.registration="second"'; }; _osrc_unlock() { :; }
       cmd_review drop "demo-${a:0:7}" ) >/dev/null 2>&1; then return 1; fi
  jq -e '.state=="queued"' "$item" >/dev/null || return 1
  _osrc_jq_set "$item" '.registration="first"'
  cmd_review drop "demo-${a:0:7}" >/dev/null && _osrc_lane_review_pass demo "$f"
  jq -e '.state=="dropped"' "$item" >/dev/null
}
came_back() {
  fixture back
  mkdir -p "${item%/*}"
  local other=9999999999999999999999999999999999999999 st
  for st in verdict queued; do
    jq --arg s "$st" '.lane="demo"|.id="demo-1234567"|.state=$s|.stale=false' "$f" > "$item"
    _osrc_review_supersede demo "$other"
    jq -e '.stale' "$item" >/dev/null || return 1
    _osrc_review_supersede demo "$head_sha"
    jq -e '.stale' "$item" >/dev/null || return 1
  done
  # A review that was never sent waits for the check: failed keeps it out, passed queues it.
  _osrc_jq_set "$f" '.check.rc=1' && _osrc_lane_review_pass demo "$f"
  jq -e '.state=="superseded"' "$item" >/dev/null || return 1
  _osrc_jq_set "$f" '.check.rc=0' && _osrc_lane_review_pass demo "$f"
  jq -e '.state=="queued" and (.stale|not)' "$item" >/dev/null || return 1
  # A sent review counts again after the pass, not before; a partial MERGE meanwhile starts nothing.
  for st in verdict inflight; do
    _osrc_jq_set "$item" --arg s "$st" '.state=$s|.stale=true|.stale_by="x"|.verdict=""'
    _osrc_jq_set "$f" '.check.rc=1' && _osrc_lane_review_pass demo "$f"
    jq -e '.stale' "$item" >/dev/null || return 1
    _osrc_jq_set "$f" '.check.rc=0' && _osrc_lane_review_pass demo "$f"
    jq -e --arg s "$st" '.state==$s and (.stale|not)' "$item" >/dev/null || return 1
  done
  _osrc_jq_set "$item" '.stale=true|.review_scope="incremental"'
  echo 'VERDICT: MERGE' > "$(_osrc_review_verdict_path demo-1234567)"
  _osrc_review_ingest; jq -e '.state=="superseded"' "$item" >/dev/null || return 1
  _osrc_lane_review_pass demo "$f"
  jq -e '.state=="queued" and .needs_final and (.stale|not)' "$item" >/dev/null || return 1
  # Asking by hand after a failed check never revives the old MERGE.
  _osrc_jq_set "$item" '.state="verdict"|.verdict="MERGE"|.stale=true|.stale_by="x"'
  if _osrc_review_enqueue demo "$head_sha" "" manual; then return 1; fi
  jq -e '.stale' "$item" >/dev/null || return 1
  # An empty lane record is unreadable, so its review is not current.
  : > "$f"; [ -z "$(_osrc_review_items)" ]
}
prior_review() {
  fixture prior
  mkdir -p "$(dirname "$item")"
  jq '.lane="demo"|.id="demo-1234567"|.state="closed"|.closed_reason="merged"|.verdict="MERGE"' "$f" > "$item"
  _osrc_jq_set "$f" '.registration="second"|.base="release"'
  if _osrc_review_head_landed demo "$head_sha"; then return 1; fi
  [ -z "$(_osrc_review_item_state demo "$head_sha")" ] || return 1
  _osrc_jq_set "$item" '.state="verdict"|.stale=false|.review_scope="full"|.review_scope_head=.head|.review_family="independent"'
  [ -z "$(_osrc_review_verdict_for demo "$head_sha")" ] && [ -z "$(_osrc_review_items)" ] &&
    [ -z "$(_swarm_hub_note demo "$head_sha")" ] && [ "$(_osrc_hub_review_map)" = '{}' ] || return 1
  _osrc_review_enqueue demo "$head_sha" "" auto || return 1
  jq -e '.registration=="second" and .state=="queued" and .base=="release"' "$item" >/dev/null || return 1
  _osrc_jq_set "$item" '.state="inflight"|.review_scope="full"|.review_scope_head=.head'
  echo 'VERDICT: MERGE' > "$OSRC_HOME/review/demo-1234567.first.VERDICT"
  _osrc_review_ingest
  [ "$(_osrc_review_item_state demo "$head_sha")" = inflight ]
}
replace_during_sweep() {
  fixture sweep
  _osrc_review_enqueue demo "$head_sha" "" auto || return 1
  _osrc_review_item_merged() {
    _osrc_jq_set "$f" '.registration="second"|.base="release"' &&
      _osrc_review_enqueue demo "$head_sha" "" auto
  }
  _osrc_review_sweep_merged
  jq -e '.registration=="second" and .state=="queued" and .base=="release"' "$item" >/dev/null
}
legacy() {
  fixture legacy
  _osrc_jq_set "$f" 'del(.registration)'
  _osrc_review_enqueue demo "$head_sha" "" auto || return 1
  _osrc_jq_set "$item" '.state="closed"|.closed_reason="merged"'
  _osrc_review_head_landed demo "$head_sha" || return 1
  _osrc_jq_set "$f" '.registration="new"'
  ! _osrc_review_head_landed demo "$head_sha"
}
failed_write() {
  fixture write
  ( mv() { if [ "${3:-}" = "$item" ]; then touch "$root/failed"; return 1; fi; command mv "$@"; }
    osrc_remote_events ) > "$root/events"
  [ -e "$root/failed" ] && [ ! -e "$item" ] || return 1
  if grep 'queued for review' "$root/events"; then return 1; fi
  osrc_remote_events > "$root/retried"
  [ -s "$item" ] && grep -q 'queued for review' "$root/retried" || return 1
  osrc_remote_events > "$root/again"
  if grep -q 'queued for review' "$root/again"; then return 1; fi
  _osrc_jq_set "$f" '.registration="second"'
  osrc_remote_events > "$root/replaced"
  grep -q 'queued for review' "$root/replaced" && jq -e '.registration=="second"' "$item" >/dev/null
}
missed_review() {
  fixture missed
  mkdir -p "$(dirname "$item")" && : > "$item"
  _osrc_lane_poll demo || return 1
  jq -e '.registration=="first" and .state=="queued"' "$item" >/dev/null || return 1
  _osrc_jq_set "$item" '.state="dropped"'
  _osrc_review_enqueue() { touch "$root/duplicate"; }
  _osrc_lane_poll demo && [ ! -e "$root/duplicate" ] && [ "$(_osrc_review_item_state demo "$head_sha")" = dropped ]
}
no_retry() {
  fixture noretry
  _osrc_jq_set "$f" '.check.rc=1'
  _osrc_lane_poll demo && [ ! -e "$item" ] || return 1
  _osrc_jq_set "$f" '.check.rc=0|.head="other"'
  _osrc_lane_poll demo && [ ! -e "$item" ]
}
check_case 'dead poller releases a fresh lane lock for proof' dead_poller
check_case 'ownerless directories still age out' ownerless
check_case 'an old lock with a live owner stays held' live_owner
check_case 'no queued event until the retry succeeds' failed_write
check_case 'refuse linked check parent before removal' linked_checks
check_case 'refuse linked proof target before reset' linked_proof
check_case 'refuse linked checks and dangling proof file' linked_targets
check_case 'refuse linked proof parent' proof_parent
check_case 'reused runner pid ends without a result' runner_reused
check_case 'a live pid ends on a different start time, or at the limit without one' runner_match
check_case 'a linked state home still works' linked_home
check_case "a folder in use does not stop lane removal" busy_folder
check_case "lane removal refuses a linked events folder" linked_events
check_case "a running check ends with its lane, even when its folder stays" ends_with_lane
check_case "proof, remote and review load alone, by bare name" loads_alone
check_case "a check whose lane is gone before it starts never runs" gone_before_start
check_case "a busy review queue does not lose a lane without a check" busy_queue
check_case "a review queued by hand comes back with its branch" hand_queued
check_case "a branch that comes back to a reviewed commit gets its review back" came_back
check_case 're-registration rejects old merge and can queue the same head' prior_review
check_case 'an old merge sweep cannot close the replacement review' replace_during_sweep
check_case 'unregistered evidence counts only on an unregistered lane' legacy
check_case 'poll repairs a pass interrupted before enqueue' missed_review
check_case 'failed and obsolete checks stay out of review' no_retry
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
