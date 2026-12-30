#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_plumbing_lanes_plans.sh -- four pieces of plan/lane plumbing, all with fake CLIs:
#   1. a ship task's headless Devin worker launches on the smart rung so it can run its own tests,
#      falls back once when the installed devin refuses that mode, and `task add` warns for lanes
#      that cannot run a command;
#   2. every lane / vehicle name the plan and job layer prints is accepted as --provider (one alias
#      table), including `session start --provider gmnative`;
#   3. `plan start` reruns with more lines appended (several tasks added at once) instead of
#      refusing every line that carries options;
#   4. the current plan is kept per owner, so `plan new` in one session does not retarget another
#      session's plain `task ...` commands.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "SKIP: git not installed"; exit 0; }

TMP="$(mktemp -d "${TMPDIR%/}/test-plumbing.XXXXXX")"; TMP="$(cd "$TMP" && pwd -P)"
export GIT_CEILING_DIRECTORIES="$(dirname "$TMP")"
export HOME="$TMP/home" OSRC_HOME="$TMP/state"; mkdir -p "$HOME" "$OSRC_HOME/disk-policy" "$TMP/bin"
trap "${KEEP_TMP:+:} rm -rf \"\$TMP\"" EXIT
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
export OSRC_FLEET_SUPERVISION=0 OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_DISK_PAUSE_GB=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset CLAUDE_CODE_SESSION_ID OSRC_PLAN_OWNER OSRC_TASK_SHAPE OSRC_TASK_CHECK_PERM
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
O() { bash "$SRC" "$@"; }

