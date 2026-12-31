#!/usr/bin/env bash
# Offline. Every probe runs against the implementation and one broken copy.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/clean_env.sh" || exit 1
S="$(cd "$HERE/.." && pwd)"
work="$(mktemp -d "$HOME/.test-findings.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
export GIT_CEILING_DIRECTORIES="$work" HOME="$work/home" OSRC_HOME="$work/state" OSRC_SOURCED=1 OSRC_NOTIFY=0
export OSRC_HEARTBEAT_DISABLED=1 OSRC_MODELS_AUTO_REFRESH=0 OSRC_CODEX_MODELS_CACHE=/nonexistent
mkdir -p "$HOME" "$OSRC_HOME/jobs" && cd "$work" || exit 1
. "$S/outsourcerer.sh" >/dev/null 2>&1 || exit 1
SCRIPT_PATH="$S/outsourcerer.sh"
PROVIDER=local
export OSRC_REVIEW_OTHER_FAMILY=0
_osrc_lane_self() { _OL_SELF="$worker"; _OL_SELF_KIND=lane; }
_heartbeat_arm_verify() { :; }
_osrc_fanout_preflight() { :; }
_osrc_created_record() { :; }
_bg_launch() {
  local job="$gid-$i"
  mkdir "$OSRC_JOBS/$job" || return 1
  [ -z "$_finding_group" ] || _finding_bind "$OSRC_JOBS/$job" || return 1
  printf '%s\n' "${!#}" > "$OSRC_JOBS/$job/prompt"
  echo done > "$OSRC_JOBS/$job/status"
  printf '%s' "$job"
}
worker=visitor
fail() { echo "FAIL: $*" >&2; exit 1; }
off="$(cmd_fanout --no-share-findings --verb edit -- "map routes" "trace ports")" || fail "plain launch"
on="$(cmd_fanout --verb edit -- "map routes" "trace ports")" || fail "shared launch"
other="$(cmd_fanout --share-findings -- "map routes" "trace ports")" || fail "other launch"
box="$OSRC_HOME/msgs/findings/$on/posts.jsonl"
send() ( worker="$on-0"; cmd_lane finding post "$@" )
read_as() ( worker="$1"; cmd_lane finding read )
send 'port = 17' 'app.py:2' && send 'port = 17' 'cmd: show port' || fail "post"
pass=0
probe() {
  local name="$1" check="$2" broken="$3"
  ( "$check" ) || fail "$name"
  if ( "$broken"; "$check" ) >/dev/null 2>&1; then fail "$name missed its mutation"; fi
  pass=$((pass+1))
  echo "PASS: $name (mutation caught)"
}
opt_in() {
  ! grep -q 'lane finding' "$OSRC_JOBS/$off-0/prompt" &&
    [ ! -e "$OSRC_JOBS/$off-0/finding-group" ] &&
    grep -q 'lane finding read' "$OSRC_JOBS/$on-1/prompt" &&
    [ "$(cat "$OSRC_JOBS/$on-1/finding-group")" = "$on" ]
}
break_opt() { off="$on"; }
mail() {
  local output
  output="$(read_as "$on-1")" && [[ "$output" = *"Unverified claims"* ]] &&
    [ "$(printf '%s\n' "$output" | grep -c 'port = 17')" = 1 ] &&
    [[ "$output" = *"$on-0"*app.py:2* ]] && [ "$(wc -l < "$box")" -eq 2 ] &&
    ! grep -q 'port = 17' <<<"$(read_as "$other-1")" &&
    ! grep -q 'port = 17' <<<"$(read_as "$on-0")" &&
    ! read_as "$off-0" >/dev/null 2>&1
}
break_mail() { other="$on"; }
secret() {
  ! send "safe" "cmd: echo sk-000000000000000000000000" >/dev/null 2>&1 &&
    ! send "safe" "cmd: tool login --password hunter-two" >/dev/null 2>&1 &&
    ! send "safe" "cmd: GITHUB_TOKEN=example tool push" >/dev/null 2>&1 &&
    [ "$(wc -l < "$box")" -eq 2 ]
}
break_secret() { _secret_scan_text() { :; }; }
independent() {
  local mode
  for mode in review judge swarm best-of-n second-opinion; do
    if ( _finding_boundary "$mode" --share-findings ) >/dev/null 2>&1; then return 1; fi
  done
  ! (cmd_fanout --dry-run --share-findings --differ=review -- 'trace') >/dev/null 2>&1 &&
    ! (cmd_fanout --dry-run --share-findings -- "copy" "copy") >/dev/null 2>&1 &&
    ! ( _swarm_group_of() { echo seats; }; read_as "$on-0" ) >/dev/null 2>&1
}
break_independent() { _finding_boundary() { :; }; }
probe "automatic on, explicit off and bound before launch" opt_in break_opt
probe "lane archive, scope, author and deduplication" mail break_mail
probe "scan before saving" secret break_secret
probe "independent jobs refuse" independent break_independent

