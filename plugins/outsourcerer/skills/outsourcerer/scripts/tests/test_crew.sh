#!/usr/bin/env bash
# test_crew.sh -- the crew transaction (lib/crew.sh), driven through the real `crew` command in temp
# git repos. Only the worker launch is replaced: a stub writes the jobs, worktrees and commits a real
# fanout would leave. No network, no model calls.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }

TMP="$(mktemp -d "${TMPDIR%/}/osrc-crew.XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
export GIT_CEILING_DIRECTORIES="$TMP" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
t()   { local m="$1"; shift; if "$@"; then ok "$m"; else bad "$m"; fi; }
not() { ! "$@"; }

cat > "$TMP/driver.sh" <<DRV
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
# worker <n> <status> <commands run inside its worktree>
worker() {
  local jid="w\$1" wt; wt="\$REPO/.outsourcerer/worktrees/w\$1"
  mkdir -p "\$OSRC_JOBS/\$jid"; echo "\$2" > "\$OSRC_JOBS/\$jid/status"
  git -C "\$REPO" worktree add -q -b "outsourcerer/\$jid" "\$wt" "\$OSRC_WORKTREE_BASE" >/dev/null 2>&1
  jq -cn --arg p "\$wt" --arg b "outsourcerer/\$jid" --arg s "\$OSRC_WORKTREE_BASE" '{path:\$p,branch:\$b,base_sha:\$s,head_sha:\$s,dirty:false,ahead:0}' > "\$OSRC_JOBS/\$jid/worktree.json"
  echo '{"lane":"cc","model":"m"}' > "\$OSRC_JOBS/\$jid/meta.json"
  ( cd "\$wt" && eval "\$3" ) >/dev/null 2>&1
  printf '%s\ttask-%02d\n' "\$jid" "\$1" >> "\$OSRC_HOME/fanout/fanout-t/members.tsv"
}
cmd_fanout() { mkdir -p "\$OSRC_HOME/fanout/fanout-t"; workers; echo fanout-t; }
. "\$SCENARIO"
"\$@"
DRV

# scenario <name> : fresh repo + state; the scenario file (workers and overrides) comes on stdin.
scenario() {
  REPO="$TMP/$1/repo"; ST="$TMP/$1/state"; SCENARIO="$TMP/$1/scenario.sh"; export REPO SCENARIO
  mkdir -p "$REPO" "$ST/jobs"; cat > "$SCENARIO"
  git -C "$REPO" init -q; git -C "$REPO" checkout -q -b main 2>/dev/null
  printf 'one\n' > "$REPO/base.txt"; printf 'local.cfg\n*.private\n' > "$REPO/.gitignore"
  git -C "$REPO" add -A; git -C "$REPO" commit -qm init; BASE_SHA="$(git -C "$REPO" rev-parse HEAD)"
}
run_crew() { ( cd "$REPO" && OSRC_POLL=1 OSRC_HOME="$ST" bash "$TMP/driver.sh" cmd_crew --check "$1" -- a b c d e f g ) > "$ST/out" 2>&1; }
on_main() { git -C "$REPO" cat-file -e "main:$1" 2>/dev/null; }
wt()      { printf '%s/.outsourcerer/worktrees/w%s' "$REPO" "$1"; }
branch()  { git -C "$REPO" rev-parse -q --verify "refs/heads/outsourcerer/w$1" >/dev/null; }
said()    { grep -qF -- "$1" "$ST/out"; }
content() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }

scenario reused <<'SC'
reused() {
  mkdir -p "$OSRC_HOME/fanout/fanout-t"
  OSRC_WORKTREE_BASE="$1" worker 1 done 'git checkout -qb replacement'
  git -C "$REPO" checkout -q outsourcerer/w1 || return 2
  _crew_remove_worker "$REPO" w1 "$1"
}
SC
OSRC_HOME="$ST" bash "$TMP/driver.sh" reused "$BASE_SHA"
t "the caller still has the worker branch checked out" test "$(git -C "$REPO" symbolic-ref HEAD)" = refs/heads/outsourcerer/w1
t "cleanup preserves the worker branch in a different checkout" branch 1
t "cleanup leaves a switched checkout alone" test -d "$(wt 1)"

# ---- 1. What is integrated, and what cleanup may remove ----
scenario mixed <<'SC'
c() { echo "$1" > "$1"; git add -f "$1"; git commit -qm "$1"; }
workers() {
  worker 1 done    'c a.txt; echo more >> a.txt; echo keep > notes.txt'
  worker 2 done    'c b.txt'
  worker 3 done    'c bad.txt'
  worker 4 failed  'c half.txt'
  worker 5 'done?' 'c d.txt; echo mine > draft.private'
  worker 6 done    'git checkout -q --detach; c detached.txt'
  worker 7 blocked 'c asked.txt'
  worker 8 done 'c withheld.txt'
  mkdir -p "$OSRC_JOBS/w8/choice-inbox"
  echo '{' > "$OSRC_JOBS/w8/choice-inbox/bad"
}
SC
run_crew 'echo x > check-report.xml; [ ! -f bad.txt ]'
t "finished workers are promoted (done and done?)" eval 'on_main a.txt && on_main b.txt && on_main d.txt'
t "a failed worker's partial commit is not promoted" not on_main half.txt
t "a blocked worker's commit is not promoted" not on_main asked.txt
t "choice refusal preserves the worker and excludes its code" eval '! on_main withheld.txt && branch 8 && test -f "$(wt 8)/withheld.txt"'
t "a worker that breaks the check is not promoted" not on_main bad.txt
t "a file the check wrote is not committed" not on_main check-report.xml
t "accepted worker: its uncommitted new file survives" content "$(wt 1)/notes.txt" keep
t "accepted worker: its uncommitted edit survives" content "$(wt 1)/a.txt" "a.txt
more"
t "accepted worker: crew says the uncommitted part is not included" said 'UNCOMMITTED changes, which are NOT included'
t "accepted worker: its unsaved git-ignored file survives" content "$(wt 5)/draft.private" mine
t "accepted worker with nothing unsaved is removed, worktree and branch" eval '[ ! -e "$(wt 2)" ] && ! branch 2'
t "reverted worker: branch kept" branch 3
t "failed worker: branch and worktree kept" eval 'branch 4 && [ -f "$(wt 4)/half.txt" ]'
t "worker that committed on a detached HEAD: worktree kept" test -f "$(wt 6)/detached.txt"
t "the caller's checkout ends clean" test -z "$(git -C "$REPO" status --porcelain -uno)"