# ---------------------------------------------------------------- 0. the new libs parse everywhere
# bash -n under each bash on hand (OSRC_TEST_BASH and /bin/bash when set/present), plus a static
# check bash 4+ cannot do: before 4.0 a `$(case ...)` ends at the first bare `pattern)`, so every
# pattern inside a command-substituted case must use the `(pattern)` form.
for f in "$HERE"/../lib/task-perm.sh "$HERE"/../lib/plan-current.sh "$HERE"/../lib/provider-alias.sh; do
  n="$(basename "$f")"
  for b in bash ${OSRC_TEST_BASH:-} /bin/bash; do
    command -v "$b" >/dev/null 2>&1 || [ -x "$b" ] || continue
    "$b" -n "$f" 2>"$TMP/syn.err" && ok "$b -n $n" || bad "$b -n $n: $(head -2 "$TMP/syn.err")"
  done
  bare="$(awk '
    /\$\(case[ \t]/ { inc = 1; if ($0 ~ /esac/) inc = 0; next }
    inc && /^[ \t]*esac/ { inc = 0; next }
    inc { l = $0; sub(/^[ \t]+/, "", l); if (l != "" && l !~ /^[(#]/ && l ~ /^[^ \t]*\)/) print NR": "l }
  ' "$f")"
  [ -z "$bare" ] && ok "$n: every \$(case ...) pattern uses the (pattern) form" || bad "$n: bare pattern in \$(case ...), bash 3.2 ends the substitution there: $bare"
done

# Fake devin: answers `auth status`, records every other argv (one line per call) and, when
# DEVIN_REFUSE_MODE names a mode, fails that call the way clap reports a bad value.
cat > "$TMP/bin/devin" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && { echo "Logged in"; exit 0; }
case " $* " in *" -p "*) printf '%s\n' "$*" >> "$DEVIN_ARGV" ;; *) exit 0 ;; esac
prev=""
for a in "$@"; do
  if [ "$prev" = --permission-mode ] && [ -n "${DEVIN_REFUSE_MODE:-}" ] && [ "$a" = "$DEVIN_REFUSE_MODE" ]; then
    echo "error: invalid value '$a' for '--permission-mode <MODE>'" >&2; exit 2
  fi
  prev="$a"
done
echo done
EOF
chmod +x "$TMP/bin/devin"
export PATH="$TMP/bin:$PATH" DEVIN_ARGV="$TMP/devin.argv"

# ---------------------------------------------------------------- 1. Devin ship tasks run tests
DLIB="$TMP/delegate.sh"
ln -s "$HERE/../lib" "$TMP/lib"   # the copy looks for lib/ beside itself
sed '/^[[:space:]]*main "\$@"[[:space:]]*$/d' "$SRC" > "$TMP/osrc-src.sh"
cat > "$DLIB" <<EOF
OUTSOURCERER_DEPTH=0; source "$TMP/osrc-src.sh" >/dev/null 2>&1
for m in "$HERE"/../lib/*.sh; do [ -r "\$m" ] && . "\$m"; done
PROVIDER=devin
EOF
dv_mode() {   # <env assignments...> -> the --permission-mode of the last devin call (nothing on no call)
  : > "$DEVIN_ARGV"
  env "$@" bash -c ". '$DLIB'; OSRC_SPEND_OK=1 OSRC_DEVIN_EDIT_NOTE=0 delegate accept-edits '' -m swe 'fix it' " > "$TMP/dv.out" 2>&1
  tail -1 "$DEVIN_ARGV" | sed -n 's/.*--permission-mode \([^ ]*\).*/\1/p'
}
got="$(dv_mode OSRC_JOB_TASK_SHAPE=ship)"
[ "$got" = smart ] && ok "ship task: headless devin edit launches with --permission-mode smart" \
  || bad "ship task: devin got --permission-mode '${got:-<none>}' (want smart): $(tail -3 "$TMP/dv.out")"
got="$(dv_mode OSRC_JOB_TASK_SHAPE=scout)"
[ "$got" = accept-edits ] && ok "no ship task: plain edit keeps accept-edits" || bad "plain edit got '$got'"
got="$(dv_mode X=1)"
[ "$got" = accept-edits ] && ok "outside a plan: edit keeps accept-edits" || bad "outside a plan got '$got'"
got="$(dv_mode OSRC_JOB_TASK_SHAPE=ship OSRC_TASK_CHECK_PERM=off)"
[ "$got" = accept-edits ] && ok "OSRC_TASK_CHECK_PERM=off keeps accept-edits" || bad "CHECK_PERM=off got '$got'"
got="$(dv_mode OSRC_JOB_TASK_SHAPE=ship DEVIN_REFUSE_MODE=smart)"
calls="$(grep -c -- '^--model' "$DEVIN_ARGV")"
if [ "$got" = accept-edits ] && [ "$calls" = 2 ] && grep -q "refused --permission-mode smart" "$TMP/dv.out"; then
  ok "a devin that refuses smart: says so and runs once more on accept-edits"
else bad "refused smart: calls=$calls last=$got out=$(tail -3 "$TMP/dv.out")"; fi
head -1 "$DEVIN_ARGV" | grep -- '--permission-mode smart' >/dev/null && ok "the refused first try really asked for smart" || bad "first try: $(head -1 "$DEVIN_ARGV")"
# A real failure (not a refused mode) is not retried, even when stderr mentions model, permission,
# mode or the word smart, and even when it ends with the usage exit code.
cat > "$TMP/bin/devin-fail" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && { echo "Logged in"; exit 0; }
case " $* " in *" -p "*) ;; *) exit 0 ;; esac
printf '%s\n' "$*" >> "$DEVIN_ARGV"; printf '%s\n' "$DEVIN_ERR" >&2; exit "${DEVIN_RC:-1}"
EOF
chmod +x "$TMP/bin/devin-fail"; mkdir -p "$TMP/bin2"; cp "$TMP/bin/devin-fail" "$TMP/bin2/devin"
for rc in 1 2; do
  for e in "Error: unsupported model 'glm-9'" "pytest: error: unknown marker 'slow' in strict mode" \
           "rm: cannot remove x: Invalid argument (permission denied)" \
           "FAILED tests/test_smart.py::test_x - ValueError: invalid literal"; do
    : > "$DEVIN_ARGV"
    DEVIN_ERR="$e" DEVIN_RC=$rc PATH="$TMP/bin2:$PATH" OSRC_JOB_TASK_SHAPE=ship bash -c ". '$DLIB'; OSRC_SPEND_OK=1 delegate accept-edits '' -m swe 'fix it'" > "$TMP/dv.out" 2>&1
    [ "$(grep -c -- '^--model' "$DEVIN_ARGV")" = 1 ] && ok "a worker failure (rc=$rc, '$e') is not relaunched" || bad "worker failure relaunched (rc=$rc, '$e'): $(cat "$DEVIN_ARGV")"
  done