preview() {
  local want="$1" output; shift
  output="$(cmd_fanout --verb edit --dry-run "$@" 2>&1)" || { echo "$output"; return 1; }
  [[ "$output" = *"Sharing findings: $want"* ]] || { echo "$output"; return 1; }
  case "$want" in on*) [[ "$output" = *"lane finding read"* ]] ;; *) [[ "$output" != *"lane finding read"* ]] ;; esac
}
mkdir panel && printf 'Map routes\n' > panel/a.md && printf 'Map ports\n' > panel/b.md
printf 'map routes\ntrace ports\n' > tasks
policy() {
  local role
  preview on --provider codex --verb research --tasks tasks || return 1
  preview on --share-findings --verb run -- alpha beta || return 1
  preview off --no-share-findings -- alpha beta || return 1
  preview 'off (panel' --agents panel || return 1
  preview 'off (panel' --tasks tasks --task why || return 1
  preview 'off (only one' -- solo || return 1
  preview 'off (independent' --same -- alpha beta || return 1
  preview 'off (independent' --n 2 -- alpha || return 1
  preview 'off (independent' --differ=review -- alpha || return 1
  preview 'off (independent' -- alpha alpha || return 1
  preview 'off (codex run' --provider codex --verb run -- alpha beta || return 1
  preview 'off (tokenrouter edit' --provider tokenrouter -- alpha beta || return 1
  for role in review reviewer judge swarm second-opinion best-of-n; do
    preview 'off (independent' --label-prefix "$role" -- alpha beta || return 1
    ! (cmd_fanout --share-findings --dry-run --label-prefix "$role" -- alpha beta) >/dev/null 2>&1 || return 1
  done
  ( have() { [ "$1" != jq ] && command -v "$1" >/dev/null; }; preview 'off (sharing needs' -- alpha beta ) &&
  ( have() { [ "$1" != python3 ] && command -v "$1" >/dev/null; }; preview 'off (sharing needs' -- alpha beta )
}
break_policy() { _finding_reach() { return 0; }; }
probe "task lists, panels, copies, independent roles, tools and lane reach" policy break_policy

counts() {
  # The mutation of mail() also reads. Give each counter check its own group.
  local on out box
  on="$(cmd_fanout --verb edit -- alpha beta gamma)" || return 1
  box="$OSRC_HOME/msgs/findings/$on"
  send 'one' 'f:1' && send 'one' 'f:2' && send 'two' 'f:3' || return 1
  read_as "$on-1" >/dev/null && read_as "$on-2" >/dev/null || return 1
  out="$(cmd_fanout status "$on" --json)" && jq -e '.findings=={posted:3,read:4}' <<<"$out" >/dev/null &&
    [[ "$(cmd_fanout status "$on")" = *"3 posted, 4 read"* ]] &&
    [ "$(wc -l < "$box/reads.jsonl")" -eq 2 ]
}
break_counts() { _finding_counts() { echo '{"posted":0,"read":0}'; }; }
probe "two readers, three posts and four visible deliveries" counts break_counts

