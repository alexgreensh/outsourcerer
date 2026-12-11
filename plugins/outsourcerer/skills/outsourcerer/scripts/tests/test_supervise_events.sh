#!/usr/bin/env bash
# sealed-run-requires: process-inspection
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_supervise_events.sh -- supervise stops crying wolf and never misses a local hand-in (2026-12-11).
#  D11 a lane added with `lane add --repo <local clone>` that committed READY without pushing read
#      "never started: no push after 45m" (the poll read only the remote).
#  D12 a tmux lane that committed READY in its worktree was autonudged 5 minutes later.
#  D13 events kept firing for sessions ended by `session stop`, and "approval still held" for menus
#      already answered.
#  bg  "idle while its background shell still runs" was called stalled while that shell was a test run
#      burning CPU.
# Real git repos, real processes for the CPU reading, real supervise for the delivery path. tmux is a
# file-backed fake (pane = <id>.screen, cwd = <id>.cwd, pid = <id>.pid). Clock: OSRC_NOW/OSRC_TIME_UNIT.
# Run: nice -n 10 bash test_supervise_events.sh
set -uo pipefail
export OSRC_CARD_GUARD=0
HERE="$(cd "$(dirname "$0")" && pwd)"; SD="${OSRC_TEST_SRC:-$HERE/..}"; SRC="$SD/outsourcerer.sh"; FX="$HERE/fixtures/supervise"
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-sv-events.XXXXXX")" || { echo "FAIL: scratch" >&2; exit 1; }; PIDS=""
trap 'for p in $PIDS; do for c in $(pgrep -P "$p" 2>/dev/null); do pkill -P "$c" 2>/dev/null; kill "$c" 2>/dev/null; done; kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
no() { echo "FAIL: $1"; fail=$((fail+1)); }
mkdir -p "$TMP/bin" "$TMP/panes" "$TMP/home"
cat > "$TMP/bin/tmux" <<'EOF'
#!/bin/bash
D="${FAKE_TMUX_DIR:?}"; cmd="$1"; shift; t=""; fmt=""
while [ "$#" -gt 0 ]; do case "$1" in -t) t="$2"; shift 2 ;; -p) shift ;; -*) shift ;; *) fmt="$1"; shift ;; esac; done
t="${t#=}"; t="${t%%:*}"
case "$cmd" in
  has-session) [ -f "$D/$t.screen" ] ;;
  capture-pane) [ -f "$D/$t.screen" ] && cat "$D/$t.screen" ;;
  display-message|display)
    case "$fmt" in
      *pane_current_path*) [ -f "$D/$t.cwd" ] && cat "$D/$t.cwd" || exit 1 ;;
      *pane_pid*) [ -f "$D/$t.pid" ] && cat "$D/$t.pid" || exit 1 ;;
      *) exit 1 ;;
    esac ;;
  send-keys) echo "send-keys $t" >> "$D/keys.log" ;;
  list-panes) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/tmux"