done
# The argument error alone is not enough: it must come with the usage exit code.
printf "error: invalid value 'smart' for '--permission-mode <MODE>'\n" > "$TMP/refused.err"
bash -c ". '$DLIB'; _osrc_dv_mode_refused '$TMP/refused.err' smart 2" && ok "the argument error with rc 2 counts as a refused mode" || bad "argument error with rc 2 not recognised"
bash -c ". '$DLIB'; _osrc_dv_mode_refused '$TMP/refused.err' smart 1" && bad "argument error with rc 1 counted as a refused mode" || ok "the argument error with a non-usage rc is not a refused mode"
# The worker devin itself must not inherit the ship marker (its own nested calls are not this task).
cat > "$TMP/bin2/devin" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && { echo "Logged in"; exit 0; }
case " $* " in *" -p "*) ;; *) exit 0 ;; esac
printf 'shape=%s%s%s\n' "${OSRC_TASK_SHAPE:-}" "${OSRC_JOB_TASK_SHAPE:-}" "${_OSRC_TASK_SHAPE:-}" >> "$DEVIN_ARGV"; echo ok
EOF
chmod +x "$TMP/bin2/devin"; : > "$DEVIN_ARGV"
PATH="$TMP/bin2:$PATH" OSRC_JOB_TASK_SHAPE=ship bash -c ". '$DLIB'; OSRC_SPEND_OK=1 delegate accept-edits '' -m swe 'fix it'" > "$TMP/dv.out" 2>&1
[ "$(cat "$DEVIN_ARGV")" = "shape=" ] && ok "the devin worker does not inherit OSRC_TASK_SHAPE" || bad "worker env: $(cat "$DEVIN_ARGV")"
# A nested call that finds OSRC_TASK_SHAPE=ship in its environment (what a worker on any lane
# inherited before run_job dropped it) is not the plan's ship task: it keeps accept-edits.
got="$(dv_mode OSRC_TASK_SHAPE=ship)"
[ "$got" = accept-edits ] && ok "a stray OSRC_TASK_SHAPE=ship in the environment does not raise the mode" || bad "stray OSRC_TASK_SHAPE=ship got '$got'"
# The job child keeps the shape in a variable it never exports.
v="$(OSRC_JOB_TASK_SHAPE=ship bash -c ". '$DLIB'; . '$HERE/../lib/task-perm.sh'; printf '%s|' \"\${_OSRC_TASK_SHAPE:-}\"; env | grep -c 'TASK_SHAPE='" 2>/dev/null)"
[ "$v" = "ship|0" ] && ok "the job child reads the shape once, keeps it across a re-source, exports none of it" || bad "job child shape/env: $v"

# End to end through run_job: a ship job on a non-Devin lane (droid) whose worker calls
# outsourcerer on the Devin lane. The worker sees no shape and cannot re-delegate.
# A Devin ship job itself still runs on smart.
E2E="$TMP/e2e"; mkdir -p "$E2E/bin"
git -C "$E2E" init -q 2>/dev/null; echo a > "$E2E/a"; git -C "$E2E" add a; git -C "$E2E" commit -q -m i
for b in droid devin; do cat > "$E2E/bin/$b" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = auth ] && { echo "Logged in"; exit 0; }
case "$*" in *outer*|*nested*) ;; *) exit 0 ;; esac
m=""; p=""; for a in "$@"; do [ "$p" = --permission-mode ] && m="$a"; p="$a"; done
printf '%s mode=%s env=%s%s%s\n' "$(basename "$0")" "$m" "${OSRC_TASK_SHAPE:-}" "${OSRC_JOB_TASK_SHAPE:-}" "${_OSRC_TASK_SHAPE:-}" >> "$E2E_LOG"
case "$*" in *outer*) bash "$NESTED_SRC" --provider devin --spend-ok --cloud-ack edit -m swe 'nested' </dev/null >> "$E2E_LOG.nested" 2>&1; : > "$E2E_LOG.fin" ;; esac
echo done
EOF
chmod +x "$E2E/bin/$b"; done
# NEW-1: the wait ends on the worker's own handshake (e2e.log.fin, written after its nested call
# returned), not on a line count, so a slow run's late nested line can no longer land in the next
# case's freshly truncated log. Its ceiling is a hang guard, measured: the old 30 s plus four engine
# starts (bg launch, job runner, worker, nested call) at this host's speed right now. A bare
# `outsourcerer.sh --version` took 8 s at load 80+; on an idle host the ceiling stays ~31 s.
_t0=$(date +%s); bash "$SRC" --version >/dev/null 2>&1; E2E_START=$(( $(date +%s) - _t0 ))
e2e() {   # <provider> -> the worker log once the worker's nested call has returned (or the ceiling)
  : > "$TMP/e2e.log"; rm -f "$TMP/e2e.log.fin"
  (cd "$E2E" && PATH="$E2E/bin:$PATH" E2E_LOG="$TMP/e2e.log" NESTED_SRC="$SRC" OUTSOURCERER_MAX_DEPTH=3 OSRC_TASK_SHAPE=ship \
     bash "$SRC" --provider "$1" --spend-ok --cloud-ack bg edit -m "$2" 'outer' >/dev/null 2>&1)
  local i=0 cap=$((30 + 4 * E2E_START)); while [ "$i" -lt "$cap" ] && [ ! -f "$TMP/e2e.log.fin" ]; do sleep 1; i=$((i + 1)); done
  [ -f "$TMP/e2e.log.fin" ] || echo "(no worker handshake after ${cap}s: 30 s + 4 x ${E2E_START}s engine start)"
  cat "$TMP/e2e.log"
}
log="$(e2e droid droid-default)"
case "$log" in *"droid mode= env="*) ok "a droid ship worker does not see the task shape" ;; *) bad "droid worker env: $log" ;; esac
if grep -q 'recursion guard\|a delegate cannot launch another job' "$TMP/e2e.log.nested" && ! grep -q 'devin mode=' "$TMP/e2e.log"; then
  ok "a droid ship worker cannot re-delegate even with MAX_DEPTH=3"
