#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu
src="$(cd "$(dirname "$0")/.." && pwd)/outsourcerer.sh"
root="$(mktemp -d "${TMPDIR%/}/scope-land.XXXXXXXX")"
root="$(cd "$root" && pwd -P)"
trap 'rm -rf "$root"' EXIT
export OSRC_HEARTBEAT_DISABLED=1 HOME="$root" OSRC_HOME="$root/state"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
set +eu
OSRC_SOURCED=1 . "$src"
set -eu
repo="$root/repo"
git init -q "$repo"
cd "$repo"
git commit -qm base --allow-empty
base="$(git rev-parse HEAD)"
_plan_cli_new demo --repo "$repo" --goal test
_task_cli_add work --shape ship --plan demo --files src --strict
pd="$OSRC_HOME/plans/demo"
touch upstream
git add upstream
git commit -qm upstream
tip="$(git rev-parse HEAD)"
for branch in rebased byjob late; do git branch "$branch"; done
worker="$repo/.outsourcerer/worktrees/j"
git worktree add -qb worker "$worker"
touch "$worker/src"
git -C "$worker" add src
git -C "$worker" commit -qm work
job="$OSRC_JOBS/j"
mkdir -p "$job"
echo done >"$job/status"
echo demo/t1 >"$job/task_ref"
jq -cn --arg w "$worker" --arg b "$base" '{path:$w,base_sha:$b,branch:"worker"}' >"$job/worktree.json"
_task_update demo t1 '.state="done"|.branch="worker"|.worktree=$w|.base_sha=$b|.job="j"' --arg w "$worker" --arg b "$base"
fail=0
git update-ref refs/remotes/origin/main "$tip"
git tag v1.0 "$tip"
for ref in origin/main v1.0 "$tip"; do
  name="base-${ref##*/}"
  _plan_cli_new "$name" --repo "$repo" --goal test --base "$ref"
  _task_cli_add work --shape ship --plan "$name" --files src --strict
  _FG_BASE="$base"; _FG_HEAD="$(git -C "$worker" rev-parse HEAD)"
  if ! _factory_declared_files "$worker" "$OSRC_HOME/plans/$name" t1 ||
     ! jq -e '.status=="clean"' <<<"$_FG_SCOPE"; then
    echo "FAIL $ref ${_FG_REASON:-}"; fail=1
  fi
done
land() ( set +eu; _land_run "$@" --no-check )
(
  _choice_gate() {
    [ ! -f "$HOME/first" ] || { test -d "$pd/.lock" && touch "$HOME/locked"; return 1; }
    touch "$HOME/first"
  }
  _task_update demo t1 '.deliver="branch"'
  if land t1 --plan demo --into rebased || [ ! -f "$root/locked" ]; then exit 1; fi
) || { echo 'FAIL late branch choice'; fail=1; }
(
  eval "$(declare -f _factory_declared_files | sed '1s/_factory_declared_files/_original_scan/')"
  _factory_declared_files() { test -d "$pd/.lock" || return 1; echo scan >>"$HOME/scans"; _original_scan "$@"; }
  land t1 --plan demo --into rebased && test "$(wc -l < "$root/scans")" -eq 1
) || { echo 'FAIL branch scan count'; fail=1; }
_task_update demo t1 '.deliver="local" | del(.delivered,.delivered_head,.delivered_branch)'
land t1 --plan demo --into rebased || fail=1
git cat-file -e rebased:src || fail=1
_task_update demo t1 'del(.landed,.landed_into,.landed_sha,.land_intent) | .files=["other"]'
if land j --into byjob >"$root/log" 2>&1 || ! grep -q 'blocked (strict)' "$root/log"; then cat "$root/log"; fail=1; fi
test "$(git rev-parse byjob)" = "$tip" || fail=1
_task_update demo t1 '.strict=false'
echo '{"id":"t2","state":"todo","files":["src"]}' >"$root/owner"
if land t1 --plan demo --into late --setup "cp '$root/owner' '$pd/tasks/t2.json'" >"$root/log" 2>&1 ||
   ! grep -q 'src.*t2' "$root/log"; then cat "$root/log"; fail=1; fi
test "$(git rev-parse late)" = "$tip" || fail=1
jq -e '.scope.conflicts.src==["t2"]' "$pd/tasks/t1/evidence.json" || fail=1
jq -e '.scope_note | contains("t2")' "$pd/tasks/t1.json" || fail=1
test ! -d "$pd/.lock" || fail=1
exit "$fail"
