#!/usr/bin/env bash
set -euo pipefail
S="$(cd "$(dirname "$0")/.." && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
# Codex may write /tmp, and a CI home can sit there, so keep the state folder elsewhere.
base="$(cd "$HOME" && pwd -P)"
case "$base/" in /tmp/*|/private/tmp/*|"$TMPDIR"/*) base=/var/tmp ;; esac
scratch="$(mktemp -d "$base/.choice-inbox.XXXXXXXX")"
scratch="$(cd "$scratch" && pwd -P)"
export HOME="$scratch/home" OSRC_HOME="$scratch/state" TMPDIR="$scratch/tmp"
trap 'chmod u+w "$OSRC_HOME" "$OSRC_HOME/rules.sqlite" 2>/dev/null || true; rm -rf "$scratch"' EXIT
export OSRC_JOB_DIR="$OSRC_HOME/jobs/j1" OSRC_HEARTBEAT_DISABLED=1
box="$OSRC_JOB_DIR/choice-inbox"
mkdir -p "$HOME" "$OSRC_JOB_DIR" "$scratch/work/.git" "$TMPDIR"
cd "$scratch/work"
. "$S/lib/choices.sh"
_RULES_PY="$S/lib/rules.py"
_job_child=1
sflag=(--sandbox read-only)
_choice_codex_dir
[ "${#sflag[@]}" = 2 ]
sflag=(--sandbox workspace-write)
# A state folder in a writable place never stops the job or loses its choices. It prints a note.
granted() {
  [ "${sflag[*]}" = "--sandbox workspace-write --add-dir $box" ] && grep -q 'may be able to change' "$scratch/note" ||
    { echo "FAIL $1"; exit 1; }
  sflag=(--sandbox workspace-write); rmdir "$box"
}
TMPDIR="$scratch" _choice_codex_dir 2>"$scratch/note"; granted 'temp state folder'
cd "$scratch"; _choice_codex_dir 2>"$scratch/note"; granted 'state folder inside the checkout'
# Codex can write only its working folder, so a job started below the checkout root needs the grant.
mkdir "$scratch/.git" "$scratch/sub"; cd "$scratch/sub"
_choice_codex_dir 2>"$scratch/note"; granted 'job in a subfolder of the checkout'
rmdir "$scratch/.git"; cd "$scratch/work"
ln -s "$scratch" "$box"
if _choice_codex_dir 2>/dev/null; then echo 'FAIL linked inbox granted'; exit 1; fi
if TMPDIR="$scratch" _choice_codex_dir 2>/dev/null; then echo 'FAIL linked inbox granted in a temp state folder'; exit 1; fi
[ "${#sflag[@]}" = 2 ]
rm "$box"
_choice_codex_dir
[ "${sflag[*]}" = "--sandbox workspace-write --add-dir $box" ]
echo running > "$OSRC_JOB_DIR/status"
jq -n --arg cwd "$PWD" '{id:"j1",cwd:$cwd}' > "$OSRC_JOB_DIR/meta.json"
cli=(bash "$S/outsourcerer.sh" choice)
"${cli[@]}" list --json > before
record() {
  local reversible
  "${cli[@]}" add --choice Keep --undo no > id
  reversible="$("${cli[@]}" add --choice Temporary --undo yes)"
  "${cli[@]}" withdraw "$reversible"
  test -f "$box/withdraw-$reversible"
}
if [ "${1:-}" = sandbox ]; then
  command -v codex >/dev/null || { echo 'SKIP: codex missing'; exit 0; }
  git init -q
  # codex sandbox spells exec's --add-dir as a writable root.
  codex sandbox -c "sandbox_mode=\"${sflag[1]}\"" \
    -c "sandbox_workspace_write.writable_roots=$(jq -cn --arg box "${sflag[3]}" '[$box]')" \
    -c sandbox_workspace_write.exclude_tmpdir_env_var=true -c sandbox_workspace_write.exclude_slash_tmp=true \
    -- bash -ec '
      if touch "$OSRC_HOME/forbidden" 2>/dev/null; then exit 3; fi
      "$@" for --json "one file" | jq -e "length == 0"
      "$@" add --choice Keep --undo no > id
      reversible="$("$@" add --choice Temporary --undo yes)"
      "$@" withdraw "$reversible"
      test -f "$OSRC_JOB_DIR/choice-inbox/withdraw-$reversible"
    ' worker "${cli[@]}"
else
  chmod 400 "$OSRC_HOME/rules.sqlite"
  chmod 500 "$OSRC_HOME"
  record
  chmod 700 "$OSRC_HOME"
  chmod 600 "$OSRC_HOME/rules.sqlite"
fi
cid="$(cat id)"
cp "$box/$cid" original
echo partial > "$box/.writing-ab12cd34"
_choice_gate "" "" j1 >/dev/null 2>&1 || true
test -f "$box/.writing-ab12cd34"
mkdir -p "$OSRC_JOB_DIR/choice-pending"
echo stranded > "$OSRC_JOB_DIR/choice-pending/.writing-old12345"
echo done > "$OSRC_JOB_DIR/status"
_choice_finish "$OSRC_JOB_DIR" 2>notice
grep -q '.writing-ab12cd34' notice
grep -q stranded "$OSRC_JOB_DIR/choice-incomplete/.writing-old12345"
echo failed > "$OSRC_JOB_DIR/status"
echo second > "$box/.writing-ab12cd34"
_choice_finish "$OSRC_JOB_DIR" 2>notice
grep -q second "$OSRC_JOB_DIR/choice-incomplete/.writing-ab12cd34-"*
grep -q partial "$OSRC_JOB_DIR/choice-incomplete/.writing-ab12cd34"
echo done > "$OSRC_JOB_DIR/status"
test -f "$OSRC_JOB_DIR/choice-incomplete/.writing-ab12cd34"
test -f "$OSRC_JOB_DIR/choices/$cid"
# Replay the crash window between commit and pending file cleanup.
cp original "$OSRC_JOB_DIR/choice-pending/$cid"
"${cli[@]}" list --json | jq -e --arg id "$(cat id)" '[.blocking[].id]==[$id] and .history[0].state=="withdrawn"'
python3 -I - "$OSRC_HOME/rules.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert not db.execute("SELECT 1 FROM sqlite_master WHERE name='choice_views'").fetchone()
PY
bad="$(printf '%032d' 1)"
refused() {
  if _choice_gate '' '' j1 2>reason; then exit 1; fi
  grep -q 'Cannot import choice' reason
  test -e "$OSRC_JOB_DIR/choice-pending/$bad" || test -L "$OSRC_JOB_DIR/choice-pending/$bad"
  mv "$OSRC_JOB_DIR/choice-pending/$bad" "$scratch/$1"
}
jq '.job="other"' original > "$box/$bad"
refused forged
jq --arg secret "sk-$(printf '%020d' 0)" '.choice=$secret' original > "$box/$bad"
refused secret
grep -q 'Possible secret' reason
jq '.choice="sk-\u200b00000000000000000000"' original > "$box/$bad"
refused hidden
grep -q 'Possible secret' reason
ln -s "$PWD/original" "$box/$bad"
refused link
printf '%032769d' 1 > "$box/$bad"
refused oversized
mv "$OSRC_JOB_DIR/choice-pending/"invalid-* "$scratch/oversize-marker"
echo '{' > "$box/$bad"
refused damaged
for ((i=1;i<=65;i++)); do cp original "$box/$(printf '%032d' "$i")"; done
if _choice_gate '' '' j1 2>reason; then exit 1; fi
grep -q 'Too many choices' reason
test -f "$OSRC_JOB_DIR/choice-overflow"
_choices() { exit 1; }
_choice_tick "$OSRC_JOB_DIR"
echo 'PASS: private choice inbox, replay, refused files and limits'