else bad "nested devin under droid: $log; nested: $(tail -c 600 "$TMP/e2e.log.nested")"; fi
log="$(e2e devin swe)"
if [ "$log" = "devin mode=smart env=" ] && grep -q 'recursion guard\|a delegate cannot launch another job' "$TMP/e2e.log.nested"; then
  ok "a Devin ship job runs on smart through run_job and cannot re-delegate"
else bad "devin e2e: $log; nested: $(tail -c 600 "$TMP/e2e.log.nested")"; fi

# _task_dispatch hands the task's shape to the launcher (the seam into bg).
REPO="$TMP/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q -b main 2>/dev/null || { git -C "$REPO" init -q; git -C "$REPO" checkout -q -b main; }
echo hi > "$REPO/a.txt"; git -C "$REPO" add a.txt; git -C "$REPO" commit -q -m init
FLIB="$TMP/factory.sh"
cat > "$FLIB" <<EOF
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
_task_bg_launch() {
  local id="20261128-120000-\$(printf '%06d' \$RANDOM)"
  mkdir -p "\$OSRC_JOBS/\$id"; echo running > "\$OSRC_JOBS/\$id/status"
  shift; printf '%s|%s\n' "\${OSRC_TASK_SHAPE:-}" "\$*" >> "$TMP/launches"; echo "\$id"
}
EOF
F() { bash -c ". '$FLIB'; $1"; }
(cd "$REPO" && O plan new shipper --goal g >/dev/null 2>&1)
F "_task_cli_add 'ship one' --plan shipper --shape ship --provider devin --check true --prompt p" >/dev/null 2>&1
F "_task_cli_add 'scout one' --plan shipper --shape scout --provider devin --prompt p" >/dev/null 2>&1
F "_task_dispatch shipper t1; _task_dispatch shipper t2" > "$TMP/dispatch.out" 2>&1
grep -q '^ship|--provider devin edit' "$TMP/launches" && ok "dispatch exports OSRC_TASK_SHAPE=ship for a ship task" || bad "ship launch: $(cut -c1-80 "$TMP/launches" 2>/dev/null) $(grep -a -m3 -iE 'error|fail|cannot' "$TMP/dispatch.out")"
grep -q '^scout|--provider devin run' "$TMP/launches" && ok "dispatch exports OSRC_TASK_SHAPE=scout for a scout task" || bad "scout launch: $(cat "$TMP/launches" 2>/dev/null)"

# task add warns, naming the fix, when the lane cannot run the worker's tests.
w="$(O task add 'tr ship' --plan shipper --shape ship --provider tokenrouter --prompt p 2>&1 >/dev/null)"
case "$w" in *"cannot run its own tests"*"Fix:"*) ok "task add warns for a ship task on a text-only lane" ;; *) bad "no tokenrouter warning: $w" ;; esac
w="$(OSRC_TASK_CHECK_PERM=off O task add 'dv off' --plan shipper --shape ship --provider devin --prompt p 2>&1 >/dev/null)"
case "$w" in *"cannot run its own tests"*"unset OSRC_TASK_CHECK_PERM"*) ok "task add warns when Devin ship tasks are kept on accept-edits" ;; *) bad "no CHECK_PERM=off warning: $w" ;; esac
w="$(O task add 'dv ship' --plan shipper --shape ship --provider devin --prompt p 2>&1 >/dev/null)"
case "$w" in *"cannot run its own tests"*) bad "devin ship task warned although it has the smart rung: $w" ;; *) ok "no warning for a Devin ship task (smart rung)" ;; esac
w="$(O task add 'tr scout' --plan shipper --shape scout --provider tokenrouter --prompt p 2>&1 >/dev/null)"
case "$w" in *"cannot run its own tests"*) bad "scout task warned: $w" ;; *) ok "no warning for a scout task" ;; esac