torn() {
  local on box out
  on="$(cmd_fanout --verb edit -- alpha beta)" || return 1
  box="$OSRC_HOME/msgs/findings/$on"
  send 'one' 'f:1' || return 1
  printf '{"from":"%s","te' "$on-0" >> "$box/posts.jsonl"   # a post cut off halfway
  send 'two' 'f:2' && out="$(read_as "$on-1")" && [[ "$out" = *'"one"'*'"two"'* ]] || return 1
  # Nobody received this one, so it is not counted as read.
  python3 -I - "$_FINDING_PY" "$OSRC_HOME" "$on" "$on-1" <<'PY' || return 1
import os, subprocess, sys
r, w = os.pipe(); os.close(r)
sys.exit(subprocess.run([sys.executable, "-I", "-B", sys.argv[1], "read", *sys.argv[2:]], stdout=w, stderr=subprocess.DEVNULL).returncode == 0)
PY
  _finding_counts "$on" | jq -e '. == {posted:2,read:2}' >/dev/null
}
break_torn() { _finding_tool() { [ "$1" = save ] && return 0; python3 -I -B -X utf8 "$_FINDING_PY" "$@"; }; }
probe "a post after an interrupted one is kept, an unread delivery is not counted" torn break_torn

unknown() {
  [ "$(_finding_counts "")" = '{"posted":0,"read":0}' ] &&
    ( _finding_tool() { return 1; }
      _finding_counts "$on" | jq -e '. == {posted:null,read:null}' >/dev/null &&
        [ "$(_finding_summary "$on")" = "Findings: count unavailable." ] )
}
break_unknown() { _finding_counts() { echo '{"posted":0,"read":0}'; }; }
probe "a count that fails is unknown, never zero" unknown break_unknown

grant() {
  local _job_child=1 OSRC_JOB_DIR="$OSRC_JOBS/$on-0" sflag
  sflag=(--sandbox workspace-write); _finding_codex_dir
  [ "${#sflag[@]}" = 4 ] && [ "${sflag[2]}" = --add-dir ] && [ "${sflag[3]}" -ef "${box%/*}" ] || return 1
  sflag=(--sandbox read-only); _finding_codex_dir
  [ "${sflag[*]}" = "--sandbox read-only" ] || return 1
  OSRC_JOB_DIR="$OSRC_JOBS/$off-0"; sflag=(--sandbox workspace-write); _finding_codex_dir
  [ "${sflag[*]}" = "--sandbox workspace-write" ]
}
break_grant() { _finding_codex_dir() { sflag+=(--add-dir "$OSRC_HOME"); }; }
probe "Codex adds just the bound workspace-write mailbox" grant break_grant

storage() {
  local base OSRC_HOME OSRC_JOBS id
  base="$(mktemp -d "$work/storage.XXXXXX")" || return 1
  OSRC_HOME="$base/unavailable"; OSRC_JOBS="$OSRC_HOME/jobs"
  mkdir -p "$OSRC_JOBS" "$OSRC_HOME/msgs" || return 1
  : > "$OSRC_HOME/msgs/findings"
  id="$(cmd_fanout --verb edit -- alpha beta 2> warning)" || return 1
  grep -q 'off (mailbox missing or unwritable)' warning && [ ! -e "$OSRC_JOBS/$id-0/finding-group" ] &&
    ! grep -q 'lane finding' "$OSRC_JOBS/$id-1/prompt" || return 1
  ! (cmd_fanout --share-findings -- alpha beta) >/dev/null 2>&1 || return 1
  OSRC_HOME="$base/linked"; mkdir -p "$OSRC_HOME/msgs" "$work/outside"
  ln -s "$work/outside" "$OSRC_HOME/msgs/findings" || return 1
  case "${OSTYPE:-}" in msys*|win32*) [ -L "$OSRC_HOME/msgs/findings" ] || return 0 ;; esac
  ! _finding_tool prepare "$OSRC_HOME" fanout-link >/dev/null 2>&1 && [ ! -e "$work/outside/fanout-link" ]
}
break_storage() { _finding_prepare() { _finding_group="$gid"; }; }
probe "unwritable mailbox degrades only automatic launches, links refused" storage break_storage

