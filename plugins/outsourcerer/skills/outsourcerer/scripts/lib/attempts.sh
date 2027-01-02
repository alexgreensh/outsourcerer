# lib/attempts.sh -- retries that search, not repeat.
# Sourced by factory-tasks.sh (so also by outsourcerer.sh). Functions only, no side effects. bash 3.2.
#
# Every failed attempt (a `loop verify` attempt, or a factory task attempt that is retried) is kept
# in a small archive: one tab-separated line per attempt with the approach it took, how its check
# did, and the size of its change. Two things read the archive:
#   1. The next brief gets a "Tried already" section listing every earlier approach and result, and
#      asks for a different one, so a retry is a new search step and not a replay.
#   2. The next attempt starts from the BEST earlier attempt (most checks passing, ties to the latest)
#      instead of from scratch: a factory retry branches its worktree from that attempt's commit, a
#      `loop verify --worktree` attempt has its tree reset to that attempt's snapshot when the latest
#      one went backwards.
#
# Archive line fields (tab separated, no tabs or newlines inside a field):
#   n  ref  head  rc  passed  failed  diff  approach  why
# n is the attempt number, ref the job id (factory) or the loop id + attempt, head the commit the
# attempt ended on (empty when there is none), rc the check's exit code (empty when the check never
# ran), passed/failed the counts read from the check output (0 when the output has no counts).

_ATT_MAX_SHOWN=8          # attempts listed in a brief; older ones are summarised by count
_ATT_FIELD_MAX=240        # characters kept per free-text field

# _att_clean [max] < text -> one line: tabs, newlines and CRs folded to spaces, squeezed, cut to max.
_att_clean() {
  local max="${1:-$_ATT_FIELD_MAX}"
  tr '\t\r\n' '   ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-"$max"
}

# _att_counts <check-output-file> -> "<passed> <failed>". Reads the summary forms of the common
# runners: "5 passed"/"5 passing"/"2 failed"/"2 failing" (pytest, jest, vitest, mocha, cargo), and
# else counts per-test lines (go "--- PASS", TAP "ok"/"not ok", "PASS:"/"FAIL:" lines, check marks).
_att_counts() {
  local f="$1" p fl
  [ -f "$f" ] || { echo "0 0"; return 0; }
  p="$(grep -aoE '[0-9]+ (passed|passing)' "$f" 2>/dev/null | awk '{s+=$1} END{print s+0}')"
  fl="$(grep -aoE '[0-9]+ (failed|failing)' "$f" 2>/dev/null | awk '{s+=$1} END{print s+0}')"
  if [ "${p:-0}" -eq 0 ] && [ "${fl:-0}" -eq 0 ]; then
    p="$(grep -acE '^[[:space:]]*(ok([[:space:]]|$)|--- PASS|PASS([:[:space:]]|$)|✓|✔)' "$f" 2>/dev/null)"
    fl="$(grep -acE '^[[:space:]]*(not ok([[:space:]]|$)|--- FAIL|FAIL([:[:space:]]|$)|✗|✘)' "$f" 2>/dev/null)"
  fi
  echo "${p:-0} ${fl:-0}"
}

# _att_approach <delegate-output-file> -> a one-line account of what the attempt did: the last few
# non-empty lines of the worker's final message (where workers summarise), markers dropped.
_att_approach() {
  local f="$1"
  [ -s "$f" ] || { echo "(no account of the approach was left)"; return 0; }
  grep -av '^OSRC::' "$f" 2>/dev/null | grep -a '[^[:space:]]' | tail -n 3 | _att_clean
}

# _att_count <archive> -> number of attempts recorded.
_att_count() { local c=0; [ -f "$1" ] && c="$(grep -c . "$1" 2>/dev/null)"; echo "${c:-0}"; }

# _att_add <archive> <n> <ref> <head> <rc> <passed> <failed> <diff> <approach> <why>
# Appends one attempt. Idempotent on ref: recording the same job twice keeps the first line.
_att_add() {
  local a="$1"; shift
  [ -n "$2" ] && [ -f "$a" ] && awk -F'\t' -v r="$2" '$2 == r {f=1} END{exit !f}' "$a" 2>/dev/null && return 0
  local out="" v i=0 tab=$'\t' nl=$'\n' cr=$'\r'
  for v in "$@"; do   # pure bash, no forks: this runs once per field on every failed attempt
    i=$((i + 1)); v="${v//$tab/ }"; v="${v//$nl/ }"; v="${v//$cr/ }"
    while [ "${v# }" != "$v" ]; do v="${v# }"; done; while [ "${v% }" != "$v" ]; do v="${v% }"; done
    v="${v:0:$_ATT_FIELD_MAX}"
    if [ "$i" = 1 ]; then out="$v"; else out="$out	$v"; fi
  done
  ( umask 077; printf '%s\n' "$out" >> "$a" ) 2>/dev/null
}