export PATH="$TMP/bin:$PATH" FAKE_TMUX_DIR="$TMP/panes" HOME="$TMP/home" OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_STREAM=1
export OSRC_CLAUDE_PROJECTS_DIR="$TMP/projects" OSRC_CLAUDE_SESSIONS_DIR="$TMP/ccsessions"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID OSRC_SESSION_REGISTRY
export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME/sessions"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
set +e
export OSRC_TIME_UNIT=1 OSRC_REMOTE_POLL_SECS=0 OSRC_SELF=osrc OSRC_REMOTE_STALL=90 OSRC_REMOTE_NEVER_START=45
reg() { # <session> <event> [receipt] [epoch]
  jq -cn --arg id "$1" --arg ev "$2" --arg r "${3:-}" --arg ts "$(date -u -r "${4:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@${4:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ)" \
    '{event:$ev,session_id:$id,provider:"cc",model:"haiku",receipt:$r,ts:$ts}' >> "$OSRC_HOME/sessions/registry.jsonl"; }
commit() { git -C "$1" commit -q --allow-empty -m "$2"; }

echo "=== D11: a lane added with a local clone sees a READY commit that was never pushed ==="
git -c init.defaultBranch=main init -q --bare "$TMP/origin.git"
git -c init.defaultBranch=main clone -q "$TMP/origin.git" "$TMP/work" 2>/dev/null
commit "$TMP/work" "base"; git -C "$TMP/work" push -q origin HEAD:main 2>/dev/null
git -C "$TMP/work" checkout -q -b lane/a
commit "$TMP/work" "lane a: the fix READY"
export OSRC_NOW=1000000
( cd "$TMP/work" && cmd_lane add la --branch lane/a --repo . ) >/dev/null 2>&1
[ "$(jq -r .repo "$OSRC_HOME/remote/la.json")" = "$(cd "$TMP/work" && pwd)" ] && ok "a relative --repo path is stored absolute" || no "repo: $(jq -r .repo "$OSRC_HOME/remote/la.json")"
OSRC_NOW=$((1000000 + 46)); export OSRC_NOW
out="$(osrc_remote_events 2>&1)"
grep -q 'never started' <<<"$out" && no "local READY commit read as never started: $out" || ok "no 'never started' for a lane that committed READY locally"
grep -q '^EVENT done la .*READY .* on lane/a' <<<"$out" && ok "the local READY commit is reported READY (queued for review)" || no "no READY event: $out"
[ "$(osrc_remote_state la)" = ready ] && ok "lane state is ready" || no "state $(osrc_remote_state la)"
[ "$(jq -r .head "$OSRC_HOME/remote/la.json")" = "$(git -C "$TMP/work" rev-parse HEAD)" ] && ok "head is the local tip" || no "head $(jq -r .head "$OSRC_HOME/remote/la.json")"
# Pushed WIP, then a local READY on top: the local tip (a descendant) wins.
git -C "$TMP/work" checkout -q -b lane/b main; commit "$TMP/work" "wip"; git -C "$TMP/work" push -q origin lane/b 2>/dev/null
commit "$TMP/work" "lane b done READY"
OSRC_NOW=1000000; ( cd "$TMP" && cmd_lane add lb --branch lane/b --repo "$TMP/work" ) >/dev/null 2>&1
cmd_lane poll lb >/dev/null 2>&1
[ "$(osrc_remote_state lb)" = ready ] && ok "local READY on top of a pushed WIP is ready" || no "lb state $(osrc_remote_state lb) head_msg=$(jq -r .head_msg "$OSRC_HOME/remote/lb.json")"
# A local branch BEHIND the remote is ignored: the remote's newer push is the head.
git -C "$TMP/work" checkout -q -b lane/c main; commit "$TMP/work" "c1"; commit "$TMP/work" "c2 READY"; git -C "$TMP/work" push -q origin lane/c 2>/dev/null
git -C "$TMP/work" reset -q --hard HEAD~1
( cd "$TMP" && cmd_lane add lc --branch lane/c --repo "$TMP/work" ) >/dev/null 2>&1; cmd_lane poll lc >/dev/null 2>&1
[ "$(jq -r .head_msg "$OSRC_HOME/remote/lc.json")" = "c2 READY" ] && [ "$(jq -r '.head_src // ""' "$OSRC_HOME/remote/lc.json")" = "" ] \
  && ok "a local branch behind the remote does not replace the remote head" || no "lc head_msg=$(jq -r .head_msg "$OSRC_HOME/remote/lc.json")"
# Control: a lane with no branch anywhere still reports never started.
OSRC_NOW=1000000; ( cd "$TMP" && cmd_lane add ln --branch lane/none --repo "$TMP/work" ) >/dev/null 2>&1
OSRC_NOW=$((1000000 + 46)); out="$(osrc_remote_events 2>&1)"
grep -q '^EVENT failed ln .*never started' <<<"$out" && ok "control: a lane that never committed is still 'never started'" || no "control lost: $out"

echo "=== D13: no events for a session its owner stopped ==="
OSRC_NOW=1000000; ( cd "$TMP" && cmd_lane add ls1 --branch lane/none2 --repo "$TMP/work" ) >/dev/null 2>&1
reg ls1 start; reg ls1 end stopped
OSRC_NOW=$((1000000 + 46)); out="$(osrc_remote_events 2>&1)"
grep -q 'ls1' <<<"$out" && no "a stopped session still fires: $out" || ok "stopped session: no 'never started'"
OSRC_NOW=$((1000000 + 200)); out="$(osrc_remote_events 2>&1)"
grep -q 'ls1' <<<"$out" && no "a stopped session still fires later: $out" || ok "stopped session: no 'stalled' later either"
reg lc2 start; reg lc2 end crash-reap
_sv_target_stopped lc2 && no "a crash-reap counted as a stop" || ok "a crash-reap is not a stop (still reported)"
unset OSRC_NOW

echo "=== D13: delivery drops rows nobody can act on ==="
cp "$FX/cc-idle-after-work.txt" "$TMP/panes/p1.screen"
cp "$FX/codex-approval.ansi" "$TMP/panes/p2.screen"
reg st1 start; reg st1 end stopped
T="$(printf '\t')"
rows="7${T}100${T}stalled${T}st1${T}idle${T}n${T}r1
5${T}101${T}done${T}st1${T}READY${T}n${T}r2
1${T}102${T}approval${T}p1${T}still held, waiting 9m${T}n${T}r3
1${T}103${T}approval${T}p2${T}held${T}n${T}r4
6${T}104${T}idle${T}p1${T}idle${T}n${T}r5"
out="$(_sv_rows_live "$rows")"
grep -q 'r1$' <<<"$out" && no "stalled row for a stopped session delivered" || ok "row about a stopped session is dropped"
grep -q 'r2$' <<<"$out" && ok "a hand-in (done) row for a stopped session is still delivered" || no "done row dropped: $out"
grep -q 'r3$' <<<"$out" && no "approval row delivered for a pane with no menu open" || ok "approval row for an answered menu is dropped"
grep -q 'r4$' <<<"$out" && ok "approval row for a menu still open is delivered" || no "open approval dropped: $out"
grep -q 'r5$' <<<"$out" && ok "other rows pass" || no "idle row dropped: $out"
# Wired into a real supervise: a stale approval row logged before `session stop` is not printed.
export OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_CONFIRM=0 OSRC_SUPERVISE_SETTLE=0 OSRC_SUPERVISE_TICK_SECS=86400
mkdir -p "$OSRC_HOME/owners/S" "$OSRC_HOME/supervise/S" "$OSRC_HOME/lanes"; date +%s > "$OSRC_HOME/supervise/S/tick.time"
: > "$OSRC_HOME/owners/S/st2"; reg st2 start
_sv_append approval st2 "still held, waiting 12m (rule): rm -rf build" "next" supervise S
reg st2 end stopped
out="$(env -u OSRC_SOURCED perl -e 'alarm shift; exec @ARGV' 150 "$SRC" supervise --session S 2>/dev/null)"
grep -q '^EVENT done all' <<<"$out" && ! grep -q '^EVENT approval st2' <<<"$out" && ok "supervise: no stale approval for a stopped session" || no "supervise delivered a stale approval, or nothing: [$out]"
grep -q '^EVENT done all .*stopped: st2' <<<"$out" && ok "supervise: the stopped lane settles as stopped" || no "supervise: [$out]"

echo "=== D12: a READY commit in the pane's worktree is a hand-in, not a stall ==="
git -c init.defaultBranch=main init -q "$TMP/wt"; commit "$TMP/wt" "start"
cp "$FX/cc-idle-after-work.txt" "$TMP/panes/r1.screen"; printf '%s\n' "$TMP/wt" > "$TMP/panes/r1.cwd"
reg r1 start "" $(( $(date +%s) - 600 ))
out="$(_sv_target_screen r1)"; [ "$(head -1 <<<"$out")" = idle ] && ok "no READY commit: idle" || no "no-READY: [$out]"
commit "$TMP/wt" "events: the fix. READY"
out="$(_sv_target_screen r1)"
[ "$(head -1 <<<"$out")" = done ] && grep -q 'READY commit .* on ' <<<"$out" && ok "READY commit in its worktree -> done" || no "READY commit: [$out]"
[ "$(_sv_done_fp r1)" = "commit:$(git -C "$TMP/wt" rev-parse HEAD)" ] && ok "the done event is keyed on the commit" || no "fp: $(_sv_done_fp r1)"
# The stall path: screen unchanged for 10 minutes. Before: an autonudge. Now: EVENT done, no nudge.
printf '#!/bin/sh\necho "$1" >> %s/nudges\n' "$TMP" > "$TMP/bin/nudge"; chmod +x "$TMP/bin/nudge"; export OSRC_NUDGE_SEND_CMD="$TMP/bin/nudge"
now="$(date +%s)"; h="$(_sv_pane_text r1 "$(_osrc_screen_capture r1)" | cksum | awk '{print $1}')"
mkdir -p "$OSRC_HOME/lanes/state"; echo "$h $((now - 600)) idle $h $((now - 600)) - 0" > "$OSRC_HOME/lanes/state/r1"
_sv_observe r1 "$now" supervise S   # a new kind (done) is confirmed on the next read
_sv_observe r1 "$now" supervise S
[ "$SV_K" = done ] && [ ! -s "$TMP/nudges" ] && ok "READY-committed idle lane: EVENT done, no autonudge" || no "SV_K=$SV_K D=$SV_D nudges=$(cat "$TMP/nudges" 2>/dev/null)"
# A READY commit from before the latest working stretch is an earlier round: not a hand-in.
echo "$(( now + 5 )) $(( now + 5 )) working" > "$OSRC_HOME/lanes/state/r1.stretch"
out="$(_sv_target_screen r1)"; [ "$(head -1 <<<"$out")" = idle ] && ok "a READY commit older than the latest working stretch is not a hand-in" || no "old READY: [$out]"
rm -f "$OSRC_HOME/lanes/state/r1.stretch"

echo "=== bg: an idle lane whose background shell burns CPU is not stalled ==="
# A real engine-shaped tree: perl (the engine) -> bash (its background shell) -> work. Plus a busy
# non-shell child (an MCP server look-alike), which must not count.
cat > "$TMP/eng.pl" <<'EOF'
my $mode = shift;
if (fork() == 0) { exec "perl", "-e", '$e = time + 1800; 1 while time < $e' }
if ($mode eq "busy") { if (fork() == 0) { exec "bash", "-c", 'e=$((SECONDS+1800)); while [ $SECONDS -lt $e ]; do :; done; :' } }
else { if (fork() == 0) { exec "bash", "-c", 'sleep 1800; :' } }
sleep 1801;
EOF
perl "$TMP/eng.pl" busy & BUSY=$!; perl "$TMP/eng.pl" idle & IDLE=$!; PIDS="$BUSY $IDLE"
cp "$FX/cc-idle-bg-shell.txt" "$TMP/panes/bb.screen"; cp "$FX/cc-idle-bg-shell.txt" "$TMP/panes/bi.screen"
echo "$BUSY" > "$TMP/panes/bb.pid"; echo "$IDLE" > "$TMP/panes/bi.pid"
sleep 1
# Stall window 60m (so a CPU baseline stays valid however slow this host is); screens unchanged 28h.
export OSRC_BG_CPU_MIN_CS=1 OSRC_STALL_MIN=60
for id in bb bi; do
  now="$(date +%s)"; h="$(_sv_pane_text "$id" "$(_osrc_screen_capture "$id")" | cksum | awk '{print $1}')"
  echo "$h $((now - 100000)) - - 0 - 0" > "$OSRC_HOME/lanes/state/$id"
  _sv_observe "$id" "$now" supervise S   # first reading: baseline, no verdict
done
[ ! -s "$TMP/nudges" ] && ok "first CPU reading gives no verdict (no nudge yet)" || no "nudged on the first reading: $(cat "$TMP/nudges")"
idle_cpu0="$(_sv_tree_cpu "$IDLE")"
i=0; while [ "$i" -lt 30 ]; do sleep 1; i=$((i+1)); [ "$(_sv_tree_cpu "$BUSY")" -gt "$(awk '{print $2}' "$OSRC_HOME/lanes/state/bb.bgcpu")" ] && break; done
now="$(date +%s)"; _sv_observe bb "$now" supervise S
[ "$SV_K" != stalled ] && ! grep -q 'idle' "$TMP/nudges" 2>/dev/null && ok "busy background shell: not stalled, not nudged" || no "busy: SV_K=$SV_K D=$SV_D nudges=$(cat "$TMP/nudges" 2>/dev/null)"
read -r _ ch _ < "$OSRC_HOME/lanes/state/bb"; [ "$ch" -ge $((now - 1)) ] && ok "progress restarts the stall clock" || no "changed_at $ch, now $now"
[ "$(_sv_tree_cpu "$IDLE")" -le $(( idle_cpu0 + 5 )) ] && ok "the busy non-shell child (MCP look-alike) does not count" || no "idle tree cpu moved: $idle_cpu0 -> $(_sv_tree_cpu "$IDLE")"
_sv_observe bi "$(date +%s)" supervise S
[ -s "$TMP/nudges" ] && ok "sleeping background shell, screen unchanged 10m: stalled and autonudged (as before)" || no "idle bg: SV_K=$SV_K D=$SV_D"
# Panes whose processes cannot be read keep the old behaviour (stall on the screen clock).
rm -f "$TMP/nudges"; cp "$FX/cc-idle-bg-shell.txt" "$TMP/panes/bx.screen"
now="$(date +%s)"; h="$(_sv_pane_text bx "$(_osrc_screen_capture bx)" | cksum | awk '{print $1}')"
echo "$h $((now - 100000)) - - 0 - 0" > "$OSRC_HOME/lanes/state/bx"; _sv_observe bx "$now" supervise S
[ -s "$TMP/nudges" ] && ok "no pane pid: stalls on the screen clock as before" || no "bx: SV_K=$SV_K"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
