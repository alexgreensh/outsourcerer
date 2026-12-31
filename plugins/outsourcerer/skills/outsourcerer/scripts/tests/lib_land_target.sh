# Sourced by test_factory_land.sh. Inject failures at the last checkout checks.
lg_target() {
  local orig="$PATH" before out rc fault id n=80
  export REAL_GIT="$(command -v git)" LAND_REPO="$REPO"
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/git" <<'GIT'
#!/usr/bin/env bash
case "$FAULT:$*" in
  synced:*"merge -q --ff-only"*)
    "$REAL_GIT" "$@" && touch "$MARK.synced"
    exit 2 ;;
  reftable:*"rev-parse --show-ref-format"*) echo reftable; exit 0 ;;
  switch:*"diff "*"--diff-filter=A"*)
    if [ "$2" = "$LAND_REPO" ] && [ -f "$MARK" ]; then
      "$REAL_GIT" -C "$2" checkout -q side || exit 2
    fi ;;
  list:*"worktree list"*) echo "cannot enumerate checkouts" >&2; exit 2 ;;
  late:*"worktree list"*)
    if [ -f "$MARK" ]; then echo "late lookup failure" >&2; exit 2; fi ;;
  empty:*"worktree list"*) exit 0 ;;
  common:*"rev-parse --git-common-dir"*)
    if [ -f "$MARK" ]; then echo "cannot locate metadata" >&2; exit 2; fi ;;
  merge:*"merge --no-ff"*) echo "fatal: disk full https://user:secret123@example.org" >&2; exit 2 ;;
esac
case "$*" in *"merge --no-ff"*) touch "$MARK" ;; esac
exec "$REAL_GIT" "$@"
GIT
  chmod +x "$TMP/bin/git"
  for fault in switch common merge list late empty; do
    n=$((n+1)); id="t$n"
    git -C "$REPO" checkout -q main
    before="$(git -C "$REPO" rev-parse main)"
    git -C "$REPO" branch -f side "$before"
    mk_task "$id" ship true; commit_in "$id" "$id.txt" work
    out="$(PATH="$TMP/bin:$orig" MARK="$TMP/$id" FAULT="$fault" drv cmd_land "$id" 2>&1)"; rc=$?
    if [ "$rc" = 0 ] || [ "$(git -C "$REPO" rev-parse main)" != "$before" ] ||
       [ "$(git -C "$REPO" rev-parse side)" != "$before" ]; then
      bad "$fault moved a branch ($out)"; continue
    fi
    case "$fault" in
      switch) [ "$(git -C "$REPO" symbolic-ref --short HEAD)" = side ] ;;
      list) grep -q 'cannot enumerate checkouts' <<<"$out" ;;
      late) grep -q 'late lookup failure' <<<"$out" ;;
      empty) grep -q 'incomplete worktree list' <<<"$out" ;;
      common) grep -qi 'common\|metadata' <<<"$out" ;;
      merge) out="$out $(tfield "$id" .land_error) $(efield "$id" .land) $(cat "$PD/tasks/$id/land-merge.log")"
        [ "$(efield "$id" .land.verdict)" = merge_failed ] && grep -q 'land_failed' "$PD/events.jsonl" &&
          [[ "$out" = *"disk full"* && "$out" != *secret123* && "$out" != *conflict* && "$out" != *rebase* ]] ;;
    esac && ok "land refuses $fault safely" || bad "$fault ($out)"
  done
  echo '{"mode":"check"}' > "$PD/auto.json"
  jq '.state="done" | .land_error="merge failed"' "$PD/tasks/t83.json" > "$TMP/task"
  mv "$TMP/task" "$PD/tasks/t83.json"
  jq '.land.verdict="conflict" | .land.conflicts=[]' "$PD/tasks/t83/evidence.json" > "$TMP/ev"
  mv "$TMP/ev" "$PD/tasks/t83/evidence.json"
  out="$(drv cmd_plan_auto status p)"
  [[ "$out" = *"land t83"* && "$out" != *"rebase"* ]] && ok "empty legacy conflict cannot suggest rebase" || bad "legacy advice ($out)"
  echo '{"mode":"off"}' > "$PD/auto.json"
  lg_interrupted_sync || bad "interrupted checkout recovery"
  git -C "$REPO" branch release
  out="$(drv cmd_land t84 --into release 2>&1)"; rc=$?
  [ "$rc" = 0 ] && git -C "$REPO" cat-file -e release:t84.txt && [ "$before" = "$(git -C "$REPO" rev-parse main)" ] \
    && ok "a confirmed absent checkout allows only the named ref to move" || bad "absent ($out)"
  git -C "$REPO" worktree add -q "$TMP/linked checkout" release
  out="$(drv cmd_land t85 --into release 2>&1)"; rc=$?
  [ "$rc" = 0 ] && [ -f "$TMP/linked checkout/t85.txt" ] && [ -z "$(git -C "$TMP/linked checkout" status --porcelain -uno)" ] \
    && ok "linked checkout, index and branch advance together" || bad "linked ($out)"
  mk_task t87 ship true; commit_in t87 "clash file" worker
  drv _task_update p t87 '.state="done"' >/dev/null
  echo base > "$REPO/clash file"; git -C "$REPO" add "clash file"; git -C "$REPO" commit -qm base
  out="$(drv cmd_land t87 2>&1)"; rc=$?
  [ "$rc" != 0 ] && [ "$(efield t87 .land.verdict)" = conflict ] && [ "$(efield t87 '.land.conflicts[0]')" = "clash file" ] \
    && [[ "$out" = *"conflicts with main in: clash file"* ]] && ok "unmerged path with spaces retained" || bad "conflict ($out)"
  jq 'del(.land_error)' "$PD/tasks/t83.json" > "$TMP/task" && mv "$TMP/task" "$PD/tasks/t83.json"
  echo '{"mode":"check"}' > "$PD/auto.json"
  out="$(drv cmd_plan_auto status p)"
  [[ "$out" = *" rebase main && "*" land t87 --plan p"* ]] && ok "confirmed conflict keeps the plan-specific rebase" || bad "conflict advice ($out)"
}

