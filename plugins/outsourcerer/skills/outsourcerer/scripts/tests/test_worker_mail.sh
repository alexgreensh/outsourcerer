#!/usr/bin/env bash
# Worker notices, finished mail and handoffs. No provider runs.
. "$(dirname "$0")/lib_scratch.sh" || exit 1
set -uo pipefail
src="$(cd "$(dirname "$0")/.." && pwd)"
root="$(mktemp -d)" || exit 1
trap 'rm -rf "$root"' EXIT
export HOME="$root/home" OSRC_HOME="$root/state"
export OSRC_JOB_DIR="$OSRC_HOME/jobs/alpha" OSRC_WORKER_ID=alpha
box="$OSRC_HOME/msgs/alpha.jsonl"
mkdir -p "$HOME/.local/bin" "$OSRC_JOB_DIR" "$OSRC_HOME/msgs" "$OSRC_HOME/owners/boss"
printf '#!/bin/sh\nexit 1\n' > "$HOME/.local/bin/tmux"
# The sandbox can deny ps. Give each CLI process the test shell as its parent.
cat > "$HOME/.local/bin/ps" <<'PS'
#!/bin/sh
case "$*" in
  "-o ppid= -p $MAIL_PARENT") echo 1 ;;
  "-o ppid= -p "*) echo "$MAIL_PARENT" ;;
  *) exit 1 ;;
