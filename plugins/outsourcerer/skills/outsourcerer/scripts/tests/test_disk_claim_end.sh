#!/usr/bin/env bash
# Offline end conditions and launch handoff. Only fixture folders are claimed.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd -P)" || exit 1
scratch="$(mktemp -d "${TMPDIR%/}/osrc-claim.XXXXXX")" || exit 1
cd "$scratch" || exit 1
export HOME="$PWD/home" OSRC_HOME="$PWD/state with spaces" XDG_CONFIG_HOME="$PWD/config"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0
export OSRC_CATALOG_VALIDATE=0 OUTSOURCERER_DEPTH=0 GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$PWD/gitconfig" GIT_CEILING_DIRECTORIES="$PWD"
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR GOCACHE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE OSRC_JOB_DIR
mkdir -p "$HOME" "$OSRC_HOME/jobs/j" "$OSRC_HOME/sessions" "$HOME/out here" || exit 1
OSRC_SOURCED=1 . "$scripts/outsourcerer.sh" || exit 1
pass=0
fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1" >&2; fail=$((fail+1)); }
disk() { _osrc_disk_dispatch "$@"; }
expect() {
  local desc="$1" state="$2" row; shift 2
  if row="$(disk "$@")" && jq -e --arg s "$state" '.state == $s and (.reason | length) > 0' <<<"$row" >/dev/null; then
    ok "$desc"
  else
    bad "$desc (wanted $state, got $row)"
  fi
}
reject() {
  local desc="$1"; shift
  if disk "$@" >/dev/null 2>&1; then bad "$desc"; else ok "$desc"; fi
}
kept_for() {
  local row
  row="$(disk check "$out")" &&
    jq -e --arg why "$1" '.state=="kept" and (.reason | contains($why))' <<<"$row" >/dev/null &&
    ok "kept for $1" || bad "wanted $1, got $row"
}
out="$HOME/out here"
echo precious > "$out/data"
why='hold $(touch INJECTED) for review'
row="$(bash "$scripts/outsourcerer.sh" disk claim "$out" --until job:j --for "$why")" &&
  jq -e --arg w "$why" '.state=="claimed" and .why==$w and .until=="job:j"' <<<"$row" >/dev/null &&
  [ ! -e INJECTED ] && ok "CLI takes literal reasons and paths with spaces" || bad "CLI claim"
expect "missing owner evidence" kept check "$out"
for word in launching running 'stalled?' 'exploring?' no-progress-writes; do
  echo "$word" > "$OSRC_JOBS/j/status"
  expect "job $word is live" claimed check "$out"
done
echo mystery > "$OSRC_JOBS/j/status"
expect "unrecognized status" kept check "$out"
for word in done 'done?' blocked permission-blocked failed timeout canceled interrupted wedged; do
  echo "$word" > "$OSRC_JOBS/j/status"
  expect "job $word has ended" ended check "$out"
done
reject "already ended job" claim "$out" --for old --until job:j
touch -t 200101010000 "$OSRC_JOBS/j" "$OSRC_JOBS/j/status"
( _osrc_folder() { return 1; }; cmd_gc --older-than 1 >/dev/null )
[ -d "$OSRC_JOBS/j" ] && ok "gc requires an archive write" || bad "lost job on failure"
cmd_gc --older-than 1 >/dev/null && [ ! -d "$OSRC_JOBS/j" ] && ok "job collected" || bad "job gc"
expect "end survives job gc" ended check "$out"
reject "archived job already ended" claim "$out" --for old --until job:j
(
  export OSRC_HOME="$scratch/damaged" OSRC_JOBS="$scratch/damaged/jobs"
  claims="$OSRC_HOME/disk-claims"
  mkdir -p "$claims" "$OSRC_JOBS/first" "$OSRC_JOBS/second" || exit 1
  jq -n 'reduce range(128) as $i ({}; .["job:old-\($i)"]=["done",0])' > "$claims/ends.json" || exit 1
  echo '{' > "$claims/damaged.jsonl"
  for id in first second; do
    echo done > "$OSRC_JOBS/$id/status"
    touch -t 200101010000 "$OSRC_JOBS/$id" "$OSRC_JOBS/$id/status"
  done
  cmd_gc --older-than 1 >/dev/null 2>gc.err &&
    [ ! -d "$OSRC_JOBS/first" ] && [ ! -d "$OSRC_JOBS/second" ] &&
    [ "$(grep -Fc "$claims/damaged.jsonl" gc.err)" = 1 ] &&
    jq -e 'length == 130 and .["job:first"][0]=="done" and .["job:second"][0]=="done"' "$claims/ends.json" >/dev/null
) && ok "gc warns once and archives both jobs without trimming" || bad "damaged claim blocked gc or lost ends"
expect "renew for a different owner" claimed claim "$out" --for lane --until session:lane
registry="$OSRC_SESSION_REGISTRY"
echo '{"session_id":"lane","event":"start"}' > "$registry"
echo '{"session_id":"other","event":"end","state":"ended"}' >> "$registry"
expect "another owner ending is irrelevant" claimed check "$out"
echo '{"session_id":"lane","event":"end","state":"ended"}' >> "$registry"
expect "registry end" ended check "$out"
reject "already ended session" claim "$out" --for old --until session:lane
echo '{"session_id":"lane","event":"start"}' >> "$registry"
expect "reused session name" claimed check "$out"
echo '{' >> "$registry"
expect "broken registry" kept check "$out"
expect "manual release" ended release "$out"
expect "release survives a fresh reader" ended check "$out"
expect "release is idempotent" ended release "$out"
expect "renew released folder" claimed claim "$out" --for again --until date:2999-01-01
expect "future UTC day" claimed check "$out"
reject "past absolute time" claim "$out" --for expired --until date:2001-01-01T12:30:00+02:00
for cond in idle:0 idle:-1 idle:1.5 job:../j session:.. date:2025-02-29 date:no tag:bad..ref merged:-n never; do
  reject "invalid $cond" claim "$out" --for x --until "$cond"
