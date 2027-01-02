#!/usr/bin/env bash
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
scratch="$(mktemp -d "${TMPDIR%/}/choice-retries.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" OSRC_HOME="$scratch/state"
export OSRC_JOBS="$OSRC_HOME/jobs"
unset CI OSRC_JOB_DIR OSRC_JOB_TOKEN OSRC_LANE
mkdir -p "$HOME" "$OSRC_HOME/plans/p/tasks/t1" "$scratch/.outsourcerer/worktrees/x/sub"
cd "$scratch/.outsourcerer/worktrees/x"
. "$S/lib/jq-text.sh"
. "$S/factory-tasks.sh"
die() { echo "$*" >&2; exit 1; }
_osrc_proof_in_lane() { return 1; }
_osrc_lane_self() { _OL_SELF=captain; _OL_SELF_KIND=orchestrator; }
mkdir -p "$OSRC_HOME/owners/captain"
echo '{"repo":"fixture"}' > "$OSRC_HOME/plans/p/plan.json"
fail=0
failed() { echo "FAIL $1"; fail=1; }
for j in x y z; do
  mkdir -p "$OSRC_JOBS/$j/choice-inbox"
  echo p/t1 > "$OSRC_JOBS/$j/task_ref"
  echo running > "$OSRC_JOBS/$j/status"
  jq -n --arg j "$j" --arg wt "$PWD" '{id:$j,worktree:$wt}' > "$OSRC_JOBS/$j/meta.json"
done
echo blocked > "$OSRC_JOBS/x/status"
echo done > "$OSRC_JOBS/z/status"
# gc reconciles live jobs. Keep the simulated worker alive even on slow hosts.
echo "$$" > "$OSRC_JOBS/y/pid"
jdir="$OSRC_JOBS/auto"
auto="$scratch/.outsourcerer/worktrees/auto"
mkdir -p "$jdir/choice-inbox" "$auto/sub" "$scratch/sub"
echo running > "$jdir/status"
jq -n --arg cwd "$scratch/sub" '{id:"auto",cwd:$cwd}' > "$jdir/meta.json"
jq -n --arg path "$auto" '{path:$path}' > "$jdir/worktree.json"
(cd "$auto/sub" && cmd_choice add --choice Isolate --undo yes) > isolated || failed auto_owner
test -f "$jdir/choice-inbox/$(cat isolated)" || failed auto_inbox
(cd "$auto/sub" && OSRC_JOB_DIR="$jdir" cmd_choice add --choice Explicit --undo yes) > explicit || failed auto_explicit
cmd_choice list --json --repo "$(cd "$scratch" && pwd -P)" | jq -e --arg a "$(cat isolated)" --arg b "$(cat explicit)" '
  any(.open[]; .id==$a) and any(.open[]; .id==$b)' || failed auto_scope
echo '{"resumed_from":"x"}' > "$OSRC_JOBS/y/cashcap.json"
(cd sub && cmd_choice add --choice Resume --undo yes) > resumed || failed fallback
worker() ( export OSRC_JOB_DIR="$OSRC_JOBS/y"; cmd_choice "$@" )
id="$(worker add --choice Cache --undo yes)"
flagged="$(worker add --choice Index --undo yes)"
resolved="$(worker add --choice Export --undo yes)"
cmd_choice list --json > view
jq -e --arg id "$(cat resumed)" 'any(.open[]; .id==$id and .job=="y")' view || failed attribution
worker withdraw "$(cat resumed)"
if cmd_choice review --seen "$(jq -er .token view)" --said approved; then failed stale_review; fi
cmd_choice list --json > view
# Simulate withdrawals published just after review collected the inbox.
for cid in "$id" "$flagged" "$resolved"; do
  worker withdraw "$cid"
  mv "$OSRC_JOBS/y/choice-inbox/withdraw-$cid" .
done
cmd_choice review --seen "$(jq -er .token view)" --flag "$flagged" Check --flag "$resolved" Confirm --said approved
cmd_choice resolve "$resolved" --said confirmed
mv withdraw-* "$OSRC_JOBS/y/choice-inbox/"
_choice_gate p t1 y || failed withdrawal
message="$(_choices reasons '{}' p t1 y)"
case "$message" in *"decision: Export"*) ;; *) failed resolved_reason ;; esac
case "$message" in *"decision: Index"*|*"decision: Resume"*) failed hidden_reason ;; esac
cmd_choice list --json | jq -e --arg id "$id" --arg f "$flagged" --arg r "$resolved" '
  any(.history[]; .id==$id and .state=="reviewed") and .blocking==[] and
  any(.flagged[]; .id==$f and .flag=="Check") and
  any(.history[]; .id==$r and .state=="resolved")' || failed reviewed
