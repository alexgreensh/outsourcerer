#!/usr/bin/env bash
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
scratch="$(mktemp -d "${TMPDIR%/}/.choices-test.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state" TMPDIR="$scratch"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_BLIND_TURN_GUARD=0
unset CI OSRC_JOB_DIR OSRC_JOB_TOKEN OSRC_LANE
export OSRC_JOBS="$OSRC_HOME/jobs"
mkdir -p "$HOME" "$OSRC_JOBS/j1" "$OSRC_HOME/plans/p/tasks/t1"
cd "$scratch"
. "$S/lib/jq-text.sh"
. "$S/factory-tasks.sh"
die() { echo "$*" >&2; exit 1; }
deny() { if ( "$@" ) </dev/null > refusal 2>&1; then die "unexpected success"; fi; }
for verb in add review resolve; do
  cmd_choice "$verb" --help </dev/null | grep "usage: choice $verb"
done
cmd_choice list --json --since-review > empty
jq -e '.blocking == [] and .open == [] and .flagged == []' empty
. "$S/factory-land.sh"
have() { command -v "$1" >/dev/null; }
_osrc_q() { printf '%q' "$1"; }
_osrc_proof_in_lane() { return 1; }
_osrc_lane_self() { _OL_SELF=captain; _OL_SELF_KIND=orchestrator; }
mkdir -p "$OSRC_HOME/owners/captain"
echo '{"repo":"fixture"}' > "$OSRC_HOME/plans/p/plan.json"
echo '{"id":"t1","plan":"p","job":"j1","land_intent":{"target":"main"}}' > "$OSRC_HOME/plans/p/tasks/t1.json"
for j in j1 j2; do
  mkdir -p "$OSRC_JOBS/$j"
  echo running > "$OSRC_JOBS/$j/status"
  echo p/t1 > "$OSRC_JOBS/$j/task_ref"
  jq -n --arg j "$j" --arg cwd "$PWD" '{id:$j,cwd:$cwd,model:"sample"}' > "$OSRC_JOBS/$j/meta.json"
  echo '{}' > "$OSRC_JOBS/$j/worktree.json"