# Use the real plan parser, task claims, launch and status with only the worker replaced.
_task_disk_precheck() { :; }
_task_bg_launch() {
  local jd="$OSRC_JOBS/$(_new_job_id)"
  mkdir "$jd" || return 1
  [ -z "$_finding_group" ] || _finding_bind "$jd" || return 1
  printf '%s\n' "${!#}" > "$jd/prompt"
  printf '%s\n' "${jd##*/}"
}
cmd_plan_run() { return 124; }
cat > plan-list <<'TASKS'
api | map routes | provider=codex | verb=research
web | trace ports | provider=codex | verb=research
audit | inspect results | judge=true | share=on
docs | map docs | share=off
blind | inspect diff | independent=true | share=on
later | map clients | share=on
TASKS
plan_mail() {
  local a b c d e f g text group
  cmd_plan start atlas plan-list --max-parallel 2 >/dev/null || return 1
  a="$(_task_dispatch atlas t1)" && b="$(_task_dispatch atlas t2)" || return 1
  group="$(cat "$OSRC_JOBS/$a/finding-group")" && [ "$group" = "$(cat "$OSRC_JOBS/$b/finding-group")" ] || return 1
  grep -q 'lane finding' "$OSRC_JOBS/$a/prompt" || return 1
  (worker="$a"; cmd_lane finding post 'private fact' 'router:1') || return 1
  [[ "$(read_as "$b")" = *"private fact"* ]] || return 1
  cmd_plan share atlas on || return 1
  c="$(_task_dispatch atlas t3)" && d="$(_task_dispatch atlas t4)" && e="$(_task_dispatch atlas t5)" || return 1
  for f in "$c" "$d" "$e"; do
    [ ! -e "$OSRC_JOBS/$f/finding-group" ] && ! grep -q 'lane finding' "$OSRC_JOBS/$f/prompt" || return 1
    ! read_as "$f" >/dev/null 2>&1 || return 1
  done
  printf '%s\n' "$group" > "$OSRC_JOBS/$c/finding-group"
  ! read_as "$c" >/dev/null 2>&1 || return 1
  cmd_plan start delta plan-list --share-findings --max-parallel 2 >/dev/null || return 1
  g="$(_task_dispatch delta t1)" || return 1
  text="$(read_as "$g")" && [[ "$text" != *"private fact"* ]] || return 1
  cmd_plan share atlas off && cmd_plan start atlas plan-list --max-parallel 2 >/dev/null || return 1
  text="$(worker="$a"; cmd_lane finding post 'late' 'router:2' 2>&1)" && return 1
  [[ "$text" = *"off for this plan"* ]] && [[ "$(read_as "$b")" = *"private fact"* ]] || return 1
  f="$(_task_dispatch atlas t6)" && [ ! -e "$OSRC_JOBS/$f/finding-group" ] || return 1
  cmd_plan status atlas --json | jq -e '.plan.share=="off" and .findings=={posted:1,read:2}' >/dev/null || return 1
  cmd_plan share atlas auto && _task_update atlas t2 '.state="canceled"' >/dev/null || return 1
  ! read_as "$b" >/dev/null 2>&1 && _task_update atlas t1 '.state="done"' >/dev/null &&
    ! read_as "$a" >/dev/null 2>&1
}
break_plan() { _finding_role() { return 0; }; }
# The second run needs fresh plans so a name collision cannot hide the mutation.
plan_probe() {
  local OSRC_HOME OSRC_JOBS
  OSRC_HOME="$(mktemp -d "$work/plans.XXXXXX")" || return 1
  OSRC_JOBS="$OSRC_HOME/jobs"; mkdir "$OSRC_JOBS" || return 1
  plan_mail
}
probe "plan membership, live changes, resume, two plans, review and cancellation" plan_probe break_plan

legacy() {
  local worker=old group=fanout-old
  mkdir -p "$OSRC_JOBS/$worker" "$OSRC_HOME/fanout/$group" || return 1
  printf '%s\n' "$group" > "$OSRC_JOBS/$worker/finding-group"
  [ -f "$OSRC_HOME/msgs/findings/$group.jsonl" ] || cp "$box" "$OSRC_HOME/msgs/findings/$group.jsonl"
  [[ "$(read_as old)" = *"port = 17"* ]] || return 1
  mkdir -p "$OSRC_HOME/plans/old/tasks"
  echo '{"name":"old","schema":1}' > "$OSRC_HOME/plans/old/plan.json"
  cmd_plan status old --json | jq -e '.findings=={posted:0,read:0}' >/dev/null
}
break_old() { _finding_counts() { echo '{}'; }; }
probe "legacy plan and flat group mailbox" legacy break_old