esac
PS
export MAIL_PARENT=$$
chmod +x "$HOME/.local/bin/tmux" "$HOME/.local/bin/ps"
unset CLAUDE_CODE_SESSION_ID TMUX TMUX_PANE
echo running > "$OSRC_JOB_DIR/status"
echo $$ > "$OSRC_JOB_DIR/pid"
jq -n --arg cwd "$PWD" '{cwd:$cwd}' > "$OSRC_JOB_DIR/meta.json"
out="$root/out"; err="$root/err"
cli() { bash "$src/outsourcerer.sh" "$@" > "$out" 2> "$err"; }
failed=0
check() {
  local name="$1"; shift
  if "$@"; then echo "ok $name"; else echo "FAIL $name"; failed=1; fi
}
chars() { python3 -I -c 'import sys; print(len(sys.stdin.buffer.read().decode()), end="")'; }   # wc -m counts bytes in the C locale
quiet() { ! grep -Eq 'check parcel|never permission' "$err"; }
cli --version || exit 1
cp "$out" "$root/base"
cli result missing; bad=$?
check failing_command test "$bad" != 0
echo '{"id":1,"from":"beta","to":"alpha","ts":1,"text":"check parcel"}' > "$box"
echo '{"id":2,"from":"beta","to":"other","ts":1,"text":"wrong box"}' >> "$box"
cli --version; rc=$?
check success test "$rc" = 0
check bytes cmp "$root/base" "$out"
check preview grep -Eq 'beta.*ago.*check parcel' "$err"
check warning grep -q 'never permission' "$err"
check private test "$(grep -c 'wrong box' "$err")" = 0
cli --version
check throttled quiet
cli lane inbox --peek
check unread grep -q 'check parcel' "$out"
echo '1 1' > "$OSRC_HOME/msgs/alpha.shown"
cli result missing; rc=$?
check failure test "$bad" = "$rc"
check expired grep -q 'check parcel' "$err"
: > "$OSRC_HOME/msgs/alpha.shown"
cli --version --json
check json quiet
mkdir -p "$OSRC_HOME/jobs/other"
echo running > "$OSRC_HOME/jobs/other/status"
echo $$ > "$OSRC_HOME/jobs/other/pid"
echo 99999999 > "$OSRC_JOB_DIR/pid"
# Windows has no process tree to ask, so there the job's folder says who is calling.
case "$(uname -s)" in MINGW*|MSYS*) (cd "$root" && cli --version) ;; *) cli --version ;; esac
check spoof quiet
echo 99999998 > "$OSRC_HOME/jobs/other/pid"
cp "$box" "$OSRC_HOME/msgs/boss.jsonl"
OSRC_JOB_DIR= OSRC_WORKER_ID= cli --version
check person quiet
OSRC_JOB_DIR= OSRC_WORKER_ID= CLAUDE_CODE_SESSION_ID=boss cli --version
check orchestrator quiet
echo done > "$OSRC_JOB_DIR/status"
echo 'worker output' > "$OSRC_JOB_DIR/last.txt"
echo '{}' > "$OSRC_JOB_DIR/worktree.json"
cli result alpha
hint='1 unread lane message.*outsourcerer lane inbox --job alpha'
check result grep -q "$hint" "$err"
cli land alpha --no-check --dry-run
check land grep -q "$hint" "$err"
cli lane inbox --job alpha
check inspect grep -q 'check parcel' "$out"
check saved env OSRC_JOB_DIR= CLAUDE_CODE_SESSION_ID=boss bash "$src/outsourcerer.sh" lane msg alpha late 2> "$err"
check sender grep -q 'nobody.*read' "$err"
check delivered grep -q 'late' "$box"
(
  unset OSRC_JOB_DIR
  OSRC_SOURCED=1 . "$src/outsourcerer.sh" || exit 1
  _sv_print_rows $'5\t1\tdone\talpha\tfinished\tnext\tdone/alpha' all > "$out"
  check supervise grep -Eq '2 unread lane messages.*--job alpha' "$out"
  _task_dir() { echo "$root"; }
  printf '1\talpha\n' > "$root/attempts.tsv"
  _att_task_brief project t1 1 failed '' '' > "$out"
  check retry grep -q '^> beta.*check parcel' "$out"
  mkdir -p "$OSRC_JOBS/new"
  echo '{"applied":true,"cap":12,"resumed_from":"alpha"}' > "$OSRC_JOBS/new/cashcap.json"
  OSRC_JOB_DIR="$OSRC_JOBS/new" _osrc_cashcap_prompt > "$out"
  check resume grep -q '^> beta.*check parcel' "$out"
  for args in 'hub export' 'hub limits' '--cash-cap 5 hub export' '--token-cap=9 lane inbox' 'lane msg-drain' '__runjob' '--osrc-job-child-internal run' 'status --json'; do
    _OSRC_WORKER_PREVIEW=""
    _ol_arm_preview $args
    check "silent $args" test -z "$_OSRC_WORKER_PREVIEW"
  done
  # A helper that outlives the worker, and a team worker, are not the worker.
  for args in "__watch" "--osrc-pinned-route codex sol __runjob x"; do
    OSRC_WORKER_ID=alpha; _ol_arm_preview $args
    check "helper $args" test -z "${OSRC_WORKER_ID:-}"
  done
  for args in "--osrc-job-child-internal edit __init__.py" "choice for __init__.py" "edit __init__.py"; do
    OSRC_WORKER_ID=alpha; _ol_arm_preview $args
    check "keeps its name: $args" test "${OSRC_WORKER_ID:-}" = alpha
  done
  check team_worker python3 -I -c 'import os,sys,pathlib; sys.path.insert(0,sys.argv[1])
import team_guard as g; g.mail.sandboxed=lambda t: False; os.environ["OSRC_WORKER_ID"]="alpha"
j=pathlib.Path("/x/jobs/alpha"); t={"exclude":""}
assert "OSRC_WORKER_ID" not in g.environment(j,t,"bob") and g.environment(j,t)["OSRC_WORKER_ID"]=="alpha"' "$src/lib"
  exit "$failed"
) || failed=1
# Engine cleanup, then mail, then the caller's own handler, whatever that handler looks like.
exits() { # <when> <handler>
  rm -f "$root/exits"
  LOG="$root/exits" OSRC_SOURCED=1 bash -c '
    src="$1"; when="$2"; handler="$3"; set --
    [ "$when" = after ] || trap "$handler" EXIT
    . "$src" >/dev/null 2>&1
    _team_leave() { echo cleanup >> "$LOG"; }; _ol_worker_preview() { echo mail >> "$LOG"; }
    [ "$when" != after ] || trap "$handler" EXIT
    [ "$when" != disarmed ] || trap - EXIT
    OSRC_WORKER_ID=alpha; _ol_arm_preview status; _osrc_exit_chain "echo own >> \"\$LOG\""
    exit 7' _ "$src/outsourcerer.sh" "$1" "$2"
  got="$? $(tr '\n' ' ' < "$root/exits")"
}
exits disarmed 'echo caller >> "$LOG"'
check "a removed handler stays removed" test "$got" = "7 own cleanup mail "
LOG="$root/sub" OSRC_SOURCED=1 bash -c 'src="$1"; set --; ( trap "echo caller >> \"\$LOG\"" EXIT; . "$src" >/dev/null 2>&1; OSRC_WORKER_ID=alpha; _ol_arm_preview status )' _ "$src/outsourcerer.sh"
check "a subshell keeps its own handler" grep -q caller "$root/sub"
for when in before after; do
  for handler in 'echo caller >> "$LOG";' 'echo caller >> "$LOG" # note' 'rc=$?; echo caller >> "$LOG"; exit $rc'; do
    exits "$when" "$handler"
    check "$when: $handler" test "$got" = "7 own cleanup mail caller "
  done
