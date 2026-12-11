#!/bin/bash
# Run the blind grader with a throwaway worktree, then remove it. Usage: [GRADED=out.json] research/grade.sh <corpus.jsonl> [detector]
set -e
here=$(cd "$(dirname "$0")" && pwd)
scratch=${TMPDIR:-/tmp}/osrc-honesty-grade.$$
mkdir -p "$scratch"
cleanup() { git -C "$here" worktree remove --force "$scratch/wt" >/dev/null 2>&1; rm -rf "$scratch"; }
trap cleanup EXIT
env CORPUS="$1" WT="$scratch/wt" OUT="${GRADED:-$scratch/graded.json}" ${2:+DET="$2"} python3 "$here/honesty-grade.py"   # env: DET= is an argument here, so it can be optional