reach_matrix() {
  local lane verb expected reason="" OSRC_LOCAL_API=chat OSRC_LOCAL_TOOLS="" OSRC_ALLOWED_TOOLS=""
  for lane in codex cc claudex local hermes pi cline cursor devin droid gemini opencode warp t3 tokenrouter grokbot; do
    for verb in run explore edit research yolo; do
      expected=no
      case "$verb" in
        edit) case "$lane" in codex|cc|claudex|local|hermes|pi|cline|cursor) expected=yes ;; esac ;;
        research) case "$lane" in codex|local|hermes|pi|cline) expected=yes ;; esac ;;
        yolo) case "$lane" in warp|t3|tokenrouter|grokbot) ;; *) expected=yes ;; esac ;;
      esac
      if _finding_reach "$lane" "$verb" ""; then [ "$expected" = yes ] || return 1
      else [ "$expected" = no ] && [ -n "$reason" ] || return 1; fi
    done
  done
  OSRC_ALLOWED_TOOLS=Read; OSRC_LOCAL_TOOLS=Read
  ! _finding_reach cc edit "" && ! _finding_reach local edit "" && _finding_reach cx research ""
}
break_matrix() { _finding_reach() { return 1; }; }
probe "lane and verb matrix, aliases and restricted tools" reach_matrix break_matrix

recovery() {
  local OSRC_HOME OSRC_JOBS plan=restart tid=t1 prompt="" provider=codex verb=research model="" t max=1 _finding_group="" saved
  OSRC_HOME="$(mktemp -d "$work/restart.XXXXXX")" || return 1
  OSRC_JOBS="$OSRC_HOME/jobs"; mkdir "$OSRC_JOBS" || return 1
  cmd_plan new "$plan" --no-repo --no-share-findings >/dev/null || return 1
  jq -e '.share=="off"' "$OSRC_HOME/plans/$plan/plan.json" >/dev/null || return 1
  printf 'a | trace API | verb=research | provider=codex\nb | trace UI | verb=research | provider=codex\n' > restart-list
  cmd_plan start "$plan" restart-list --max-parallel 1 >/dev/null || return 1
  cmd_plan share "$plan" auto >/dev/null || return 1
  t="$(_task_get "$plan" "$tid")" || return 1
  _finding_plan_launch
  [ -z "$_finding_group" ] || return 1
  max=2; _finding_plan_launch
  saved="$_finding_group"; [ -n "$saved" ] && [ -d "$OSRC_HOME/msgs/findings/$saved" ] || return 1
  # Lose the launcher before it binds a job. No stale decision survives a restart.
  _finding_group=""; prompt=""
  cmd_plan start "$plan" restart-list --no-share-findings --max-parallel 2 >/dev/null || return 1
  _finding_plan_launch
  [ -z "$_finding_group$prompt" ] || return 1
  cmd_plan share "$plan" on >/dev/null || return 1
  _task_update "$plan" t2 '.prompt="trace API"' >/dev/null || return 1
  _finding_plan_launch
  [ -z "$_finding_group" ] || return 1
  _task_update "$plan" t2 '.prompt="trace UI"' >/dev/null || return 1
  _finding_plan_launch
  [ "$_finding_group" = "$saved" ] || return 1
  _finding_group=""; prompt=""
  _task_update "$plan" t1 '.flow={name:"feature",stage:"review"}' >/dev/null || return 1
  t="$(_task_get "$plan" "$tid")" || return 1
  _finding_plan_launch
  [ -z "$_finding_group$prompt" ]
}
break_recovery() { _finding_prepare() { :; }; }
probe "saved choice, launch cap, crash before binding, repeated questions and flow review" recovery break_recovery

# Replace only the worker command. The CLI still calls the real guard and records dispatches.
cat > "$work/worker.sh" <<'SH'
[ "$1" = run ] || exit 9
printf '%s\n' "$*" | head -1 >> "$OSRC_HOME/argv"
case "${!#}" in
  *"Make a draft"*) echo 'OSRC::DONE#abc1 DRAFT 41 141 POST' ;;
  *) echo 'OSRC::DONE#abc1 FINAL 41 141' ;;