# _att_best <archive> -> "<n>\t<head>\t<passed>" for the best attempt that ended on a commit: the most
# checks passing, ties to the latest. Prints nothing (rc 1) when no attempt has a commit.
_att_best() {
  [ -f "$1" ] || return 1
  awk -F'\t' '$3 != "" { if (!seen || $5 + 0 >= best) { best = $5 + 0; line = $1 "\t" $3 "\t" ($5 + 0); seen = 1 } }
              END { if (!seen) exit 1; print line }' "$1"
}

# _att_tried <archive> [start-n] -> the "Tried already" brief section (empty when nothing is recorded).
# start-n marks the attempt the new one starts from.
_att_tried() {
  local a="$1" start="${2:-}" total skip
  total="$(_att_count "$a")"; [ "${total:-0}" -gt 0 ] 2>/dev/null || return 0
  skip=$(( total > _ATT_MAX_SHOWN ? total - _ATT_MAX_SHOWN : 0 ))
  printf '## Tried already\n\n'
  printf 'Earlier attempts at this exact task, each with the approach it took and how the check did. Do NOT resubmit any of these approaches: take a different one, or fix the specific failure an approach left behind.\n\n'
  [ "$skip" -gt 0 ] && printf -- '- (%s older attempt(s) not shown; the full list is in %s)\n' "$skip" "$a"
  awk -F'\t' -v skip="$skip" -v start="$start" 'NR > skip {
      chk = ($4 == "") ? "check did not run" : ("check exit " $4 ", " ($5 + 0) " passed, " ($6 + 0) " failed")
      printf "- Attempt %s%s: %s. Check: %s.", $1, ($1 == start ? " (your starting point)" : ""), $8, chk
      if ($9 != "") printf " Failure: %s.", $9
      if ($7 != "") printf " Change: %s.", $7
      printf "\n" }' "$a"
  printf '\n'
}

# ---------------------------------------------------------------- factory tasks

# _att_task_file <plan> <tid> -> path of the task's attempt archive.
_att_task_file() { printf '%s/attempts.tsv' "$(_task_dir "$1" "$2")"; }

# _att_task_record <plan> <tid> <reason>: archive the task's current (failed) attempt before a retry
# resets it. Reads the job's final message, the check output and exit code from the done contract's
# evidence (only when that evidence is for this job), and the change size from git. Quiet, best effort:
# a missing piece leaves its field empty, never stops the retry.
_att_task_record() {
  local plan="$1" tid="$2" reason="${3:-}" t job head base repo ev erc="" ejob="" cnt diff="" n arch
  t="$(_task_get "$plan" "$tid" 2>/dev/null)" || return 0
  job="$(printf '%s' "$t" | _ft_jq -r '.job // ""')"; [ -n "$job" ] || return 0
  head="$(printf '%s' "$t" | _ft_jq -r '.head_sha // ""')"; base="$(printf '%s' "$t" | _ft_jq -r '.base_sha // ""')"
  repo="$(_ft_jq -r '.repo // ""' "$(_plan_dir "$plan")/plan.json" 2>/dev/null)"
  if [ -z "$head" ] && [ -n "$repo" ]; then
    head="$(git -C "$repo" rev-parse --verify -q "$(printf '%s' "$t" | _ft_jq -r '.branch // ""')^{commit}" 2>/dev/null)"
  fi
  [ -n "$head" ] && [ "$head" = "$base" ] && head=""   # no commits: nothing to start from
  ev="$(_task_dir "$plan" "$tid")/evidence.json"
  if [ -f "$ev" ]; then
    ejob="$(_ft_jq -r '.job // ""' "$ev" 2>/dev/null)"
    [ "$ejob" = "$job" ] && erc="$(_ft_jq -r '.check.rc // "" | tostring' "$ev" 2>/dev/null)"
  fi
  cnt="0 0"; [ -n "$erc" ] && cnt="$(_att_counts "$(_task_dir "$plan" "$tid")/check.out")"
  [ -n "$head" ] && [ -n "$base" ] && [ -n "$repo" ] && diff="$(git -C "$repo" diff --shortstat "$base" "$head" 2>/dev/null)"
  arch="$(_att_task_file "$plan" "$tid")"; n=$(( $(_att_count "$arch") + 1 ))
  _att_add "$arch" "$n" "$job" "$head" "$erc" "${cnt% *}" "${cnt#* }" "$diff" \
    "$(_att_approach "$OSRC_JOBS/$job/last.txt")" "$reason"
}