cmd_choice resolve "$flagged" --said confirmed
# Keep the only copy of an irreversible decision through a failed import and gc.
old="$OSRC_JOBS/old"
mkdir -p "$old/choice-inbox" "$OSRC_JOBS/empty/choice-inbox"
echo p/t1 > "$old/task_ref"
echo running > "$old/status"
mkdir old-work
jq --arg wt "$PWD/old-work" '.id="old" | .worktree=$wt' "$OSRC_JOBS/y/meta.json" > "$old/meta.json"
pending="$(cd old-work && OSRC_JOB_DIR="$old" cmd_choice add --choice Purge --undo no)"
echo failed > "$old/status"
echo done > "$OSRC_JOBS/empty/status"
touch -t 202001010000 "$old/status" "$OSRC_JOBS/empty/status"
mv "$OSRC_HOME/rules.sqlite" saved
mkdir "$OSRC_HOME/rules.sqlite"
_choice_finish "$old" || true
test -f "$old/choice-pending/$pending" || failed import_setup
. "$S/lib/cleanup_guard.sh"
for action in remove gc; do
  for marker in choice-inbox/.hidden choice-pending/request choice-overflow choice-inbox choice-pending; do
    job="$OSRC_JOBS/win-$action-${marker%%/*}"
    mkdir -p "$job"
    case "$marker" in
      */*) mkdir -p "$job/${marker%%/*}"; touch "$job/$marker" ;;
      choice-pending) ln -s missing "$job/$marker" ;;
      *) touch "$job/$marker" ;;
    esac
    if OSRC_PLATFORM=windows _osrc_cleanup_guard "$action" "$job"; then failed "windows_$action/$marker"; fi
    [ -e "$job/$marker" ] || [ -L "$job/$marker" ] || failed "lost_$marker"
    if [ -d "$job" ]; then mv "$job" "$scratch/win-$action-${marker//\//-}"; fi
  done
  job="$OSRC_JOBS/win-empty-$action"
  mkdir -p "$job/choice-inbox" "$job/choice-pending"
  OSRC_PLATFORM=windows _osrc_cleanup_guard "$action" "$job" && test ! -d "$job" || failed "windows_empty_$action"
done
for marker in choice-inbox/request choice-overflow; do
  job="$OSRC_JOBS/${marker%%/*}"
  mkdir -p "$job/choice-inbox"
  echo done > "$job/status"
  touch "$job/$marker"
  touch -t 202001010000 "$job/status"
done
bash "$S/outsourcerer.sh" gc --older-than 1
for marker in choice-inbox/request choice-overflow; do
  job="$OSRC_JOBS/${marker%%/*}"
  if [ -f "$job/$marker" ]; then mv "$job" "$scratch/kept-${marker%%/*}"; else failed "$marker"; fi
done
test ! -d "$OSRC_JOBS/empty" || failed gc_control
test -f "$old/choice-pending/$pending" || failed gc_pending
if _choice_gate p t1 z 2>reason; then failed unread_retry; fi
grep -q "Cannot import choice for 'old'" reason || failed missing_import_error
rmdir "$OSRC_HOME/rules.sqlite"
mv saved "$OSRC_HOME/rules.sqlite"
if _choice_gate p t1 z; then failed unreviewed_retry; fi
cmd_choice list --json > view
jq -e --arg id "$pending" 'any(.blocking[]; .id==$id)' view || failed recovered
cmd_choice review --seen "$(jq -er .token view)" --said approved
_choice_gate p t1 z || failed reviewed_retry
mv "$OSRC_JOBS/x" "$scratch/removed"
_choice_gate p t1 z || failed retry
if _choice_gate p t1 y; then failed missing_parent; fi
worker add --choice Drop --undo no
cmd_choice list --json > view
mv "$OSRC_JOBS/y" "$scratch/removed-child"
if _choice_gate p t1 z; then failed old_blocker; fi
echo '{' > "$OSRC_JOBS/z/meta.json"
echo '{}' > "$OSRC_JOBS/z/choice-inbox/broken"
cmd_choice list --json --repo fixture | jq -e 'any(.blocking[]; .job=="z")' || failed unknown
exit "$fail"