# ---------------------------------------------------------------- 2. one alias table
ALIASES="$(bash -c ". '$DLIB'; _osrc_provider_alias_list" 2>/dev/null)"
[ -n "$ALIASES" ] && ok "the alias table lists the lane and vehicle names" || bad "alias table is empty"
SESSION_OK=" devin dv codex cx droid cursor hermes cline pi gemini gm cc claude "
for want in gmnative=gemini antigravity-agy=gemini agy=gemini gm=gm dv=devin cxnative=codex cx=codex ccnative=cc \
            claude-native=cc ccor=cc codexor=codex gemini=gemini droid=droid cursor=cursor; do
  t="${want%%=*}"
  got="$(bash -c ". '$DLIB'; parse_model --provider '$t' 'x'; printf '%s' \"\$PROVIDER\"" 2>/dev/null)"
  if [ "$got" = "${want#*=}" ]; then ok "--provider $t is read as ${want#*=}"; else bad "--provider $t read as '$got' (want ${want#*=})"; fi
done
# Every listed name whose lane can hold an interactive session maps into session start's set.
bad_names=""
while IFS='=' read -r t p; do
  [ -n "$t" ] || continue
  l="$(bash -c ". '$DLIB'; _lane_by_token '$t'" 2>/dev/null)"
  case " dv gm cx cc or droid cursor hermes cline pi " in *" $l "*) ;; *) continue ;; esac
  case "$SESSION_OK" in *" $p "*) ;; *) bad_names="$bad_names $t=$p" ;; esac
done <<EOF
$ALIASES
EOF
[ -z "$bad_names" ] && ok "every session-capable lane name maps to a provider session start accepts" || bad "not accepted by session start:$bad_names"
# The provider a task stores is the canonical one, so every later verb reads it back.
O task add 'gm task' --plan shipper --shape scout --provider gmnative --prompt p >/dev/null 2>&1
st="$(O task ls --plan shipper --json 2>/dev/null | jq -r '.[] | select(.title == "gm task") | .provider')"
[ "$st" = gemini ] && ok "task add --provider gmnative stores provider gemini" || bad "stored provider '$st'"
O --provider cxnative task add 'cx task' --plan shipper --shape scout --prompt p >/dev/null 2>&1
st="$(O task ls --plan shipper --json 2>/dev/null | jq -r '.[] | select(.title == "cx task") | .provider')"
[ "$st" = codex ] && ok "a leading --provider cxnative reaches task add as codex" || bad "leading cxnative stored '$st'"
# End to end: session start --provider gmnative launches agy instead of refusing the name.
cat > "$TMP/bin/tmux" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TMUX_LOG"
case "${1:-}" in has-session) exit 1 ;; display-message) echo 111 ;; esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/agy"; chmod +x "$TMP/bin/tmux" "$TMP/bin/agy"
export TMUX_LOG="$TMP/tmux.log"
for t in gmnative antigravity-agy; do
  : > "$TMUX_LOG"
  out="$(cd "$TMP" && O --provider "$t" session start --spend-ok 2>&1)"
  if grep -q 'agy' "$TMUX_LOG" && ! grep -q 'not supported' <<<"$out"; then ok "session start --provider $t launches agy"
  else bad "session start --provider $t: $(printf '%s' "$out" | tail -2)"; fi
done

# ---------------------------------------------------------------- 3. several tasks added at once
cat > "$TMP/tasks.txt" <<'EOF'
a | first task | shape=scout | provider=devin
b | second task | files=src/b.sh | check=true
EOF
(cd "$REPO" && O plan start multi "$TMP/tasks.txt" >/dev/null 2>&1)
cat >> "$TMP/tasks.txt" <<'EOF'
c | third task | after=a | shape=scout
d | fourth task | verb=run | retries=2
EOF
out="$(cd "$REPO" && O plan start multi "$TMP/tasks.txt" 2>&1)"; rc=$?
n="$(O task ls --plan multi --json 2>/dev/null | jq 'length')"
if [ "$n" = 4 ] && ! grep -q 'changed since' <<<"$out"; then ok "plan start rerun adds the appended lines (lines with options are not 'changed')"
else bad "rerun with appended lines: rc=$rc tasks=$n: $(printf '%s' "$out" | tail -2)"; fi
dep="$(O task ls --plan multi --json 2>/dev/null | jq -r '.[] | select(.title == "c") | .deps | join(",")')"
[ "$dep" = t1 ] && ok "an appended line's after= points at the existing task" || bad "c deps '$dep'"
sed 's/second task/second task, edited/' "$TMP/tasks.txt" > "$TMP/tasks2.txt"
out="$(cd "$REPO" && O plan start multi "$TMP/tasks2.txt" 2>&1)"; rc=$?
case "$out" in *"changed since their tasks were added: 'b'"*"append the new lines"*"plan start multi"*) [ "$rc" -ne 0 ] && ok "a really edited line is still refused, with the command that works" || bad "edited line not refused (rc=$rc)" ;;
  *) bad "edited line message: $out" ;; esac
