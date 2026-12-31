# shellcheck shell=bash
# land-guards.sh -- what `land` and the done contract check about WHICH work they are looking at:
# the worker's current commit, the commit an attempt started from, and the reviews that must approve.
# Sourced with the other libs; called from factory-land.sh, whose _fl_jq it uses. Functions only.
# bash 3.2 safe, set -u safe.

# _land_worker_head <repo> <worktree> <branch> -> the commit the worker's work is at now: the
# worktree's HEAD, else the branch tip when the worktree is gone. Empty when neither exists.
_land_worker_head() {
  # The .git test matters: a leftover folder inside the repo would answer with the main checkout's HEAD.
  if [ -n "$2" ] && [ -e "$2/.git" ]; then git -C "$2" rev-parse --verify -q HEAD 2>/dev/null; return 0; fi
  [ -n "$1" ] && [ -n "$3" ] && git -C "$1" rev-parse --verify -q "refs/heads/$3^{commit}" 2>/dev/null
  return 0
}

# _land_has_new_work <repo> <task-json> -> rc0 when a landed task's branch holds commits that neither
# its landed commit nor the branch it landed on contains.
_land_has_new_work() {
  local repo="$1" tj="$2" wt now ref
  wt="$(_fl_jq -r '.worktree // ""' <<<"$tj")"
  now="$(_land_worker_head "$repo" "$wt" "$(_fl_jq -r '.branch // ""' <<<"$tj")")"
  [ -n "$now" ] || return 1
  [ -n "$repo" ] || repo="$wt"
  for ref in "$(_fl_jq -r '.landed_sha // ""' <<<"$tj")" "refs/heads/$(_fl_jq -r '.landed_into // ""' <<<"$tj")"; do
    [ -n "$ref" ] && git -C "$repo" merge-base --is-ancestor "$now" "$ref" 2>/dev/null && return 1
  done
  return 0
}

# _land_attempt_start <worktree> <job> <base> -> the commit this job's worktree was created at. A retry
# can start from an earlier attempt's commit, so this may be ahead of the task's base.
_land_attempt_start() {
  local s=""
  [ -f "$OSRC_JOBS/$2/worktree.json" ] && s="$(_fl_jq -r '.base_sha // ""' "$OSRC_JOBS/$2/worktree.json" 2>/dev/null)"
  [ -n "$s" ] && s="$(git -C "$1" rev-parse --verify -q "$s^{commit}" 2>/dev/null)"
  printf '%s' "${s:-$3}"
}

# _land_commit_leftovers <worktree> <job> <start> <base> -> commit work the worker left uncommitted,
# when it made no commit of its own. rc0 = nothing is left behind, rc1 = a retry's work is still
# uncommitted. A retry whose worktree was clean is marked, so files that a later check run creates
# there are never mistaken for the worker's work.
_land_commit_leftovers() {
  local wt="$1" job="$2" start="$3" base="$4" mark="$OSRC_JOBS/$2/left-clean" left
  [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$start" ] || return 0
  [ "$start" != "$base" ] && [ -e "$mark" ] && return 0
  type _osrc_harness_commit >/dev/null 2>&1 && _osrc_harness_commit "$wt" "$job" && return 0
  [ "$start" != "$base" ] || return 0
  left="$(git -C "$wt" status --porcelain 2>/dev/null)" || return 1
  [ -z "$left" ] || return 1
  : > "$mark" 2>/dev/null
  return 0
}

# Every pre-publication check reads a consistent plan, including after the queue wait.
_land_review_refusal() (
  local plan="$1" tid="$2" head="$3" force="$4" rows id state p
  p="$(_osrc_q "$plan")"
  _plan_lock "$plan" || return 1
  trap '_plan_unlock "$plan"' EXIT
  rows="$(_fl_jq -rs --arg t "$tid" '
    . as $all
    | def upstream: . as $s
        | ([$all[] | select(.id as $i | $s | index($i) != null) | (.deps // [])[]] + $s | unique) as $n
        | if $n == $s then $s else ($n | upstream) end;
    [$all[] | select((.land_target // "") == $t) | .id] as $lands
    | $all[] | select(.require_verdict == true and ((.deps // []) | index($t)) != null)
    | select((.deps | unique | upstream) as $u | all($lands[]; . as $l | $u | index($l) == null))
    | [.id, (if .state=="done" or .state=="running" or .state=="verifying" then .state
        elif has("reviewed_head") or has("reviewed_heads") or has("attempt_base")
          or (.attempts // 0)>0 or (.attempt_token // "")!="" or (.claimed_at // 0)>0
          or (.job // "")!="" or ((.jobs // []) | length)>0 then "started"
        else "unclaimed" end)]
    | @tsv' "$(_plan_dir "$plan")"/tasks/t*.json)" || return 1
  while read -r id state; do
    [ -n "$id" ] || continue
    if [ "$state" = unclaimed ]; then
      [ "$force" = 1 ] && continue
      echo "review $id of $tid has not approved it yet. Run it first (outsourcerer plan run --plan $p), or land without the review: outsourcerer land $tid --plan $p --force"
      return 1
    fi
    _review_revisions "$plan" "$id" check "$tid" "$head" || return 1
    if [ "$state" != done ]; then
      echo "review $id does not approve revision $head of $tid yet. Run outsourcerer plan run --plan $p"
      return 1
    fi
  done <<<"$rows"
  return 0
)

_land_reviews_current() {
  local why
  why="$(_land_review_refusal "$@")" || die "land: ${why:-could not check the reviews of $1/$2}"
}
