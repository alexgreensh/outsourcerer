#!/usr/bin/env bash
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
scratch="$(mktemp -d "${TMPDIR%/}/choice-ticks.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state"
jobs="$OSRC_HOME/jobs"
export OSRC_JOB_DIR="$jobs/a"
mkdir -p "$HOME" "$scratch/work"
cd "$scratch/work"
. "$S/lib/choices.sh"
_RULES_PY="$S/lib/rules.py"
for j in a b c bad clean; do
  mkdir -p "$jobs/$j/choice-inbox"
  echo running > "$jobs/$j/status"
  mkdir "$j"
  jq -n --arg cwd "$PWD/$j" --arg id "$j" '{id:$id,cwd:$cwd}' > "$jobs/$j/meta.json"
done
cd a
fail=0
failed() { echo "FAIL $1"; fail=1; }
add() { _choices add "$(_choices identity '{}')" --choice Keep --undo "$1"; }
box="$jobs/a/choice-inbox"
id="$(add no)"
touch -t 200001010000 "$box/$id"
exec 7<>"$box/$id"
_choice_tick "$jobs/a" || failed tick
test ! -e "$box/$id" || failed claim
printf '{}' >&7
exec 7>&-
_choices import '{}' a || failed snapshot
_choices list '{}' --json | jq -e '.blocking[0].created > 1000000000' || failed time
echo '{"resumed_from":"a"}' > "$jobs/b/cashcap.json"
echo '{"resumed_from":"b"}' > "$jobs/c/tokencap.json"
_choice_gate '' '' c && failed parent_chain
echo a > "$jobs/c/worktree-owner"
_choice_gate '' '' c && failed resume
echo missing > "$jobs/clean/worktree-owner"
_choice_gate '' '' clean && failed broken
echo c > "$jobs/a/worktree-owner"
_choice_gate '' '' c && failed cycle
mv "$jobs/a/worktree-owner" old-owner
echo '{}' > "$jobs/b/cashcap.json"
_choice_gate '' '' c && failed owner
safe="$(add yes)"
_choices withdraw '{}' "$safe"
test -f "$box/$safe" || failed withdrawal
echo '{' > "$jobs/bad/choice-inbox/bad"
_choices import '{}' bad && failed refusal
(cd ../bad && OSRC_JOB_DIR="$jobs/bad" add no) > other
_choices list '{}' --json | jq -e 'any(.blocking[]; .job=="bad" and (.choice | contains("Cannot import"))) and
  any(.blocking[]; .job=="a") and any(.history[]; .state=="withdrawn")' || failed isolation
_choices list '{}' --json --repo elsewhere | jq -e '.blocking==[]' || failed filter
test ! -e "$jobs/bad/choice-inbox/$(cat other)" || failed batch
_choice_gate '' '' b || failed unrelated
_choice_gate '' '' bad && failed own_gate
(cd ../b && OSRC_JOB_DIR="$jobs/b" add unsure) > ancestor
_choices import '{}' c
test -f "$jobs/b/choices/$(cat ancestor)" || failed ancestor_import
_choice_gate '' '' c && failed ancestor_gate
mv "$jobs/a/choices" "$jobs/a/original"
ln -s "$jobs/a/original" "$jobs/a/choices"
_choices tick '{}' a && failed linked_witness_directory
exit "$fail"