sed 's/check=true/check=false/' "$TMP/tasks.txt" > "$TMP/tasks3.txt"
out="$(cd "$REPO" && O plan start multi "$TMP/tasks3.txt" 2>&1)"
case "$out" in *"'b'"*) ok "an edit to a line's options is caught too" ;; *) bad "options edit not caught: $out" ;; esac
# A task recorded by an older version (options left out of its hash) still matches its line.
t1f="$OSRC_HOME/plans/multi/tasks/t1.json"
legacy="$(printf '%s\036' a 'first task' '' '' '' '' | cksum | tr ' ' _)"
jq --arg h "$legacy" '.start_line = $h' "$t1f" > "$t1f.new" && mv "$t1f.new" "$t1f"
out="$(cd "$REPO" && O plan start multi "$TMP/tasks.txt" 2>&1)"
case "$out" in *"changed since"*) bad "legacy record refused: $(printf '%s' "$out" | grep 'changed since')" ;; *) ok "an older record of the same line is not refused" ;; esac

# ---------------------------------------------------------------- 4. current plan per owner
rm -f "$OSRC_HOME/plans/current"   # start with no current plan
cur() { head -n 1 "$OSRC_HOME/plans/current" 2>/dev/null; }
(cd "$REPO" && CLAUDE_CODE_SESSION_ID=sessA O plan new pa --goal a >/dev/null 2>&1)
[ "$(cur)" = pa ] && ok "session A's plan new sets the current plan when it is A's own" || bad "current after A: $(cur)"
out="$(cd "$REPO" && CLAUDE_CODE_SESSION_ID=sessB O plan new pb --goal b 2>&1)"
[ "$(cur)" = pa ] && ok "session B's plan new leaves session A's current plan alone" || bad "B moved current to $(cur)"
case "$out" in *"stays the machine-wide current plan"*"current for this session only"*) ok "plan new says which plan stayed current" ;; *) bad "plan new message: $out" ;; esac
O_A() { (cd "$REPO" && CLAUDE_CODE_SESSION_ID=sessA O "$@"); }
O_B() { (cd "$REPO" && CLAUDE_CODE_SESSION_ID=sessB O "$@"); }
O_A task add 'from A' --shape scout --prompt p >/dev/null 2>&1
O_B task add 'from B' --shape scout --prompt p >/dev/null 2>&1
[ "$(O task ls --plan pa --json | jq -r '.[0].title // ""')" = "from A" ] && ok "A's plain task add lands in A's plan" || bad "A's task: $(O task ls --plan pa --json)"
[ "$(O task ls --plan pb --json | jq -r '.[0].title // ""')" = "from B" ] && ok "B's plain task add lands in B's plan" || bad "B's task: $(O task ls --plan pb --json)"
[ "$(O task ls --plan pa --json | jq 'length')" = 1 ] && ok "B's task did not land in A's plan" || bad "pa holds $(O task ls --plan pa --json | jq 'length') tasks"
# A terminal (no session id) gets the plan it just made, and its next plain task add goes there.
(cd "$REPO" && O plan new ph --goal h >/dev/null 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(cur)" = ph ] && ok "a terminal plan new makes its plan current, as before" || bad "terminal plan new: rc=$rc current=$(cur)"
out="$(cd "$REPO" && O task add 'from terminal' --shape scout --prompt p 2>&1)"
case "$out" in *"plan 'ph'"*) ok "the terminal's next task add goes into the plan it just made" ;; *) bad "terminal task add: $out" ;; esac
[ "$(O task ls --plan ph --json | jq -r '.[0].title // ""')" = "from terminal" ] && [ "$(O task ls --plan pa --json | jq 'length')" = 1 ] \
  && ok "...and not into session A's plan" || bad "terminal task: ph=$(O task ls --plan ph --json) pa=$(O task ls --plan pa --json | jq length)"