done
reject "blank reason" claim "$out" --for ' ' --until idle:1
reject "missing condition" claim "$out" --for x
reject "missing path" claim "$HOME/missing" --for x --until idle:1
reject "home" claim "$HOME" --for x --until idle:1
reject "ordinary file" claim "$out/data" --for x --until idle:1
reject "unknown release" release "$HOME"
expect "bad renewal left prior claim intact" claimed check "$out"

mkdir "$out/deep" || exit 1
echo active > "$out/deep/item"
touch -t 200101010000 "$out" "$out/deep" "$out/data"
expect "idle condition" claimed claim "$out" --for cache --until idle:2
expect "nested recent file keeps old directory live" claimed check "$out"
touch -t 200101010000 "$out/deep/item"
expect "whole tree idle" ended check "$out"
reject "already idle" claim "$out" --for cache --until idle:2
echo changed >> "$out/deep/item"
expect "new activity reopens condition" claimed check "$out"

repo="$HOME/repo"
git init -q "$repo" && cd "$repo" || exit 1
git symbolic-ref HEAD refs/heads/main || exit 1
git config user.name Tester && git config user.email test@example.invalid || exit 1
git commit -q --allow-empty -m base && git checkout -qb topic || exit 1
expect "claim new branch" claimed claim "$out" --for merge --until merged:topic
expect "no work yet" claimed check "$out"
git checkout -q main && git commit -q --allow-empty -m upstream &&
  git checkout -q topic && git merge -q --ff-only main || exit 1
kept_for "disk release"
git commit -q --allow-empty -m work || exit 1
expect "new commit still outside main" claimed check "$out"
git checkout -q main && git merge -q --ff-only topic || exit 1
expect "new commit merged" ended check "$out"
git checkout -qb unseen || exit 1
expect "claim before unseen fast-forward" claimed claim "$out" --for merge --until merged:unseen
git commit -q --allow-empty -m unseen && git checkout -q main && git merge -q --ff-only unseen || exit 1
kept_for "disk release"
git commit -q --allow-empty -m later || exit 1
kept_for "disk release"
git checkout -qb side || exit 1
expect "claim before unseen merge commit" claimed claim "$out" --for merge --until merged:side
git commit -q --allow-empty -m side && git checkout -q main && git merge -q --no-ff -m merge side || exit 1
expect "second parent proves work" ended check "$out"
git checkout -qb discarded || exit 1
expect "claim before discarded work" claimed claim "$out" --for merge --until merged:discarded
git commit -q --allow-empty -m discarded && git checkout -q main && git commit -q --allow-empty -m unrelated || exit 1
disk check "$out" | jq -e '.state=="claimed" and .reason=="waiting for merge into refs/heads/main (if it was squash merged, release it by hand)"' >/dev/null &&
  ok "unrelated main commit leaves branch open" || bad "ordinary merge wait"