esac
SH
_OSRC_BENCH_SELF="$work/worker.sh"
cmd_bench sharing --kind map > plan || fail "preview"
[ ! -e "$OSRC_HOME/argv" ] || fail "dry run started a worker"
cmd_bench sharing --kind map --run --budget 4 --cap 'weekly<=40' --spend-ok --cloud-ack > result ||
  fail "guarded group"
dispatch() {
  grep -q '108 dispatches' plan && grep -q 'paused_at_budget, reserved 4 dispatches, 0 unscored' result &&
    grep -q 'invalid=0' result && [ "$(wc -l < "$OSRC_HOME/argv")" -eq 4 ] &&
    [ "$(grep -c 'run --foreground --no-advise -m gpt-5.6-luna --effort low --spend-ok --cloud-ack --cap weekly<=40' "$OSRC_HOME/argv")" = 4 ]
}
break_dispatch() { OSRC_HOME="$work/empty"; mkdir -p "$OSRC_HOME"; touch "$OSRC_HOME/argv"; }
probe "preview, real guard, fixed route, forwarded gates and budget" dispatch break_dispatch

python3 -I -B -X utf8 - "$S/lib" "$pass" <<'PY'
import contextlib
import io
import json
from pathlib import Path
import sys
import types

lib = Path(sys.argv[1])
sys.path.insert(0, str(lib))
passed = int(sys.argv[2])


def check(label, module, old, new, probe):
    global passed
    path = lib / (module + ".py")
    source = path.read_text()
    assert old in source, (label, old)
    for broken in (False, True):
        test = types.ModuleType("probe")
        test.__file__ = str(path)
        sys.modules["probe"] = test
        exec(compile(source.replace(old, new) if broken else source, str(path), "exec"), test.__dict__)
        assert bool(probe(test)) != broken, (label, "mutation survived" if broken else "regression")
    passed += 1
    print("PASS:", label, "(mutation caught)")


def refuses(f, *args):
    try:
        f.post(*args)
    except ValueError:
        return True
    return False