# ---- 2. A check that stages, commits and switches branches changes nothing ----
scenario meddler <<'SC'
workers() {
  worker 1 done 'echo a > a.txt; git add a.txt; git commit -qm a'
  worker 2 done 'echo b > b.txt; git add b.txt; git commit -qm b'
}
SC
run_crew 'echo g > gen.txt; echo z >> base.txt; git add -A; git commit -qm gen; git checkout -q -B elsewhere; echo s > staged.txt; git add staged.txt'
t "meddling check: both workers are promoted" eval 'on_main a.txt && on_main b.txt'
t "meddling check: nothing it committed or staged is promoted" eval '! on_main gen.txt && ! on_main staged.txt'
t "meddling check: its edit to a tracked file is not promoted" test "$(git -C "$REPO" show main:base.txt)" = one

# ---- 3. Promotion never overwrites the caller's ignored or untracked files ----
scenario collide <<'SC'
workers() { worker 1 done 'echo theirs > local.cfg; git add -f local.cfg; git commit -qm cfg'; }
SC
printf 'mine\n' > "$REPO/local.cfg"
run_crew true
t "ignored file: the caller's copy is untouched" content "$REPO/local.cfg" mine
t "ignored file: promotion is refused" test "$(git -C "$REPO" rev-parse main)" = "$BASE_SHA"
t "ignored file: the refusal names it" said 'in your checkout: local.cfg'
t "ignored file: the integrated work is kept on a branch" test -n "$(git -C "$REPO" branch --list 'outsourcerer/crew-*-int')"

# The same collision, unseen by the first look (the file appeared after it): git itself refuses.
scenario collide_late <<'SC'
workers() { worker 1 done 'echo theirs > local.cfg; git add -f local.cfg; git commit -qm cfg'; }
_land_untracked_collisions() { return 0; }
SC
printf 'mine\n' > "$REPO/local.cfg"
run_crew true
t "ignored file created after the first look: still untouched" content "$REPO/local.cfg" mine

# ---- 4. A staged delta the scan cannot read is blocked, never read as clean ----
scenario unreadable <<'SC'
workers() { worker 1 done 'echo a > a.txt; git add a.txt; git commit -qm a'; }
git() { case " $* " in *" --cached --text "*) return 128 ;; esac; command git "$@"; }
SC
run_crew true
t "unreadable scan: the worker is not promoted" not on_main a.txt
t "unreadable scan: its branch is kept" branch 1
t "unreadable scan: crew says why" said 'the secret scan could not read the staged delta'

scenario switch_late <<'SC'
workers() { worker 1 done 'echo a > a.txt; git add a.txt; git commit -qm a'; }
_land_untracked_collisions() { git -C "$1" checkout -qb side; }
SC
run_crew true
t "late branch switch leaves the other branch alone" test "$(git -C "$REPO" rev-parse side)" = "$BASE_SHA"
t "late branch switch preserves integration" test -n "$(git -C "$REPO" branch --list 'outsourcerer/crew-*-int')"

scenario merge_error <<'SC'
workers() { worker 1 done 'echo a > a.txt; git add a.txt; git commit -qm a'; }
git() {
  case " $* " in *" merge --squash "*) echo 'fatal: disk full token=secret123' >&2; return 128 ;; esac
  command git "$@"
}
SC
run_crew true
t "failed squash keeps git's reason" said 'disk full'
t "failed squash hides tokens" not said secret123
t "failed squash without unmerged files is not a conflict" not said 'MERGE CONFLICT'
t "failed squash keeps the worker" branch 1

scenario planted <<'SC'
workers() { worker 1 done 'printf "k=gh%s_%s\n" p AAAAAAAAAAAAAAAAAAAAAAAAAAAA > k.txt; git add k.txt; git commit -qm k'; }
SC
run_crew true
t "planted key: the worker is not promoted" not on_main k.txt
t "planted key: its branch is kept" branch 1

# ---- 5. Helpers fail closed outside a repository ----
mkdir -p "$TMP/norepo"
rc=0; OSRC_HOME="$ST" bash "$TMP/driver.sh" _crew_worktree_clean "$TMP/norepo" || rc=$?
t "a status git cannot read is not clean" test "$rc" = 1

echo
echo "test_crew: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