git branch -f discarded main || exit 1
expect "reset did not merge the recorded work" kept check "$out"
git branch -f topic main || exit 1
git checkout -q topic && git commit -q --allow-empty -m more || exit 1
expect "claim outside checkout" claimed claim "$out" --for merge --until merged:topic
expect "topic checked out cannot prove merge" claimed check "$out"
git tag topic main || exit 1
expect "same name tag cannot prove merge" claimed check "$out"
git checkout -q main && git merge -q --ff-only refs/heads/topic || exit 1
cd "$scratch" || exit 1
expect "merge checked in original repo" ended check "$out"
mkdir "$HOME/bin"
printf '%s\n' '#!/bin/sh' 'exit 128' > "$HOME/bin/git"
chmod +x "$HOME/bin/git"
PATH="$HOME/bin:$PATH" expect "git failure" kept check "$out"
printf '%s\n' '#!/bin/sh' 'exec sleep 12' > "$HOME/bin/git"
PATH="$HOME/bin:$PATH" expect "git timeout" kept check "$out"
cd "$repo" || exit 1
expect "register a future tag" claimed claim "$out" --for ship --until tag:build/v1
expect "absent tag" claimed check "$out"
git tag build/v1 || exit 1
expect "local tag" ended check "$out"
reject "existing tag" claim "$out" --for old --until tag:build/v1
git checkout -qb feature && echo feature > change && git add change && git commit -qm feature || exit 1
expect "claim pending work" claimed claim "$out" --for merge --until merged:feature
git checkout -q main && git merge -q --squash feature && git commit -qm squashed || exit 1
expect "squash still waits for manual release" claimed check "$out"
git branch -f feature main || exit 1
kept_for "rewritten"
git branch -d feature || exit 1
kept_for "deleted"
git checkout -qb overlap || exit 1
expect "claim before overlapping checks" claimed claim "$out" --for merge --until merged:overlap
git commit -q --allow-empty -m first || exit 1

# Interleave a second check, then a renewal, before the final journal read.
python3 -I - "$scripts/lib/disk_sweep.py" "$OSRC_HOME" "$out" <<'PY' && ok "newer journal entries win" || bad "stale check"
import importlib.util
from pathlib import Path
import sys
spec = importlib.util.spec_from_file_location("claims", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
home, path = (Path(arg).resolve() for arg in sys.argv[2:])
evaluate = module.evaluate
def overlap(home, path, record):
    result = evaluate(home, path, record)
    module.evaluate = evaluate
    module.git(".", "commit", "-q", "--allow-empty", "-m", "second")
    assert module.current(home, path, "check")["state"] == "claimed"
    return result
module.evaluate = overlap
assert module.current(home, path, "check")["state"] == "kept"
with module.journal(home, path, False) as stream:
    assert module.latest(stream)["ahead_tip"] == module.git(".", "rev-parse", "HEAD")
def renew(home, path, record):
    module.claim(home, path, "renewed", "idle:2")
    return True, "stale evidence"
module.evaluate = renew
result = module.current(home, path, "check")
assert result["state"] == "kept" and result["why"] == "renewed", result
PY
cd "$scratch" || exit 1
expect "renewal persisted" claimed check "$out"

mv "$out" "$out.old" && mkdir "$out" || exit 1
expect "different inode at same path" kept check "$out"
reject "cannot release a replacement" release "$out"
mv "$out" "$out.new" || exit 1
if ln -s "$out.old" "$out"; then
  expect "link to original inode" kept check "$out"
  reject "cannot claim link" claim "$out" --for test --until date:2999-01-01
fi
[ "$(cat "$out.old/data")" = precious ] && ok "contents survive" || bad "contents changed"

# Exercise the factory and bg entry points, with a shell stand-in for the detached worker.
SCRIPT_PATH="$scripts/outsourcerer.sh"
_osrc_disk_gate() { return 0; }
_osrc_created_record() { return 0; }
_osrc_spend_marker_write() { return 0; }
_owner_record() { return 0; }
_heartbeat_arm_verify() { return 2; }
cmd_gc() { return 0; }
cmd_bg() { _bg_launch "$@"; }
nohup() {
  printf '%s\n' "${CARGO_TARGET_DIR-unset}" "${CARGO_BUILD_TARGET_DIR-unset}" "${GOCACHE-unset}" > "$jd/seen"
}
OSRC_TASK_REF="plan/first" _task_bg_launch "$scratch" run sample > first.id || exit 1
wait
one="$(cat first.id)"
[ ! -e "$OSRC_HOME/builds" ] && [ "$(cat "$OSRC_JOBS/$one/seen")" = $'unset\nunset\nunset' ] &&
  ok "launch leaves build folders and settings alone" || bad "automatic build output"

# Run the shared job completion path with a local supervisor and real Git.
(
  set +u
  unset -f nohup _osrc_created_record
  . "$scripts/lib/cleanup.sh" || exit 1
  export OSRC_HOME="$scratch/claim worker" OSRC_WORKTREE=1 OSRC_TASK_REF=plan/ship
  export OSRC_JOBS="$OSRC_HOME/jobs" CARGO_TARGET_DIR=target GOCACHE="$HOME/user-cache"
  mkdir -p "$OSRC_JOBS" "$scratch/worker" || exit 1
  cd "$scratch/worker" || exit 1
  git init -q && git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base --allow-empty || exit 1
  _survival_meter() { :; }
  _survival_usage() { :; }
  _resolve_run_cost() { :; }
  record_ledger() { :; }
  _record_job_outcome() { :; }
  _supervise() {
    [ "$CARGO_TARGET_DIR" = target ] && [ "$GOCACHE" = "$HOME/user-cache" ] || return 13
    mkdir target || return 14
    echo 'Signature: 8a477f597d28d172789f06886806bc55' > target/CACHEDIR.TAG
    echo done > "$1/status"
    echo answer > "$1/out.log"
  }
  ( run_job ship codex run sample ) || exit 1
  target="$PWD/.outsourcerer/worktrees/ship/target"
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    disk check "$target" 2>/dev/null | jq -e '.automatic and .until=="job:ship" and .state=="ended"' >/dev/null && break
    sleep 0.2
  done
  disk check "$target" | jq -e '.automatic and .until=="job:ship"' >/dev/null || exit 1
  [ ! -e "$PWD/target" ] || exit 1
  _osrc_claim_job_output() { return 1; }
  ( run_job full codex run sample ) && [ "$(cat "$OSRC_JOBS/full/status")" = done ]
) && ok "plan job claims only isolated output and survives claim failure" || bad "job output handoff"

# Keep the caller lookup deterministic, including when run inside another job.
_ol_self_from_ancestors() { return 1; }
reject "no implicit owner outside a lane" build-dir
a="$(OSRC_JOB_DIR="$OSRC_JOBS/$one" disk build-dir)" || exit 1
[ -d "$a" ] && disk check "$a" | jq -e --arg id "$one" '.until==("job:"+$id)' >/dev/null &&
  ok "job owns requested build" || bad "job default"
echo done > "$OSRC_JOBS/$one/status"
expect "job exit" ended check "$a"
b="$(bash "$scripts/outsourcerer.sh" disk build-dir --until idle:2)" || exit 1
[ -d "$b" ] && [ "$a" != "$b" ] && ok "CLI prints one fresh path" || bad "explicit build path"
expect "explicit claim" claimed check "$b"
if msg="$(OSRC_HOME="$HOME/out here.old/data" disk build-dir --until idle:1 2>&1)"; then
  bad "unwritable state accepted"
else
  case "$msg" in *"checkout's own build folder"*) ok "checkout fallback" ;; *) bad "$msg" ;; esac
