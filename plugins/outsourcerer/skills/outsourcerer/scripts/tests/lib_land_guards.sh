# shellcheck shell=bash
# lib_land_guards.sh -- cases for lib/land-guards.sh and its callers, sourced by test_factory_land.sh
# (which owns the sandbox, the repo, mk_task and ok/bad). Task ids start at t60 to stay clear of its own.

# lg_retry_task <tid> <check>: a finished retry whose worktree starts at an earlier attempt's commit.
# Sets LG_START to that commit; the earlier attempt added the file <tid>-old.txt.
lg_retry_task() {
  mk_task "$1" ship "$2"
  commit_in "$1" "$1-old.txt" old
  LG_START="$(git -C "$(wt_of "$1")" rev-parse HEAD)"
  jq --arg s "$LG_START" '.base_sha=$s' "$ST/jobs/j-$1/worktree.json" > "$TMP/lg.json" && mv "$TMP/lg.json" "$ST/jobs/j-$1/worktree.json"
}
lg_review() { # <tid> <deps-json> <state>
  jq -cn --arg id "$1" --argjson d "$2" --arg s "$3" '{id:$id,plan:"p",shape:"scout",state:$s,deps:$d,require_verdict:true}' > "$PD/tasks/$1.json"
}
lg_on_main() { git -C "$REPO" cat-file -e "main:$1" 2>/dev/null; }

lg_land() {
  local out rc m
  mk_task t60 ship true; commit_in t60 lg1.txt a
  drv cmd_land j-t60 --check true >/dev/null 2>&1
  out="$(drv cmd_land j-t60 --check true 2>&1)"; rc=$?
  [ "$rc" = 0 ] && lg_on_main lg1.txt && grep -q 'already contained' <<<"$out" \
    && ok "land again: a job with nothing new is a no-op" || bad "job no-op ($rc $out)"
  commit_in t60 lg2.txt b
  out="$(drv cmd_land j-t60 --check true 2>&1)"; rc=$?
  [ "$rc" = 0 ] && lg_on_main lg2.txt && ok "land again: a commit the job gained since is landed" || bad "job: new commit dropped ($rc $out)"
  commit_in t60 lg3.txt c; m="$(git -C "$REPO" rev-parse main)"
  out="$(drv cmd_land j-t60 --check 'test ! -f lg3.txt' 2>&1)"; rc=$?
  [ "$rc" != 0 ] && [ "$(git -C "$REPO" rev-parse main)" = "$m" ] && ok "land again: the new commit still has to pass the check" || bad "job: gate skipped ($rc $out)"
  mk_task t61 ship true; commit_in t61 lg4.txt a; drv cmd_land t61 >/dev/null 2>&1; commit_in t61 lg5.txt b
  out="$(drv cmd_land t61 2>&1)"; rc=$?
  [ "$rc" = 0 ] && lg_on_main lg5.txt && [ "$(tfield t61 .landed_sha)" = "$(git -C "$REPO" rev-parse main)" ] \
    && ok "land again: a commit a landed task gained since is landed" || bad "task: new commit dropped ($rc $out)"
  mk_task t62 ship true; commit_in t62 lg6.txt a; drv cmd_land j-t62 --check true >/dev/null 2>&1; commit_in t62 lg7.txt b
  git -C "$REPO" merge -q --no-edit outsourcerer/j-t62 >/dev/null 2>&1
  out="$(drv cmd_land j-t62 --check true 2>&1)"; rc=$?
  [ "$rc" != 0 ] && grep -q 'did not get there through land' <<<"$out" \
    && ok "land again: the earlier land does not vouch for a later commit merged by hand" || bad "hand merge accepted ($rc $out)"
}

lg_retry() {
  local out rc
  lg_retry_task t63 ""
  out="$(drv _factory_done_check p t63)"; rc=$?
  [ "$rc" = 1 ] && grep -q 'no commits of its own' <<<"$out" && ok "retry: no work and no check is not done" || bad "idle retry passed ($rc $out)"
  echo junk > "$(wt_of t63)/junk.txt"
  drv _factory_done_check p t63 >/dev/null
  [ "$(git -C "$(wt_of t63)" rev-parse HEAD)" = "$LG_START" ] \
    && ok "retry: a file that appears after the first look is not taken for its work" || bad "late file committed"
  lg_retry_task t64 ""; echo new > "$(wt_of t64)/lg-new.txt"
  out="$(drv _factory_done_check p t64)"; rc=$?
  [ "$rc" = 0 ] && [ "$(git -C "$(wt_of t64)" show HEAD:lg-new.txt 2>/dev/null)" = new ] \
    && ok "retry: uncommitted work is committed and counted" || bad "uncommitted retry work ($rc $out)"
  lg_retry_task t65 ""; commit_in t65 lg-mine.txt a
  out="$(drv _factory_done_check p t65)"; rc=$?
  [ "$rc" = 0 ] && ok "retry: its own commit counts" || bad "retry commit ($rc $out)"
  lg_retry_task t66 "test -f t66-old.txt"
  out="$(drv _factory_done_check p t66)"; rc=$?
  [ "$rc" = 0 ] && ok "retry: a passing check can vouch for the earlier commits" || bad "checked retry ($rc $out)"
  lg_retry_task t67 true; echo x > "$(wt_of t67)/.env"
  out="$(drv _factory_done_check p t67)"; rc=$?
  [ "$rc" = 1 ] && grep -q 'could not be committed safely' <<<"$out" \
    && ok "retry: work that is unsafe to commit is reported, not ignored" || bad "unsafe leftovers ($rc $out)"
}

