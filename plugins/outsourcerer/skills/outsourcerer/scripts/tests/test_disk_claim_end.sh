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
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR GOCACHE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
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
expect "renew for a different owner" claimed claim "$out" --for lane --until session:lane
registry="$OSRC_SESSION_REGISTRY"
echo '{"session_id":"lane","event":"start"}' > "$registry"
echo '{"session_id":"other","event":"end","state":"ended"}' >> "$registry"
expect "another owner ending is irrelevant" claimed check "$out"
echo '{"session_id":"lane","event":"end","state":"ended"}' >> "$registry"
expect "registry end" ended check "$out"
echo '{"session_id":"lane","event":"start"}' >> "$registry"
expect "reused session name" claimed check "$out"
echo '{' >> "$registry"
expect "broken registry" kept check "$out"
expect "manual release" ended release "$out"
expect "release survives a fresh reader" ended check "$out"
expect "release is idempotent" ended release "$out"
expect "renew released folder" claimed claim "$out" --for again --until date:2999-01-01
expect "future UTC day" claimed check "$out"
expect "register past deadline" claimed claim "$out" --for expired --until date:2001-01-01T12:30:00+02:00
expect "past absolute time" ended check "$out"
for cond in idle:0 idle:-1 idle:1.5 job:../j session:.. date:2025-02-29 date:no tag:bad..ref merged:-n never; do
  reject "invalid $cond" claim "$out" --for x --until "$cond"
done
reject "blank reason" claim "$out" --for ' ' --until idle:1
reject "missing condition" claim "$out" --for x
reject "missing path" claim "$HOME/missing" --for x --until idle:1
reject "home" claim "$HOME" --for x --until idle:1
reject "ordinary file" claim "$out/data" --for x --until idle:1
reject "unknown release" release "$HOME"
expect "bad renewal left prior claim intact" ended check "$out"

mkdir "$out/deep" || exit 1
echo active > "$out/deep/item"
touch -t 200101010000 "$out" "$out/deep" "$out/data"
expect "idle condition" claimed claim "$out" --for cache --until idle:2
expect "nested recent file keeps old directory live" claimed check "$out"
touch -t 200101010000 "$out/deep/item"
expect "whole tree idle" ended check "$out"
echo changed >> "$out/deep/item"
expect "new activity reopens condition" claimed check "$out"

repo="$HOME/repo"
git init -q "$repo" && cd "$repo" || exit 1
git symbolic-ref HEAD refs/heads/main || exit 1
git config user.name Tester && git config user.email test@example.invalid || exit 1
git commit -q --allow-empty -m base && git checkout -qb topic &&
  git commit -q --allow-empty -m work || exit 1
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
cd "$scratch" || exit 1

# Renew between the evidence read and the final journal read, without sleeps.
python3 -I - "$scripts/lib/disk_sweep.py" "$OSRC_HOME" "$out" <<'PY' && ok "renewal wins" || bad "renewal race"
import importlib.util
from pathlib import Path
import sys
spec = importlib.util.spec_from_file_location("claims", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
def renew(home, path, record):
    module.claim(home, path, "renewed", "idle:2")
    return True, "stale evidence"
module.evaluate = renew
result = module.current(Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve(), "check")
assert result["state"] == "kept" and result["why"] == "renewed", result
PY
expect "renewal persisted" claimed check "$out"

mv "$out" "$out.old" && mkdir "$out" || exit 1
expect "different inode at same path" kept check "$out"
reject "cannot release a replacement" release "$out"
mv "$out" "$out.new" || exit 1
if ln -s "$out.old" "$out"; then
  expect "link to original inode" kept check "$out"
  reject "cannot claim link" claim "$out" --for test --until date:2001-01-01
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
  printf '%s\n' "$CARGO_TARGET_DIR" "$GOCACHE" "$OSRC_BUILD_DIR" > "$jd/seen"
}
launch() {
  OSRC_TASK_REF="plan/$1" _task_bg_launch "$scratch" run sample > "$scratch/$1.id" || return 1
  wait
}
launch first & p1=$!
launch second & p2=$!
wait "$p1" && wait "$p2" || exit 1
one="$(cat first.id)"; two="$(cat second.id)"
a="$(head -1 "$OSRC_JOBS/$one/seen")"; b="$(head -1 "$OSRC_JOBS/$two/seen")"
[ -d "$a" ] && [ -d "$b" ] && [ "$a" != "$b" ] &&
  [ "$(sed -n '2p' "$OSRC_JOBS/$one/seen")" = "$a/go" ] &&
  [ "$(cat "$OSRC_JOBS/$one/task_ref")" = plan/first ] &&
  ok "concurrent plan attempts have separate output" || bad "plan job isolation"
echo done > "$OSRC_JOBS/$one/status"
expect "first attempt ended" ended check "$a"
expect "sibling still live" claimed check "$b"
_osrc_build_env job:outer || exit 1
outer="$CARGO_TARGET_DIR"
_osrc_build_env job:inner || exit 1
[ "$outer" != "$CARGO_TARGET_DIR" ] && [ "$GOCACHE" = "$CARGO_TARGET_DIR/go" ] &&
  ok "nested launches replace inherited defaults" || bad "nested launch"
CARGO_TARGET_DIR="$HOME/own cargo"; GOCACHE="$HOME/own go"
_osrc_build_env job:custom || exit 1
[ "$CARGO_TARGET_DIR" = "$HOME/own cargo" ] && [ "$GOCACHE" = "$HOME/own go" ] &&
  ok "explicit output settings win" || bad "settings overwritten"
unset CARGO_TARGET_DIR GOCACHE
CARGO_BUILD_TARGET_DIR="$HOME/other output"
_osrc_build_env job:alternate || exit 1
[ -z "${CARGO_TARGET_DIR+x}" ] && [ "$CARGO_BUILD_TARGET_DIR" = "$HOME/other output" ] &&
  ok "Cargo build setting wins" || bad "Cargo build setting shadowed"
unset CARGO_BUILD_TARGET_DIR
prefix="$(_osrc_build_prefix lane)" || exit 1
case "$prefix" in
  *OSRC_BUILD_DIR=*CARGO_TARGET_DIR=*GOCACHE=*) ok "pane receives environment" ;;
  *) bad "pane environment" ;;
esac
echo '{"session_id":"lane","event":"end","state":"ended","ts":"2001-01-01T00:00:00Z"}' > "$registry"
_osrc_build_env session:lane || exit 1
expect "old session end cannot retire new lane" kept check "$OSRC_BUILD_DIR"
echo '{"session_id":"lane","event":"start"}' >> "$registry"
expect "active lane" claimed check "$OSRC_BUILD_DIR"
echo '{"session_id":"lane","event":"end","state":"ended","ts":"2999-01-01T00:00:00Z"}' >> "$registry"
expect "lane exit" ended check "$OSRC_BUILD_DIR"
: > "$registry"
expect "compacted session evidence" kept check "$OSRC_BUILD_DIR"
_osrc_build_foreground || exit 1
expect "foreground idle clock" claimed check "$OSRC_BUILD_DIR"
before="$OSRC_BUILD_DIR"
_job_child=1 _osrc_build_foreground && [ "$OSRC_BUILD_DIR" = "$before" ] &&
  ok "supervised child inherits one claim" || bad "child replaced claim"
echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