done
worker() ( export OSRC_JOB_DIR="$OSRC_JOBS/j1"; cmd_choice "$@" )
deny worker add --choice ambiguous --undo yes
# Two running jobs share this folder. Without a process table, the launcher's job is accepted if it matches.
mkdir -p no-ps elsewhere "$OSRC_JOBS/j3"
printf '#!/bin/sh\necho "ps: operation not permitted" >&2\nexit 1\n' > no-ps/ps
chmod +x no-ps/ps
jq -n --arg cwd "$PWD/elsewhere" '{id:"j3",cwd:$cwd,model:"sample"}' > "$OSRC_JOBS/j3/meta.json"
echo running > "$OSRC_JOBS/j3/status"
hidden() ( export PATH="$PWD/no-ps:$PATH" OSRC_JOB_DIR="$OSRC_JOBS/$1"; cd "${2:-.}"; cmd_choice list --json >/dev/null; python3 -I -c '
import sys; sys.path.insert(0, sys.argv[1])
import os, pathlib, rules, choices
choices.HOME = rules.HOME = pathlib.Path(os.environ["OSRC_HOME"]); choices.JOBS = choices.HOME / "jobs"
print(choices.identity(choices.JOBS / sys.argv[2], pathlib.Path.cwd())["job"])' "$S/lib" "$1" )
[ "$(hidden j1)" = j1 ]
deny hidden j3
rm -rf "$OSRC_JOBS/j3" elsewhere no-ps
echo "$$" > "$OSRC_JOBS/j1/pid"
person() { cmd_choice "$@" --said 'I checked these choices'; }
snapshot() { cmd_choice list --json --since-review --repo fixture > view; }
blocked() { deny _land_run "$@"; grep -q 'Landing blocked' refusal || { cat refusal; exit 1; }; }
secret="sk-$(printf '%020d' 0)"
deny worker add --choice safe --undo yes --why "$secret"
grep -q 'Possible secret' refusal
deny worker add --choice safe --undo yes --job j2
deny worker add --choice safe --undo yes --commit short
# Terminate the worker after the write, before it can report its choice or land.
if OSRC_JOB_DIR="$OSRC_JOBS/j1" bash -c '
  . "$1/lib/jq-text.sh"
  . "$1/factory-tasks.sh"
  cmd_choice add --choice "Keep data" --undo no --rejected archive --touches db > first || exit 1
  kill -KILL "$$"
' worker "$S"; then die "worker unexpectedly survived"; else [ "$?" = 137 ]; fi
first="$(cat first)"
snapshot
token="$(jq -er .token view)"
jq -e --arg id "$first" '.blocking[0] | .id == $id and .decided_by.model=="sample" and .job=="j1" and .task=="t1"' view
# Fresh processes must see the committed block even before recovery inspects a land receipt.
echo partial > "$OSRC_JOBS/j1/choice-inbox/.writing-ab12cd34"
deny _land_run j1 --no-check
grep -q 'still running' refusal
test -f "$OSRC_JOBS/j1/choice-inbox/.writing-ab12cd34"
echo done > "$OSRC_JOBS/j1/status"
blocked t1 --plan p --force
blocked j1 --no-check
blocked j1 --no-check --pr
echo running > "$OSRC_JOBS/j1/status"
deny worker withdraw "$first"
deny worker review --seen "$token" --said approved
deny cmd_choice review --seen "$token" --by default
deny cmd_choice review --seen "$token"
deny person review --seen "$token" --flag "$first" "$secret"
later="$(worker add --choice 'Keep index' --undo unsure)"
snapshot  # Import the later request before using the earlier page.
person review --seen "$token"
snapshot
jq -e --arg id "$later" '[.blocking[].id] == [$id]' view
deny person review --seen "$token"
token="$(jq -er .token view)"
person review --seen "$token" --flag "$later" 'Confirm size'
snapshot
jq -e '.flagged[0].flag=="Confirm size" and .last_review_at != null' view
deny worker resolve "$later" --said approved
echo done > "$OSRC_JOBS/j2/status"
deny _land_run j2 --no-check
grep -q 'stale job' refusal
# Make the replacement current so the gate must inspect the first attempt's flag.
task="$OSRC_HOME/plans/p/tasks/t1.json"
jq '.job="j2"' "$task" > next-task
mv next-task "$task"
blocked j2 --no-check
echo running > "$OSRC_JOBS/j2/status"
person resolve "$later"
_choice_gate p t1 j1
mv "$OSRC_JOBS/j1/choices/$first" real-witness
ln -s "$PWD/real-witness" "$OSRC_JOBS/j1/choices/$first"
deny _choice_gate p t1 j1
mv "$OSRC_JOBS/j1/choices/$first" linked-witness
mv real-witness "$OSRC_JOBS/j1/choices/$first"
safe="$(worker add --choice $'Use cache\033[31m' --undo yes)"
_choice_gate p t1 j1
cmd_choice list > display
grep -Fq '\u001b' display
deny env OSRC_JOB_DIR="$OSRC_JOBS/j2" bash "$S/outsourcerer.sh" choice withdraw "$safe"
grep -Eq 'Only the author|does not belong' refusal
worker withdraw "$safe"
bash "$S/outsourcerer.sh" choice list --json > history
jq -e --arg id "$safe" 'any(.history[]; .id==$id and .state=="withdrawn")' history
mkdir -p .outsourcerer/worktrees/bare "$OSRC_JOBS/bare"
echo running > "$OSRC_JOBS/bare/status"
jq -n --arg wt "$PWD/.outsourcerer/worktrees/bare" '{id:"bare",worktree:$wt}' > "$OSRC_JOBS/bare/meta.json"
(cd .outsourcerer/worktrees/bare && cmd_choice add --choice "Keep settings" --undo no)
(cd .outsourcerer/worktrees/bare && deny worker add --choice nested --undo no)
deny _choice_gate '' '' bare
grep -q 'Landing blocked' refusal
worker add --choice 'Keep logs' --undo no
snapshot
token="$(jq -er .token view)"
person review --seen "$token" > a 2>&1 & a=$!
person review --seen "$token" > b 2>&1 & b=$!
wins=0
if wait "$a"; then wins=$((wins+1)); fi
if wait "$b"; then wins=$((wins+1)); fi
[ "$wins" = 1 ]
_choice_gate p t1 j1
mv "$OSRC_HOME/rules.sqlite" saved
ln -s "$PWD/saved" "$OSRC_HOME/rules.sqlite"
deny _choice_gate p t1 j1
mv "$OSRC_HOME/rules.sqlite" linked-db
deny _choice_gate p t1 j1
_choice_gate p t2 ''
cmd_choice list --json > rebuilt
deny _choice_gate p t1 j1
grep -q 'Incomplete choice history' refusal
printf 'broken database content' > "$OSRC_HOME/rules.sqlite"
deny _choice_gate '' '' j1
_choice_gate p t2 ''
echo 'PASS: worker choices, person review, concurrent snapshots and landing recovery'