fi

echo '{"session_id":"lane","event":"start"}' > "$registry"
_ol_self_from_ancestors() { _OL_SELF=lane; _OL_SELF_KIND=lane; }
c="$(disk build-dir)" || exit 1
disk check "$c" | jq -e '.until=="session:lane" and .state=="claimed"' >/dev/null &&
  ok "session owns requested build" || bad "session default"
echo '{"session_id":"lane","event":"end","state":"ended","ts":"2999-01-01T00:00:00Z"}' >> "$registry"
( _osrc_folder() { return 1; }; OSRC_REGISTRY_COMPACT_LINES=1 _session_registry_compact ) &&
  bad "compaction ignored archive failure"
[ -s "$registry" ] && ok "registry survives failed archive" || bad "lost session end"
OSRC_REGISTRY_COMPACT_LINES=1 _session_registry_compact && [ ! -s "$registry" ] || exit 1
expect "end survives compaction" ended check "$c"
reject "archived session already ended" build-dir --until session:lane
echo '{"session_id":"unknown","event":"end","state":"mystery"}' > "$registry"
echo '{"session_id":"known","event":"end","state":"ended"}' >> "$registry"
echo '{"event":"end"}' >> "$registry"
OSRC_REGISTRY_COMPACT_LINES=1 _session_registry_compact &&
  jq -se 'length == 2 and any(.session_id=="unknown" and .state=="mystery") and any(.session_id==null)' "$registry" >/dev/null &&
  jq -e 'has("session:known") and (has("session:unknown")|not)' "$OSRC_HOME/disk-claims/ends.json" >/dev/null &&
  ok "only recognized ends are compacted" || bad "mixed session ends"
expect "unidentified row leaves other owners readable" ended check "$c"
# More unrelated ends than the history limit must not evict an unreleased claim.
jq -cn 'range(140) | {session_id:("other-"+tostring),event:"end",state:"ended"}' > "$registry"
OSRC_REGISTRY_COMPACT_LINES=1 _session_registry_compact || exit 1
expect "pinned session survives trim" ended check "$c"
jq -e 'length == 65 and has("session:lane") and (has("job:j")|not)' "$OSRC_HOME/disk-claims/ends.json" >/dev/null &&
  ok "renewal unpins old owner, history bounded" || bad "archive bound"
echo '{"session_id":"lane","event":"start"}' > "$registry"
expect "reused live name overrides archive" claimed check "$c"
expect "claim reused name" claimed claim "$c" --for next --until session:lane
: > "$registry"
expect "a stale archive cannot end a new run" kept check "$c"
echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