# _att_task_start <plan> <tid> <repo> <base-sha> -> the commit the next attempt's worktree branches
# from: the best archived attempt's commit when it still exists and is built on <base-sha> (so work
# landed on the base since then is never dropped), else <base-sha> itself.
_att_task_start() {
  local plan="$1" tid="$2" repo="$3" base="$4" b h
  b="$(_att_best "$(_att_task_file "$plan" "$tid")" 2>/dev/null)" || { printf '%s' "$base"; return 0; }
  h="$(printf '%s' "$b" | cut -f2)"
  if [ -n "$repo" ] && [ -n "$base" ] && git -C "$repo" cat-file -e "$h^{commit}" 2>/dev/null &&
     git -C "$repo" merge-base --is-ancestor "$base" "$h" 2>/dev/null; then
    printf '%s' "$h"
  else
    printf '%s' "$base"
  fi
}

# _att_task_brief <plan> <tid> <attempts> <prev-result> <repo> <base-branch> -> the retry sections of
# a task brief: the last failure reason ("Earlier attempt"), every approach tried, and where this
# attempt starts. Prints nothing on a first attempt.
_att_task_brief() {
  local plan="$1" tid="$2" attempts="$3" prev="$4" repo="$5" bb="$6" arch base start b n
  if [ "$attempts" -gt 0 ] 2>/dev/null && [ -n "$prev" ]; then
    printf '## Earlier attempt\n\nA previous attempt at this task did not finish. What went wrong: %s\nAvoid repeating it.\n\n' "$prev"
  fi
  arch="$(_att_task_file "$plan" "$tid")"; [ -s "$arch" ] || return 0
  if [ -n "$repo" ]; then
    [ -n "$bb" ] && base="$(git -C "$repo" rev-parse --verify -q "$bb^{commit}" 2>/dev/null)"
    [ -n "${base:-}" ] || base="$(git -C "$repo" rev-parse --verify -q "HEAD^{commit}" 2>/dev/null)"
    start="$(_att_task_start "$plan" "$tid" "$repo" "${base:-}")"
  fi
  n=""
  if [ -n "${start:-}" ] && [ "$start" != "${base:-}" ] && b="$(_att_best "$arch")"; then n="$(printf '%s' "$b" | cut -f1)"; fi
  _att_tried "$arch" "$n"
  if declare -F _ol_mail_render >/dev/null; then
    _ol_mail_render "$(awk -F'\t' 'END {print $2}' "$arch")" brief
  fi
  [ -n "$n" ] && printf 'Your worktree starts from attempt %s (commit %s), the best so far by checks passing, not from the base. Its commits are already on your branch: keep what works, change what the check says is wrong.\n\n' "$n" "${start:0:12}"
  return 0
}

# ---------------------------------------------------------------- loop verify

# _att_loop_snapshot <worktree> -> a commit holding the worktree's full state (tracked edits and new,
# non-ignored files) on top of its HEAD, written through a private index so the worktree, its index
# and its branch are untouched. Unreferenced on purpose: it lives as long as git keeps loose objects
# (two weeks by default), enough for the loop and a later `loop resume`, and leaves no refs behind.
_att_loop_snapshot() {
  local wt="$1" idx tree c
  local _tb="${TMPDIR:-/tmp}"; idx="$(mktemp "${_tb%/}/osrc-att-idx.XXXXXX" 2>/dev/null)" || return 1
  rm -f "$idx"
  if GIT_INDEX_FILE="$idx" git -C "$wt" read-tree HEAD 2>/dev/null &&
     GIT_INDEX_FILE="$idx" git -C "$wt" add -A 2>/dev/null &&
     tree="$(GIT_INDEX_FILE="$idx" git -C "$wt" write-tree 2>/dev/null)"; then
    c="$(GIT_AUTHOR_NAME=outsourcerer GIT_AUTHOR_EMAIL=outsourcerer@localhost GIT_COMMITTER_NAME=outsourcerer \
         GIT_COMMITTER_EMAIL=outsourcerer@localhost git -C "$wt" commit-tree "$tree" -p HEAD -m 'outsourcerer loop attempt snapshot' 2>/dev/null)"
  fi
  rm -f "$idx"
  [ -n "${c:-}" ] && printf '%s' "$c"
}