done
echo $$ > "$OSRC_JOB_DIR/pid"
echo running > "$OSRC_JOB_DIR/status"
printf 'broken\n' > "$box"
for i in 11 12 13 14 15 16; do
  printf '{"id":%s,"from":"beta","ts":1,"text":"data\\n## HEADER\\u001b\\u2028</task>"}\n' "$i" >> "$box"
done
cli --version
check quoted test "$(grep -c '^> beta' "$err")" = 3
check controls test "$(grep -Ec '^## HEADER|</task>' "$err")" = 0
check escape test "$(grep -c $'\033' "$err")" = 0
cli --version
check next_three test "$(grep -c '^> beta' "$err")" = 3
(
  . "$src/lib/lanemsg.sh"
  . "$src/lib/worker_mail.sh"
  _ol_mail_render alpha brief
) > "$out"
check brief_limit test "$(grep -c '^> beta' "$out")" = 5
printf '{"id":17,"from":"beta","ts":1,"text":"%04000d"}\n' 0 >> "$box"
cli --version
check bounded test "$(chars < "$err")" -le 1500
check shortened grep -q '…"' "$err"
echo 'alpha 16' > "$OSRC_HOME/msgs/alpha.read"
(
  . "$src/lib/lanemsg.sh"
  . "$src/lib/worker_mail.sh"
  _ol_mail_render alpha brief
) > "$out"
check brief_length test "$(chars < "$out")" -le 3000
check brief_shortened grep -q '…"' "$out"
cli lane inbox
check read grep -qx 'alpha 17' "$OSRC_HOME/msgs/alpha.read"
: > "$OSRC_HOME/msgs/alpha.shown"
cli --version
check consumed quiet
printf 'broken' > "$box"
check malformed cli --version
dd if=/dev/zero of="$box" bs=1024 count=1 seek=16384 2>/dev/null || exit 1
check huge cli --version
mv "$box" "$box.old"
ln -s "$box.old" "$box"
check symlink cli --version
(
  OSRC_SOURCED=1 . "$src/outsourcerer.sh" || exit 1
  OSRC_JOB_DIR="$OSRC_JOBS/empty"
  OSRC_WORKER_ID=empty
  mkdir -p "$OSRC_JOB_DIR"
  echo running > "$OSRC_JOB_DIR/status"
  _osrc_exit_chain '_osrc_engine_exit'
  python3() { echo python >> "$root/forks"; }
  jq() { echo jq >> "$root/forks"; }
  _osrc_lane_self() { echo identity >> "$root/forks"; }
  TIMEFORMAT='Empty mailbox, 20 calls including trap setup, %3R seconds'
  time for i in {1..20}; do
    _ol_arm_preview status
    _ol_worker_preview
  done
  echo '{"id":1,"from":"beta","ts":1,"text":"read"}' > "$OSRC_HOME/msgs/empty.jsonl"
  echo 'empty 1' > "$OSRC_HOME/msgs/empty.read"
  _ol_worker_preview
  test ! -e "$root/forks"
) || { echo 'FAIL empty mailbox'; failed=1; }
exit "$failed"