# plan start (which calls plan new quietly) does the same.
printf 'x | start task | shape=scout\n' > "$TMP/st.txt"
(cd "$REPO" && O plan start pst "$TMP/st.txt" >/dev/null 2>&1)
[ "$(cur)" = pst ] && ok "a terminal plan start makes its plan current" || bad "terminal plan start: current=$(cur)"
(cd "$REPO" && O plan use ph >/dev/null 2>&1)
[ "$(cur)" = ph ] && ok "an explicit plan use in a terminal still switches the current plan" || bad "plan use: $(cur)"
O_A task add 'A again' --shape scout --prompt p >/dev/null 2>&1
[ "$(O task ls --plan pa --json | jq 'length')" = 2 ] && ok "A keeps its own current plan after the terminal switched" || bad "A's second task missed pa"
O plan rm pb --force >/dev/null 2>&1
[ ! -e "$OSRC_HOME/plans/.current.d/sessB" ] && ok "plan rm drops the owner pointers to the removed plan" || bad "sessB pointer kept: $(cat "$OSRC_HOME/plans/.current.d/sessB")"
(cd "$REPO" && O plan new solo --goal s >/dev/null 2>&1)
O plan rm ph --force >/dev/null 2>&1; O plan rm pst --force >/dev/null 2>&1; O plan rm pa --force >/dev/null 2>&1; O plan rm solo --force >/dev/null 2>&1
(cd "$REPO" && O plan new fresh --goal f >/dev/null 2>&1)
[ "$(cat "$OSRC_HOME/plans/current")" = fresh ] && ok "with no other owner, plan new behaves as before (one-line current file)" || bad "fresh: $(cat "$OSRC_HOME/plans/current")"