# A landing that stopped tracking a file, cut short, must not put the old one over yours.
lg_undo_keeps_ignored() {
  local r="$TMP/undo" old new out
  git init -q -b main "$r" && git -C "$r" config user.email t@example.com && git -C "$r" config user.name t || return 1
  mkdir "$r/conf"; echo old > "$r/.env"; echo old > "$r/conf/key"; git -C "$r" add . && git -C "$r" commit -qm one || return 1
  old="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" rm -rq .env conf; printf '.env\nconf\n' > "$r/.gitignore"
  git -C "$r" add .gitignore && git -C "$r" commit -qm two || return 1
  new="$(git -C "$r" rev-parse HEAD)"
  undo() { python3 -I -c 'import runpy,sys; runpy.run_path(sys.argv[1])["sync_checkout"](*sys.argv[2:5], sys.argv[2], undo=True)' "$(dirname "${BASH_SOURCE[0]}")/../lib/git_target.py" "$r" "$old" "$new" 2>&1; }
  echo mine > "$r/.env"
  out="$(undo)" && return 1
  [[ "$out" == *"your file .env is in the way"* ]] && [ "$(cat "$r/.env")" = mine ] || { echo "$out"; return 1; }
  rm "$r/.env"; echo mine > "$r/conf"
  out="$(undo)" && return 1
  [[ "$out" == *"your file conf is in the way"* ]] && [ "$(cat "$r/conf")" = mine ] || { echo "$out"; return 1; }
  rm "$r/conf"
  out="$(undo)" && [ "$(cat "$r/.env" "$r/conf/key" | tr -d '\n')" = oldold ] || { echo "$out"; return 1; }
  ok "undoing a landing never overwrites an ignored file"
  git -C "$r" reset -q --hard && echo a > "$r/Readme.md" && git -C "$r" add Readme.md &&
    git -C "$r" update-index --add --cacheinfo "160000,$old,sub" && git -C "$r" commit -qm three || return 1
  old="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" mv -f Readme.md README.md && git -C "$r" rm -q --cached sub && git -C "$r" commit -qm four || return 1
  new="$(git -C "$r" rev-parse HEAD)"; mkdir -p "$r/sub"; echo x > "$r/sub/x"
  out="$(undo)" && [ "$(ls "$r" | grep -i readme)" = Readme.md ] && [ -f "$r/sub/x" ] || { echo "$out"; return 1; }
  ok "a name that only changed case, or a submodule folder, is not in the way"
}

lg_interrupted_sync() {
  local old out merged
  old="$(git -C "$REPO" rev-parse main)" || return 1
  mk_task t88 ship true; commit_in t88 sync.txt verified
  out="$(PATH="$TMP/bin:$orig" MARK="$TMP/t88" FAULT=reftable drv cmd_land t88 2>&1)" && return 1
  [[ "$out" == *reftable*"temporary HEAD"* ]] && [ ! -e "$REPO/sync.txt" ] &&
    [ "$(git -C "$REPO" rev-parse main)" = "$old" ] || { echo "$out"; return 1; }
  ok "checked-out reftable target explains why sync is unavailable"
  out="$(PATH="$TMP/bin:$orig" MARK="$TMP/t88" FAULT=synced drv cmd_land t88 2>&1)" && return 1
  merged="$(tfield t88 .land_intent.merged_sha)"
  [ -f "$TMP/t88.synced" ] && [ "$(git -C "$REPO" rev-parse main)" = "$old" ] &&
    git -C "$REPO" diff --cached --quiet "$merged" || { echo "$out"; return 1; }
  echo edited > "$REPO/sync.txt"
  out="$(drv cmd_land t88 2>&1)" && return 1
  [ "$(cat "$REPO/sync.txt")" = edited ] && [ "$(git -C "$REPO" rev-parse main)" = "$old" ] || return 1
  git -C "$REPO" add sync.txt
  out="$(drv cmd_land t88 2>&1)" && return 1
  [ "$(git -C "$REPO" show :sync.txt)" = edited ] || return 1
  ok "interrupted landing keeps later unstaged and staged edits"
  git -C "$REPO" checkout "$merged" -- sync.txt || return 1
  lg_undo_keeps_ignored || return 1
  out="$(drv cmd_land t88 2>&1)" || { echo "$out"; return 1; }
  [ "$(tfield t88 .landed)" = true ] && [ "$(git -C "$REPO" show main:sync.txt)" = verified ] &&
    [ -z "$(git -C "$REPO" status --porcelain -uno)" ] || return 1
  ok "a complete sync with no ref move rolls back and lands on retry"
  before="$(git -C "$REPO" rev-parse main)"
}