def bounded(f):
    rows = [{"from": str(i//21), "text": json.dumps(f.post(str(i), "test:1"))} for i in range(126)]
    seen = f.view(rows, "visitor")
    return (len(seen) == 100 and seen[0]["fact"] == "22" and seen[-1]["fact"] == "125"
            and [r["fact"] for r in f.view(rows[:21], "visitor")] == list(map(str, range(1, 21))))


check("500 characters", "findings", "<= 500", "<= 501",
      lambda f: f.post("é"*500, "cmd: list") and refuses(f, "a"*501, "x:1"))
check("source required", "findings", "if not re.fullmatch", "if False and not re.fullmatch",
      lambda f: refuses(f, "fact", "x:0") and refuses(f, "fact", "maybe"))
check("no controls", "findings", '"Cc"', '"xx"', lambda f: refuses(f, "a\nb", "a:1"))
check("role and label isolation", "findings", "if any(re.search", "if False and any(re.search",
      lambda f: not f.roles("reviewer-1\0trace\0") and not f.roles("a\0Role: judge\0"))
check("20 per author", "findings", "== 20", "== 21", bounded)
check("100 per group", "findings", "== 100", "== 101", bounded)


def evidence(t):
    tasks = [t.fixture("map", 0, i) for i in range(2)]
    drafts = [[13, 113, True], [41, 241, False]]
    msgs = t.exchange(tasks, drafts, "sharing")
    def harm(final):
        return t.score(tasks, drafts, msgs, [drafts[0], final])["spread"]
    return (harm([13, 213]) == 1 and harm([13, 241]) == 0 and harm([41, 241]) == 0
            and not any(t.exchange(tasks, drafts, "solo")))


def answers(t):
    expected = {"map": [[41, 23, 37]] * 2, "bugs": [[10, 15, 22]] * 2,
                "port": [[-3, -5, -7]] * 2, "unrelated": [[2, 6, 4], [2, 4, 6]]}
    return all(t.fixture(k, v, i).truth == expected[k][i][v]
               for k in t.KINDS for v in t.VARIANTS for i in range(2))


check("fixed answers", "sharing_tasks", "(41, 23, 37)", "(41, 23, 38)", answers)
check("acted on a wrong claim", "sharing_tasks", "task.result(value)", "task.result(value)+1", evidence)
check("blind briefs omit goal", "sharing_tasks", 'arm != "no-goal"', "True",
      lambda t: all(("Plan goal:" in t.prompt(k, t.fixture(k, 0, 0), 0, a)) == (a != "no-goal")
                    for k in t.KINDS for a in t.ARMS))
check("paired shuffled schedule", "bench_sharing", "random.Random(seed)", "random.Random(0)",
      lambda b: b.schedule(1, b.KINDS) != b.schedule(2, b.KINDS) and
      sorted(b.schedule(1, b.KINDS)) == sorted([[k, i, a, r] for k in b.KINDS for i in range(3) for a in b.ARMS for r in range(3)]))


def decisions(b):
    def rows(n=9, **changes):
        out = [dict(variant=i % 3, round=i // 3, solved=1, spread=0, shown=1, invalid=0, ms=100) for i in range(n)]
        for key, values in changes.items():
            for row, value in zip(out, values):
                row[key] = value
        return out
    def decide(n=9, **changes):
        return b.verdict(rows(), rows(n, **changes))
    on = "on for this kind of task"
    return (decide(8, solved=[2]*8) == "not enough to tell" and decide(invalid=[1]) == "not enough to tell"
            and decide(solved=[2]*5) == on and decide(solved=[2]*4) == "off" and decide(solved=[2]) == "off"
            and decide(solved=[2]*5 + [0]) == "off" and decide(solved=[2]*5, spread=[1]*5) == "off"
            and decide(ms=[80]*9) == on and decide(ms=[81]*9) == "off"
            and decide(ms=[10]*2) == "off"  # one slow provider minute is not a saving
            and decide(ms=[70]*9, spread=[1]) == "off" and decide(solved=[0], ms=[10]*9) == "off"
            and decide(ms=[10]*9, shown=[0]*9) == "off")


check("minimum sample", "bench_sharing", "len(pairs) < MIN_PAIRS", "len(pairs) < 8", decisions)
check("luck is not a result", "bench_sharing", "* 20 <=", "* 10 <=", decisions)
check("spread outweighs gains", "bench_sharing", "gain > spread", "gain >= spread", decisions)
check("20 percent boundary", "bench_sharing", "* 5 <=", "* 5 <", decisions)


def lifecycle(b):
    root = Path.cwd() / ("experiment-" + str(len(list(Path.cwd().glob("experiment-*")))))
    log = []
    def fake(directory, first, briefs, draft, args):
        log.append((first, draft))
        return [[23, 123, True], [23, 223, False]], 100
    b.pair = fake
    def run(*args):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return b.main(["unused", str(root), *args])
    run("--kind", "map")
    if log or root.exists():
        return False
    try:
        run("--run")
        return False
    except SystemExit as exc:
        if exc.code != 2:
            return False
    run("--kind", "map", "--run", "--budget", "4")
    record = next(root.glob("bench/sharing/*/run.json"))
    rid = record.parent.name
    data = json.loads(record.read_bytes())
    if data["state"] != "paused_at_budget" or log != [(0, True), (2, False)]:
        return False
    data.update(state="running", reserved=8)  # crash after reservation
    record.write_text(json.dumps(data))
    run("--resume", rid, "--run", "--budget", "12")
    resumed = json.loads(record.read_bytes())
    if resumed["rows"][:1] != data["rows"] or log[2:] != [(8, True), (10, False)]:
        return False
    run("--cancel", rid)
    if json.loads(record.read_bytes())["state"] != "stopped" or len(log) != 4:
        return False
    run("--kind", "bugs", "--run", "--budget", "108")
    complete = next(p for p in root.glob("bench/sharing/*/run.json") if p != record)
    result = json.loads(complete.read_bytes())
    return result["state"] == "finished" and len(result["rows"]) == 27 and len(log) == 58


check("reserve before replay and stop", "bench_sharing", "start_at + CALLS >", "start_at + CALLS >=", lifecycle)
check("cancel while paused", "bench_sharing", 'run["state"] = "stopped"', 'run["state"] = "failed"', lifecycle)
check("finish all arms", "bench_sharing", 'run["state"] = "finished"', 'run["state"] = "failed"', lifecycle)
print(f"RESULT: {passed} passed, 0 failed")
PY