# ---------------------------------------------------------------- 5. pinned bg jobs and the alias table
# bg pins the preflight's vehicle and hands the child `--provider <vehicle>`; the child's argv parse
# aliases that (gmnative -> gemini, cxnative -> codex, ccnative -> cc). The pin compares canonical
# names from the one alias table, so every alias of a lane dispatches, and a different canonical
# provider is still refused.
PIN_LANES="devin codexor ccor ccnative cxnative gmnative local claudex droid cursor hermes warp cline pi grokbot tokenrouter opencode"
pin_out="$(bash -c ". '$DLIB'
  _route_check_cc() { :; }; _route_check_cx() { :; }; _route_provider_claudex() { :; }; _lane_cli_gate() { :; }
  resolve_model_row() { :; }; lane_from_name() { return 1; }; _provider_owns_catalog() { return 0; }
  canon() { _osrc_provider_alias \"\$1\"; }
  while IFS='=' read -r t p; do printf '%s %s\n' \"\$t\" \"\$p\"; done <<EOF_A > '$TMP/pin-aliases'
\$(_osrc_provider_alias_list)
EOF_A
  for d in $PIN_LANES; do
    want=\"\$(canon \"\$(_osrc_pin_provider \"\$d\")\")\"
    n=0
    while read -r t p; do
      [ \"\$p\" = \"\$want\" ] || continue
      ( MODEL=m; _OSRC_PIN_MODEL=m; _OSRC_PIN_DISP=\"\$d\"; parse_model --provider \"\$t\" x >/dev/null 2>&1; MODEL=m
        _osrc_pinned_resolve >/dev/null 2>&1 && [ \"\$disp\" = \"\$d\" ] ) || echo \"REFUSED \$d \$t\"
      n=\$((n + 1))
    done < '$TMP/pin-aliases'
    ( MODEL=m; _OSRC_PIN_MODEL=m; _OSRC_PIN_DISP=\"\$d\"; PROVIDER=\"\$d\"; parse_model --provider \"\$d\" x >/dev/null 2>&1; MODEL=m
      _osrc_pinned_resolve >/dev/null 2>&1 && [ \"\$disp\" = \"\$d\" ] ) || echo \"REFUSED \$d \$d\"
    for other in devin droid gemini codex cc; do
      [ \"\$(canon \$other)\" = \"\$want\" ] && continue
      e=\"\$( MODEL=m; _OSRC_PIN_MODEL=m; _OSRC_PIN_DISP=\"\$d\"; PROVIDER=\"\$other\"; _osrc_pinned_resolve 2>&1 >/dev/null )\" && echo \"ACCEPTED \$d \$other\"
      case \"\$e\" in *'pinned provider changed'*) ;; *) echo \"WRONGERR \$d \$other: \$e\" ;; esac
    done
    echo \"COUNT \$d \$n\"
  done" 2>&1)"
pin_bad="$(printf '%s\n' "$pin_out" | grep -E '^(REFUSED|ACCEPTED|WRONGERR)')"
[ -z "$pin_bad" ] && ok "every alias of every pinned lane passes the pin; every other canonical provider is refused" || bad "pin vs alias table: $pin_bad"
pin_counts="$(printf '%s\n' "$pin_out" | awk '/^COUNT (gmnative|cxnative|ccnative) /{printf "%s=%s ", $2, $3}')"
case "$pin_counts" in *"gmnative=0"*|*"cxnative=0"*|*"ccnative=0"*|"") bad "native lanes had no aliases to check: $pin_counts" ;; *) ok "the native lanes were checked under their aliases ($pin_counts)" ;; esac

# End to end through bg, run_job and the pinned child, with fake agy/codex/claude.
PB="$TMP/pinbin"; PW="$TMP/pinwork"; mkdir -p "$PB" "$PW"; git -C "$PW" init -q 2>/dev/null
for c in agy codex claude; do cat > "$PB/$c" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in -p|exec|--print) echo "$c" >> "\$PIN_RAN"; echo 'OSRC::DONE fixture'; exit 0 ;; esac
case " \$* " in *" -p "*) echo "$c" >> "\$PIN_RAN"; echo 'OSRC::DONE fixture'; exit 0 ;; esac
echo 'Logged in using ChatGPT'
EOF
chmod +x "$PB/$c"; done
pin_e2e() {   # <expected cli> <bg args...> -> ok when the job dispatched to that CLI, no pin refusal
  local want="$1"; shift
  local out id log
  : > "$TMP/pin.ran"
  out="$(cd "$PW" && PATH="$PB:$PATH" PIN_RAN="$TMP/pin.ran" OSRC_CLOUD_ACK=1 bash "$SRC" "$@" 'pinned alias fixture' 2>&1)"
  id="$(printf '%s\n' "$out" | awk 'NF==1 && $1 ~ /^[0-9]{8}-[0-9]{6}-/ {print $1; exit}')"
  [ -n "$id" ] || { bad "$*: no job: $(printf '%s' "$out" | tail -2)"; return; }
  (PATH="$PB:$PATH" PIN_RAN="$TMP/pin.ran" OSRC_POLL=1 perl -e 'alarm 60; exec @ARGV' bash "$SRC" wait "$id" >/dev/null 2>&1)
  log="$(cat "$OSRC_HOME/jobs/$id/out.log" 2>/dev/null)"
  if grep -q 'pinned provider changed' <<<"$log"; then bad "$*: pinned provider changed"
  elif grep -qx "$want" "$TMP/pin.ran"; then ok "$* dispatches to $want through the pin"
  else bad "$*: $want never ran: status=$(cat "$OSRC_HOME/jobs/$id/status" 2>/dev/null) $(grep -m1 -i error <<<"$log") | $(tail -3 <<<"$log" | tr '\n' ' ')"; fi
}
for t in gemini gm gmnative agy antigravity antigravity-agy; do pin_e2e agy --provider "$t" bg --spend-ok edit; done
pin_e2e codex bg --spend-ok edit -m sol
pin_e2e claude bg --spend-ok edit -m opus
# A pinned child whose --provider names a different provider still dies before dispatch.
: > "$TMP/pin.ran"
e="$(cd "$PW" && PATH="$PB:$PATH" PIN_RAN="$TMP/pin.ran" OSRC_CLOUD_ACK=1 bash "$SRC" --osrc-pinned-route gmnative gemini-pro --provider devin --spend-ok edit -m gemini-pro 'changed provider' 2>&1)"
if grep -q 'pinned provider changed' <<<"$e" && [ ! -s "$TMP/pin.ran" ]; then ok "a pinned gmnative child given --provider devin is refused"; else bad "changed provider accepted: $(tail -2 <<<"$e")"; fi
e="$(cd "$PW" && PATH="$PB:$PATH" PIN_RAN="$TMP/pin.ran" OSRC_CLOUD_ACK=1 bash "$SRC" --osrc-pinned-route cxnative sol --provider cc --spend-ok edit -m sol 'changed provider' 2>&1)"
if grep -q 'pinned provider changed' <<<"$e" && [ ! -s "$TMP/pin.ran" ]; then ok "a pinned cxnative child given --provider cc is refused"; else bad "cx->cc accepted: $(tail -2 <<<"$e")"; fi

echo "plumbing lanes/plans: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
