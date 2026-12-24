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

# _land_reviews_current <plan> <tid> <head> <force> -> dies unless every review of <tid> allows <head>.
# A started review is bound to the commit it was given (reviewed_head) and must have approved this one.
# A review that has not started blocks too, unless forced. Finished reviews from older plans carry no
# reviewed_head and still count; a review that runs after the land step never blocks it.
_land_reviews_current() {
  local plan="$1" tid="$2" head="$3" force="$4" row p
  printf -v p '%q' "$plan"
  row="$(_fl_jq -rs --arg t "$tid" --arg h "$head" --arg force "$force" '
    . as $all
    | def upstream: . as $s
        | ([$all[] | select(.id as $i | $s | index($i) != null) | (.deps // [])[]] + $s | unique) as $n
        | if $n == $s then $s else ($n | upstream) end;
    [$all[] | select((.land_target // "") == $t) | .id] as $lands
    | [$all[] | select(.require_verdict == true and ((.deps // []) | index($t)) != null)
       | if has("reviewed_head") then
           (if .reviewed_head != $h or .state != "done" then "stale \(.id)" else empty end)
         elif .state == "done" or $force == "1" then empty
         elif ((.deps | unique | upstream) as $u | any($lands[]; . as $l | $u | index($l) != null)) then empty
         else "waiting \(.id)" end]
    | .[0] // ""' "$(_plan_dir "$plan")"/tasks/t*.json 2>/dev/null)" \
    || die "land: could not read the tasks of plan $plan to check the reviews of $tid; see: outsourcerer task ls --plan $p"
  case "$row" in
    stale\ *) die "land: review ${row#* } does not approve revision ${head:0:12}; run outsourcerer plan run --plan $p before outsourcerer land $tid --plan $p" ;;
    waiting\ *) die "land: review ${row#* } of $tid has not approved it yet. Run it first (outsourcerer plan run --plan $p), or land without the review: outsourcerer land $tid --plan $p --force" ;;
  esac
  return 0
}