# _att_loop_record <ldir> <attempt> <check-rc> <worktree-or-empty>: archive a failed loop attempt.
# With a worktree the attempt is snapshotted (so it can be returned to) and its own change is measured
# against the previous snapshot; without one the change is the working tree against HEAD.
_att_loop_record() {
  local ldir="$1" n="$2" rc="$3" wt="${4:-}" arch="$1/attempts.tsv" head="" prev="" diff="" cnt why
  if [ -n "$wt" ]; then
    head="$(_att_loop_snapshot "$wt")"
    prev="$(awk -F'\t' '$3 != "" {h = $3} END{print h}' "$arch" 2>/dev/null)"
    [ -n "$prev" ] || prev="$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
    [ -n "$head" ] && diff="$(git -C "$wt" diff --shortstat "$prev" "$head" 2>/dev/null)"
  else
    diff="$(git diff --shortstat HEAD 2>/dev/null)"; [ -n "$diff" ] && diff="tree vs HEAD:${diff}"
  fi
  [ "$rc" = 125 ] && rc=""
  cnt="$(_att_counts "$ldir/check-$n.out")"
  why="$(grep -aiE 'fail|error|assert|timed out' "$ldir/check-$n.out" 2>/dev/null | head -1)"
  _att_add "$arch" "$n" "$(basename "$ldir")#$n" "$head" "$rc" "${cnt% *}" "${cnt#* }" "$diff" \
    "$(_att_approach "$ldir/attempt-$n.out")" "$why"
}

# _att_loop_restore <ldir> <attempt> <worktree-or-empty> <check-output> -> the feedback for the next
# attempt. When the latest attempt is not the best one (it passed fewer checks than an earlier
# attempt), a worktree loop's tree is reset to the best attempt's snapshot and that attempt's check
# output becomes the feedback; the choice is written to <ldir>/start. Otherwise prints the output
# unchanged. Never touches a tree that is not the loop's own worktree.
_att_loop_restore() {
  local ldir="$1" n="$2" wt="${3:-}" out="$4" b bn bh
  rm -f "$ldir/start"
  if [ -n "$wt" ] && b="$(_att_best "$ldir/attempts.tsv")"; then
    bn="$(printf '%s' "$b" | cut -f1)"; bh="$(printf '%s' "$b" | cut -f2)"
    if [ "$bn" != "$n" ] && git -C "$wt" cat-file -e "$bh^{commit}" 2>/dev/null &&
       git -C "$wt" reset -q --hard "$bh" 2>/dev/null && git -C "$wt" clean -fdq 2>/dev/null &&
       git -C "$wt" reset -q "$bh^" 2>/dev/null; then
      printf '%s\n' "$bn" > "$ldir/start" 2>/dev/null
      echo "[loop verify] attempt $n passed fewer checks than attempt $bn, so the next attempt starts from attempt $bn's tree." >&2
      cp "$ldir/check-$bn.out" "$ldir/feedback" 2>/dev/null   # a later `loop resume` hands over the same output
      cat "$ldir/check-$bn.out" 2>/dev/null
      return 0
    fi
  fi
  printf '%s' "$out"
}

# _att_loop_prompt <task> <feedback> <ldir> -> the prompt for the next loop attempt: the task, the
# check output to fix, and every approach already tried.
_att_loop_prompt() {
  local task="$1" fb="$2" ldir="$3" start
  printf '%s' "$task"
  [ -n "$fb" ] || return 0
  start="$(cat "$ldir/start" 2>/dev/null)"
  printf '\n\nThe previous attempt did NOT pass the acceptance check. Fix ONLY what the check reports; do not restyle unrelated code.'
  [ -n "$start" ] && printf ' Your working tree was reset to attempt %s, the best so far by checks passing; the output below is from that attempt.' "$start"
  printf ' Acceptance check output:\n%s' "$fb"
  [ -s "$ldir/attempts.tsv" ] && printf '\n\n%s' "$(_att_tried "$ldir/attempts.tsv" "$start")"
  return 0
}
