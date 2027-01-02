#!/usr/bin/env bash
. "$(dirname "$0")/lib_scratch.sh" || exit 1
set -uo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d)" || exit 1
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch" OSRC_HOME="$scratch/state" OSRC_POLL=1
mkdir -p "$OSRC_HOME"
cd "$scratch" || exit 1
. "$S/outsourcerer.sh" >/dev/null 2>&1
export OSRC_JOBS="$OSRC_HOME/jobs"
export OSRC_JOB_DIR="$OSRC_JOBS/poll"
mkdir -p "$OSRC_JOB_DIR/choice-inbox"
jq -n --arg cwd "$PWD" '{cwd:$cwd,id:"poll",lane:"cx",model:"stub",verb:"explore"}' > "$OSRC_JOB_DIR/meta.json"
OSRC_JOB_VERB=explore _supervise "$OSRC_JOB_DIR" 30 60 90 -- bash -ec '
  . "$1/lib/jq-text.sh"
  . "$1/factory-tasks.sh"
  id="$(cmd_choice add --choice Keep --undo no)"
  file="$OSRC_JOB_DIR/choice-inbox/$id"
  for ((i=0;i<100;i++)); do
    [ -f "$file" ] || break
    sleep 0.1
  done
  rm -f "$file"
  echo "OSRC::DONE Recorded worker decision $id and completed the work."
' worker "$S" || { cat "$OSRC_JOB_DIR/out.log"; exit 1; }
cmd_choice list --json | jq -e 'any(.blocking[]; .job=="poll" and .choice=="Keep")' || exit 1

# Job-end import can take minutes. Publish the receipt before it starts.
fail=0
awk '/local sc=\$\?/ {start=NR}
     /"\$jd\/worktree.json" 2>/ {receipt=NR}
     /chmod 600 "\$jd\/last.txt"/ {result=NR}
     /_choice_finish "\$jd"/ && !/t3_pending/ {found=1; if (receipt<=start || result<=start) exit 1}
     END {if (!found) exit 1}' "$S/outsourcerer.sh" || { echo 'FAIL receipt order'; fail=1; }
if grep -q _choice_codex_dir <<<"$(declare -f _session_launch_cx)"; then echo 'FAIL standalone session inbox'; fail=1; fi
exit "$fail"