lg_reviews() {
  local out rc
  mk_task t70 ship true; commit_in t70 lg-r1.txt a; lg_review t71 '["t70"]' todo
  out="$(drv cmd_land t70 2>&1)"; rc=$?
  [ "$rc" != 0 ] && grep -q 'review t71' <<<"$out" && grep -q -- '--force' <<<"$out" && ! lg_on_main lg-r1.txt \
    && ok "review: land is refused before the review starts" || bad "unreviewed land ($rc $out)"
  out="$(drv cmd_land t70 --force 2>&1)"; rc=$?
  lg_on_main lg-r1.txt && ok "review: --force lands without it" || bad "forced land ($rc $out)"
  mk_task t72 ship true; commit_in t72 lg-r2.txt a; lg_review t73 '["t72"]' running
  drv _task_update p t73 '.reviewed_head="other"' >/dev/null
  out="$(drv cmd_land t72 --force 2>&1)"; rc=$?
  [ "$rc" != 0 ] && grep -q 'does not approve revision' <<<"$out" \
    && ok "review: --force does not override a started review" || bad "force skipped a started review ($rc $out)"
  mk_task t74 ship true; commit_in t74 lg-r3.txt a; lg_review t75 '["t74"]' "done"
  out="$(drv cmd_land t74 2>&1)"; rc=$?
  [ "$rc" != 0 ] && grep -qi 'fresh review' <<<"$out" && ! lg_on_main lg-r3.txt \
    && ok "review: a finished review without a commit needs a fresh review" || bad "older review ($rc $out)"
  mk_task t76 ship true; commit_in t76 lg-r4.txt a
  jq -cn '{id:"t77",plan:"p",shape:"scout",state:"running",deps:["t76"],land_target:"t76"}' > "$PD/tasks/t77.json"
  jq -cn '{id:"t78",plan:"p",shape:"scout",state:"todo",deps:["t77"]}' > "$PD/tasks/t78.json"
  lg_review t79 '["t76","t78"]' todo
  out="$(drv cmd_land t76 2>&1)"; rc=$?
  [ "$rc" = 0 ] && ok "review: one that runs after the land step does not block it" || bad "post-land review blocks ($rc $out)"
  lg_review_pair || bad "review pair setup failed"
}

lg_review_pair() {
  local a b next lk pid n=0 out rc
  mk_task t83 ship true; commit_in t83 lg-a.txt a
  mk_task t81 ship true; commit_in t81 lg-b.txt b
  a="$(git -C "$(wt_of t83)" rev-parse HEAD)"
  b="$(git -C "$(wt_of t81)" rev-parse HEAD)"
  drv _task_update p t83 '.state="done" | .head_sha=$h' --arg h "$a" || return 1
  drv _task_update p t81 '.state="done" | .head_sha=$h' --arg h "$b" || return 1
  lg_review t82 '["t83","t81"]' done
  drv _task_update p t82 '.reviewed_heads={t83:$a,t81:$b}' --arg a "$a" --arg b "$b" || return 1

  # Hold the real merge queue until the first review check has passed.
  lk="$(drv _land_lock_dir "$REPO")" || return 1
  mkdir -p "$lk" || return 1
  printf '%s %s\n' "$$" "$(drv _pid_start_identity "$$")" > "$lk/owner"
  OSRC_LAND_LOCK_WAIT=60 drv cmd_land t83 --plan p > "$TMP/review-wait" 2>&1 & pid=$!
  until grep -q 'waiting in the merge queue' "$TMP/review-wait"; do
    kill -0 "$pid" 2>/dev/null && [ "$n" -lt 600 ] || break
    sleep 0.1; n=$((n+1))
  done
  commit_in t81 lg-b.txt replacement
  next="$(git -C "$(wt_of t81)" rev-parse HEAD)"
  rm -f "$lk/owner"; rmdir "$lk"
  wait "$pid"; rc=$?; out="$(cat "$TMP/review-wait")"
  [ "$rc" != 0 ] && [[ "$out" == *"waiting in the merge queue"*t81*"$b"*"$next"*"outsourcerer plan run --plan p"* ]] \
    && ! lg_on_main lg-a.txt && ok "review: a sibling moved while landing waited" || bad "queue review ($rc $out)"

  drv _task_update p t81 '.head_sha=$h' --arg h "$next" || return 1
  drv _task_update p t82 '.reviewed_heads.t81=$h' --arg h "$next" || return 1
  out="$(drv cmd_land t83 --plan p 2>&1 && drv cmd_land t81 --plan p 2>&1)"; rc=$?
  [ "$rc" = 0 ] && lg_on_main lg-a.txt && lg_on_main lg-b.txt \
    && ok "review: both builds land when their commits match" || bad "matching pair ($rc $out)"
}

lg_time() {
  local c now e d base
  for c in +010h:36000 +08m:480 +2h:7200 +0s:0; do
    now="$(date +%s)"; e="$(drv _task_deadline "${c%%:*}" 2>/dev/null)"; e="${e%% *}"; d=$(( ${e:-0} - now - ${c#*:} ))
    [ "$d" -ge 0 ] && [ "$d" -le 30 ] && ok "deadline: ${c%%:*} is ${c#*:}s" || bad "deadline ${c%%:*} (off by $d)"
  done
  lg_retry_task t80 true; base="$(tfield t80 .base_sha)"
  drv _task_update p t80 '.job="" | .jobs=[] | .attempt_token="k"' >/dev/null
  drv _task_adopt_job p t80 j-t80 k >/dev/null 2>&1
  # The secret scan covers base..head, so a base moved up to the retry's start would skip commits.
  [ "$(tfield t80 .job)" = j-t80 ] && [ "$(tfield t80 .base_sha)" = "$base" ] \
    && ok "recovered launch: keeps the task's base" || bad "base lost on recovery"
}
