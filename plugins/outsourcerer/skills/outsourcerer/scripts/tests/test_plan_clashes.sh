#!/usr/bin/env bash
# Real branches, no workers. Count merge-tree attempts separately from the plan events.
. "$(dirname "$0")/lib_scratch.sh" || exit 1
set -eu
src="$(cd "$(dirname "$0")/.." && pwd)/outsourcerer.sh"
tmp="$(mktemp -d "${OSRC_TEST_ROOT:-${TMPDIR%/}}/clashes.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" OSRC_HOME="$tmp/state" GIT_CONFIG_NOSYSTEM=1 OSRC_PLAN_AUTO=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export REAL_GIT="$(command -v git)" LOG="$tmp/tries"
pd="$OSRC_HOME/plans/p"; repo="$tmp/repo"; events="$OSRC_HOME/lanes/events.jsonl"
mkdir -p "$pd/tasks" "$tmp/bin" "$repo"
cd "$repo"
git init -qb base
printf 'a\nb\nc\nd\ne\n' > 'shared file'
git add .; git commit -qm base
git merge-tree --write-tree HEAD HEAD >/dev/null 2>&1 || { echo 'SKIP: no merge-tree --write-tree'; exit 0; }
jq -cn --arg repo "$repo" '{name:"p",repo:$repo,base_branch:"base"}' > "$pd/plan.json"
echo '{"mode":"check"}' > "$pd/auto.json"
build() {
  git checkout -q -B "$1" base
  printf '%s\n' "$2" > "$3"; git add .; git commit -qm "$1"
  jq -cn --arg id "$1" --arg h "$(git rev-parse HEAD)" --arg b "$(git rev-parse base)" \
    '{id:$id,title:$id,plan:"p",shape:"ship",state:"done",deps:[],head_sha:$h,base_sha:$b}' > "$pd/tasks/$1.json"
  git checkout -q base
}
build t1 $'x\nb\nc\nd\ne' 'shared file'
build t2 $'y\nb\nc\nd\ne' 'shared file'
build t3 $'a\nb\nc\nd\nz' 'shared file'
build t4 separate unrelated
cat > "$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
case " $* " in *" merge-tree "*)
  echo "$*" >> "$LOG"
  [ "${UNSUPPORTED:-}" != yes ] || exit 129 ;;
esac
exec "$REAL_GIT" "$@"
EOF
chmod +x "$tmp/bin/git"
export PATH="$tmp/bin:$PATH"
driver() { bash -c 'OSRC_SOURCED=1 . "$0" >/dev/null; "$@"' "$src" "$@"; }
status() { driver cmd_plan status p "$@"; }
observe() { driver _sv_observe_emit plan.p 100 supervise tester; }
count() { jq -s '[.[] | select(.kind=="clash" and .target=="plan.p" and .owner=="tester")] | length' "$events"; }
pass=0; fail=0
check() {
  if [ "$2" = "$3" ]; then echo "PASS: $1"; pass=$((pass+1))
  else echo "FAIL: $1 (got $2, wanted $3)"; fail=$((fail+1)); fi
}
before="$(git show-ref)"
check 'unsupported Git skips silently' "$(UNSUPPORTED=yes status 2>&1 | grep -Eic 'clash:|merge-tree' || true)" 0
: > "$LOG"
report="$(status)"
check 'status identifies both tasks and the path' "$(grep -c 't1.*t2.*shared file' <<<"$report" || true)" 1
for id in t1 t2; do check "status names $id commit" "$(grep -c "$(git rev-parse "$id")" <<<"$report" || true)" 1; done
check 'structured status names only the conflicting pair' "$(status --json | jq -c '[.clashes[]?.files]')" '[["shared file"]]'
check 'status emits no events' "$([ -s "$events" ] && echo yes || echo no)" no
observe; observe
check 'supervise reports the clash once' "$(count)" 1
for sent in "$pd"/clashes/*.sent; do mv "$sent" "$pd/clashes/$(git rev-parse base)-${sent##*/}"; done
observe
check 'a delivery saved with its base still counts' "$(count)" 1
detail="$(jq -r 'select(.kind=="clash") | .detail' "$events")"
check 'event names both builds, commits and file' "$(grep -c "t1.*$(git rev-parse t1).*t2.*$(git rev-parse t2).*shared file" <<<"$detail" || true)" 1
check 'only overlapping pairs tried once, including clean pairs' "$(grep -c . "$LOG" || true)" 3
check 'no ref moved' "$(git show-ref)" "$before"
build t2 $'w\nb\nc\nd\ne' 'shared file'
observe
check 'new commit gets a new alert' "$(count)" 2
check 'only pairs with a new commit recomputed' "$(grep -c . "$LOG" || true)" 5
git commit --allow-empty -qm 'new base'
status >/dev/null
check 'a new base invalidates all three results' "$(grep -c . "$LOG" || true)" 8
observe
check 'a base change does not repeat the warning' "$(count)" 2
git update-ref refs/remotes/origin/base HEAD
for ref in origin/base "$(git rev-parse HEAD)"; do
  jq -cn --arg repo "$repo" --arg b "$ref" '{name:"p",repo:$repo,base_branch:$b}' > "$pd/plan.json"
  check "clashes for $ref" "$(status --json | jq -c '[.clashes[]?.files]')" '[["shared file"]]'
done
jq '.state="running"' "$pd/tasks/t2.json" > "$tmp/task"
mv "$tmp/task" "$pd/tasks/t2.json"
observe
check 'a clean combination and an unfinished task raise no clash' "$(count)" 2
check 'status drops the unfinished pair' "$(status --json | jq -c .clashes)" '[]'
echo "plan clashes: $pass passed, $fail failed"
[ "$fail" = 0 ]
