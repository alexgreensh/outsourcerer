#!/usr/bin/env bash
# sealed-run-requires: process-inspection
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_blind_turn_guard.sh — the orchestrator must not end its turn blind while live delegated work
# needs a human.
#
# The diagnosed failure: four delegated sessions sat parked on approval prompts for over an hour
# while the orchestrator's turn ended silently. Nothing was broken — the orchestrator simply walked
# away without checking, and the user found it by accident. The blind-turn guard fires at the exact
# moment of walking away and refuses to end blind. This test proves:
#   - a delegate ALIVE but BLOCKED awaiting input is reported as "WAITING ON YOU", DISTINCTLY from
#     a delegate that is genuinely working (silence — never block a healthy fleet), and DISTINCTLY
#     from a delegate that is stalled ("MAYBE STUCK").
#   - silence when everything is working, silence when only terminal work exists, silence when there
#     is no fleet view yet, and silence under the OSRC_BLIND_TURN_GUARD=0 escape hatch.
#   - the guard is a single bounded pass (no per-session subprocess fan-out).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }

FIXTURE="$(mktemp -d "${TMPDIR%/}/.test-blind-turn.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'kill "${live_pid:-}" 2>/dev/null || true; rm -rf "$FIXTURE"' EXIT
export OSRC_HOME="$FIXTURE/home"
# The real-collect cases below must not fold this host's actual Claude sessions
# into the fixture's fleet view.
export OSRC_CLAUDE_SESSIONS_DIR="$FIXTURE/claude-sessions"
export OSRC_CLAUDE_PROJECTS_DIR="$FIXTURE/claude-projects"
mkdir -p "$OSRC_HOME" "$OSRC_CLAUDE_SESSIONS_DIR" "$OSRC_CLAUDE_PROJECTS_DIR"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# Source the script to call _blind_turn_guard directly. The guard reads the fleet snapshot file
# ($OSRC_FLEET_SNAPSHOT, derived from OSRC_HOME) — it does NOT re-collect, so we control the view.
set --; . "$SRC" >/dev/null 2>&1

SNAP="$OSRC_FLEET_SNAPSHOT"
export CLAUDE_CODE_SESSION_ID=caller-sess
mine="$OSRC_HOME/owners/caller-sess"
mkdir -p "$mine" "$OSRC_HOME/owners/some-other-sess"
for target in job-7 job-8 job-9 job-1 sess-42 caller-sess; do : > "$mine/$target"; done
: > "$OSRC_HOME/owners/some-other-sess/caller-sess"
write_snapshot() { # <items-json-array>
  ( umask 077; printf '%s\n' "$1" > "$SNAP" ) 2>/dev/null
}
# Build a schema_version:"1" snapshot with the given item objects.
snapshot_with() { # <item-json>...
  local items='['; local first=1
  for it in "$@"; do
    [ "$first" = 1 ] && first=0 || items="$items,"
    items="$items$it"
  done
  items="$items]"
  jq -cn --argjson items "$items" '{schema_version:"1",generation:"g",captured_at:(now|todateiso8601),items:$items}'
}

# Item builders. The guard keys off .state (and .owner for the action wording).
managed_blocked='{"owner":"managed","job_id":"job-7","session_id":null,"state":"blocked?","state_label":"Waiting on you","waiting_for":"approval prompt","display_name":"ship the fix","cwd":"/repo"}'
managed_working='{"owner":"managed","job_id":"job-8","session_id":null,"state":"working","state_label":"Working","waiting_for":null,"display_name":"building","cwd":"/repo"}'
managed_stalled='{"owner":"managed","job_id":"job-9","session_id":null,"state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"silent runner","cwd":"/repo"}'
peer_blocked='{"owner":"cc-peer","job_id":null,"session_id":"sess-42","state":"blocked?","state_label":"Waiting on you","waiting_for":"transcript permission prompt","display_name":"review PR","cwd":"/repo"}'
managed_done='{"owner":"managed","job_id":"job-1","session_id":null,"state":"done","state_label":"Done","waiting_for":null,"display_name":"finished","cwd":"/repo"}'

# --- a blocked-awaiting-input delegate is reported, a working one is NOT (the diagnosed case) ---
write_snapshot "$(snapshot_with "$managed_blocked" "$managed_working")"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] \
  && ok "guard REFUSES (rc=7) when a live delegate is blocked awaiting input" \
  || bad "guard did not refuse on a blocked delegate (rc=$rc)"
grep -q 'WAITING ON YOU' <<<"$out" \
  && ok "a blocked delegate is named 'WAITING ON YOU'" \
  || bad "blocked delegate was not labeled as waiting on you"
grep -q 'job-7' <<<"$out" \
  && ok "the blocked delegate is named by id" \
  || bad "the blocked delegate id was not named"
grep -q 'approval prompt' <<<"$out" \
  && ok "what the delegate is awaiting is surfaced" \
  || bad "the awaiting reason was not surfaced"
grep -q 'watch job-7' <<<"$out" \
  && ok "the notice names the exact command to start watching the blocked job" \
  || bad "the blocked delegate did not give a watch command"
# A working delegate must NOT be surfaced — silence on the healthy part of the fleet.
grep -q 'job-8' <<<"$out" \
  && bad "a WORKING delegate was surfaced (a healthy fleet must stay silent)" \
  || ok "a working delegate is NOT surfaced (silence on healthy work)"
grep -qi 'working' <<<"$out" \
  && bad "the word 'working' leaked into the guard notice" \
  || ok "no 'working' wording in the refusal (blocked is distinct from working)"

# --- a blocked cc-peer gives the peer action (session reply / fleet show), not the job action ---
write_snapshot "$(snapshot_with "$peer_blocked")"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && ok "guard refuses on a blocked cc-peer delegate" || bad "guard did not refuse on a blocked peer (rc=$rc)"
grep -q 'session reply sess-42' <<<"$out" \
  && ok "blocked peer names 'session reply <id>' as the answer command" \
  || bad "blocked peer did not name the session reply command"
grep -q 'fleet show sess-42' <<<"$out" \
  && ok "blocked peer names 'fleet show <id>' to inspect" \
  || bad "blocked peer did not name the fleet show command"

# --- a stalled delegate is reported DISTINCTLY (MAYBE STUCK, not WAITING ON YOU) ---
write_snapshot "$(snapshot_with "$managed_stalled")"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && ok "guard refuses on a stalled (unresponsive) delegate" || bad "guard did not refuse on a stalled delegate (rc=$rc)"
grep -q 'MAYBE STUCK' <<<"$out" \
  && ok "a stalled delegate is named 'MAYBE STUCK'" \
  || bad "a stalled delegate was not labeled as maybe stuck"
grep -q 'WAITING ON YOU' <<<"$out" \
  && bad "a stalled delegate was mislabeled as 'WAITING ON YOU' (stalled must be distinct from blocked)" \
  || ok "stalled and blocked are reported distinctly"
grep -q 'explain job-9' <<<"$out" \
  && ok "the stalled delegate names 'explain <id>' to diagnose" \
  || bad "the stalled delegate did not name the explain command"

# --- silence when everything is genuinely working (never block a healthy fleet) ---
write_snapshot "$(snapshot_with "$managed_working")"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "silence + rc=0 when the only live delegate is working" \
  || bad "a healthy working fleet was not silent (rc=$rc, out=$(printf '%s' "$out" | head -1))"

# --- silence when only terminal work exists ---
write_snapshot "$(snapshot_with "$managed_done")"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "silence when only terminal (done) work exists" \
  || bad "terminal work triggered the guard (rc=$rc)"

# --- a TERMINAL blocked job is not "waiting on you" (a devin job that ended permission-blocked
# would otherwise trip the guard on every run/edit/bg/loop call until its dir was cleaned).
# These cases drive the REAL path (job dir -> _fleet_snapshot_collect -> _fleet_snapshot_write ->
# _blind_turn_guard) because the behaviour lives in collection, not in the guard's selection.
newjob() { # <id> - minimal managed-job dir for collection
  : > "$mine/$1"
  local jd="$OSRC_JOBS/$1"; mkdir -p -m 700 "$jd"
  jq -cn --arg id "$1" '{id:$id,provider:"devin",verb:"run",model:"swe-2-high",lane:"dv"}' > "$jd/meta.json"
  : > "$jd/.startmark"; : > "$jd/.fsmark"; : > "$jd/out.log"
}
dead_pid="$(osrc_test_dead_pid)"; dead_spid="$dead_pid"   # provably dead (lib_scratch.sh)
collect_and_write() { _fleet_snapshot_write "$(_fleet_snapshot_collect)"; }
job_state() { jq -r --arg j "$1" '.items[] | select(.job_id==$j) | .state' "$SNAP"; }

# permission-blocked verdict, exit recorded, process gone: parked-looking but terminal.
newjob term-pb
echo permission-blocked > "$OSRC_JOBS/term-pb/status"; echo 3 > "$OSRC_JOBS/term-pb/exit"
echo "$dead_pid" > "$OSRC_JOBS/term-pb/pid"; echo "$dead_spid" > "$OSRC_JOBS/term-pb/supervisor_pid"
collect_and_write
[ "$(job_state term-pb)" = "stopped" ] \
  && ok "terminal permission-blocked job shows as 'stopped', not a live prompt" \
  || bad "terminal permission-blocked job state is '$(job_state term-pb)' (expected stopped)"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q 'WAITING' <<<"$out" \
  && ok "a terminal permission-blocked job does NOT trip the guard" \
  || bad "terminal permission-blocked job still trips the guard (rc=$rc): $out"
rm -rf "$OSRC_JOBS/term-pb"

# OSRC::BLOCKED is stored as status `blocked`; a dead one is the same terminal class.
newjob term-blk
echo blocked > "$OSRC_JOBS/term-blk/status"; echo 3 > "$OSRC_JOBS/term-blk/exit"
echo "$dead_pid" > "$OSRC_JOBS/term-blk/pid"
collect_and_write
[ "$(job_state term-blk)" = "stopped" ] \
  && ok "terminal blocked (OSRC::BLOCKED) job shows as 'stopped'" \
  || bad "terminal blocked job state is '$(job_state term-blk)' (expected stopped)"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q 'WAITING' <<<"$out" \
  && ok "a terminal OSRC::BLOCKED job does NOT trip the guard" \
  || bad "terminal OSRC::BLOCKED job still trips the guard (rc=$rc): $out"
rm -rf "$OSRC_JOBS/term-blk"

# The same dir shape with status done? is terminal too; it must stay silent end to end.
newjob term-done
echo 'done?' > "$OSRC_JOBS/term-done/status"; echo 2 > "$OSRC_JOBS/term-done/exit"
echo "$dead_pid" > "$OSRC_JOBS/term-done/pid"
collect_and_write
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "a terminal done? job stays silent through the real collect path" \
  || bad "terminal done? job triggered the guard (rc=$rc): $out"
rm -rf "$OSRC_JOBS/term-done"

# ...but a job that is genuinely ALIVE and parked on a prompt must still be reported exactly
# as before: status blocked, no exit file, and a live delegate pid.
sleep 60 & live_pid=$!
newjob live-blk
echo blocked > "$OSRC_JOBS/live-blk/status"; echo "$live_pid" > "$OSRC_JOBS/live-blk/pid"
collect_and_write
[ "$(job_state live-blk)" = "blocked" ] \
  && ok "a live blocked job keeps the 'blocked' fleet state" \
  || bad "live blocked job state is '$(job_state live-blk)' (expected blocked)"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'live-blk' <<<"$out" && grep -q 'WAITING ON YOU' <<<"$out" \
  && ok "a LIVE blocked job still refuses (rc=7) and is named WAITING ON YOU" \
  || bad "live blocked job was not reported (rc=$rc): $out"
kill "$live_pid" 2>/dev/null; live_pid=""; rm -rf "$OSRC_JOBS/live-blk"

# --- start-time identity is locale-consistent: ps LOCALIZES lstart ("Sat Oct 10 ..." under C,
# "sam. 10 oct. ..." under fr_FR), so the recorded pid_start may be the LC_ALL=C rendering
# (the current _supervise writer) or the plain-locale rendering of the SAME process (job dirs
# written by the previous release). A live blocked job must stay reported under either; only a
# genuinely different start time (recycled pid) may prove death. Real sleep, killed by pid.
sleep 60 & loc_pid=$!
# Not `locale -a | grep -q`: under pipefail the early-exiting grep SIGPIPEs locale's large
# output (rc 141) and the check would read as "not installed". Capture, then match.
_locs="$(locale -a 2>/dev/null)"
_locale_fr=0; case "$_locs" in *"fr_FR.UTF-8"*) _locale_fr=1 ;; esac
# Each <locale> x <writer> pair: the record must match the live process either way.
newjob loc-c-new
echo blocked > "$OSRC_JOBS/loc-c-new/status"; echo "$loc_pid" > "$OSRC_JOBS/loc-c-new/pid"
LC_ALL=C ps -o lstart= -p "$loc_pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]][[:space:]]*/ /g' > "$OSRC_JOBS/loc-c-new/pid_start"
collect_and_write
[ "$(job_state loc-c-new)" = "blocked" ] \
  && ok "C-locale record (current writer) keeps a live blocked job reported" \
  || bad "C-locale record flipped a live job to '$(job_state loc-c-new)' (expected blocked)"
rm -rf "$OSRC_JOBS/loc-c-new"
if [ "$_locale_fr" = 1 ]; then
  newjob loc-fr-old
  echo blocked > "$OSRC_JOBS/loc-fr-old/status"; echo "$loc_pid" > "$OSRC_JOBS/loc-fr-old/pid"
  LC_TIME=fr_FR.UTF-8 ps -o lstart= -p "$loc_pid" 2>/dev/null | tr -s ' ' > "$OSRC_JOBS/loc-fr-old/pid_start"
  collect_and_write
  [ "$(job_state loc-fr-old)" = "blocked" ] \
    && ok "fr_FR plain-locale record (previous-release writer) still matches its live process" \
    || bad "fr_FR record flipped a LIVE job to '$(job_state loc-fr-old)' (expected blocked — locale mismatch killed the identity match)"
  rm -rf "$OSRC_JOBS/loc-fr-old"
  newjob loc-fr-new
  echo blocked > "$OSRC_JOBS/loc-fr-new/status"; echo "$loc_pid" > "$OSRC_JOBS/loc-fr-new/pid"
  LC_ALL=C LC_TIME=fr_FR.UTF-8 ps -o lstart= -p "$loc_pid" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]][[:space:]]*/ /g' > "$OSRC_JOBS/loc-fr-new/pid_start"
  collect_and_write
  [ "$(job_state loc-fr-new)" = "blocked" ] \
    && ok "C-locale record written under a fr_FR env (LC_ALL wins) keeps the job reported" \
    || bad "fr_FR-env C record flipped a live job to '$(job_state loc-fr-new)' (expected blocked)"
  rm -rf "$OSRC_JOBS/loc-fr-new"
else
  echo "SKIP: fr_FR.UTF-8 locale not installed; plain-locale record cases not exercised"
fi
# A recorded start that truly differs proves a RECYCLED pid: the only case allowed to stop it.
newjob loc-recycled
echo blocked > "$OSRC_JOBS/loc-recycled/status"; echo "$loc_pid" > "$OSRC_JOBS/loc-recycled/pid"
printf 'Thu Jan  1 00:00:00 2020\n' > "$OSRC_JOBS/loc-recycled/pid_start"
collect_and_write
[ "$(job_state loc-recycled)" = "stopped" ] \
  && ok "a recorded start that differs from the live process (recycled pid) proves death" \
  || bad "differing start record left the job '$(job_state loc-recycled)' (expected stopped)"
rm -rf "$OSRC_JOBS/loc-recycled"
kill "$loc_pid" 2>/dev/null; loc_pid=""

# A blocked dir with NO recorded pid and NO exit file cannot be proven terminal, so the fleet
# errs toward reporting it rather than hiding possibly-live work (the same convention
# _reconcile_status uses: no liveness evidence is not proof of death).
newjob unproven-blk
echo blocked > "$OSRC_JOBS/unproven-blk/status"
collect_and_write
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'unproven-blk' <<<"$out" \
  && ok "an unverifiably-terminal blocked job still refuses (fails toward reporting)" \
  || bad "unverifiable blocked job was hidden (rc=$rc): $out"
rm -rf "$OSRC_JOBS/unproven-blk"

# A pid file whose content is not exactly one unsigned integer is not liveness
# evidence at all, so it cannot prove the job dead either: garbage or multiline pid
# file content must never read as "dead" and hide the job as `stopped`. Each corrupt
# shape must keep the job reported.
for shape in garbage multiline negative; do
  newjob "corrupt-$shape"
  echo blocked > "$OSRC_JOBS/corrupt-$shape/status"
  case "$shape" in
    garbage)   printf 'not-a-pid' > "$OSRC_JOBS/corrupt-$shape/pid" ;;
    multiline) printf '11111\n22222\n' > "$OSRC_JOBS/corrupt-$shape/pid" ;;
    negative)  printf -- '-1' > "$OSRC_JOBS/corrupt-$shape/pid" ;;
  esac
  collect_and_write
  [ "$(job_state "corrupt-$shape")" = "blocked" ] \
    && ok "blocked job with $shape pid file stays 'blocked' (corrupt is not dead)" \
    || bad "blocked job with $shape pid file shows '$(job_state corrupt-$shape)' (corrupt data must not prove death)"
  rm -rf "$OSRC_JOBS/corrupt-$shape"
done

# A live pid is only the job's process while its start time agrees with the
# recorded pid_start (the _reconcile_status discipline): a mismatched start
# means the recorded pid was recycled by an unrelated process, and a recycled
# pid must not keep a dead job "blocked" forever.
sleep 60 & live_pid=$!
newjob recycled-pid
echo blocked > "$OSRC_JOBS/recycled-pid/status"; echo "$live_pid" > "$OSRC_JOBS/recycled-pid/pid"
echo 'Sun Jan  1 00:00:00 1990' > "$OSRC_JOBS/recycled-pid/pid_start"
collect_and_write
[ "$(job_state recycled-pid)" = "stopped" ] \
  && ok "a recycled (start-time-mismatched) live pid counts as dead: job shows 'stopped'" \
  || bad "recycled-pid job state is '$(job_state recycled-pid)' (expected stopped)"
# ...while a live pid whose recorded start matches the real start stays live.
ps -o lstart= -p "$live_pid" 2>/dev/null | tr -s ' ' > "$OSRC_JOBS/recycled-pid/pid_start"
collect_and_write
[ "$(job_state recycled-pid)" = "blocked" ] \
  && ok "a live pid whose pid_start matches stays 'blocked'" \
  || bad "start-matched live pid shows '$(job_state recycled-pid)' (expected blocked)"
kill "$live_pid" 2>/dev/null; live_pid=""; rm -rf "$OSRC_JOBS/recycled-pid"

# A status file carrying a stray CR (foreign writer, Windows edit) still names
# the blocked family: whitespace around the token must not change classification
# into 'unknown' and hide live blocked work.
newjob crlf-status
printf 'blocked\r\n' > "$OSRC_JOBS/crlf-status/status"; echo "$dead_pid" > "$OSRC_JOBS/crlf-status/pid"
collect_and_write
[ "$(job_state crlf-status)" = "stopped" ] \
  && ok "a CRLF 'blocked' status still classifies (terminal -> stopped)" \
  || bad "CRLF status shows '$(job_state crlf-status)' (whitespace changed classification)"
rm -rf "$OSRC_JOBS/crlf-status"

# --- silence when there is no fleet view yet (the heartbeat owns collection; guard does not collect) ---
rm -f "$SNAP"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "silence when no snapshot exists (guard does not re-collect)" \
  || bad "a missing snapshot was not silent (rc=$rc)"

# --- the escape hatch disables the guard even with blocked work present ---
write_snapshot "$(snapshot_with "$managed_blocked")"
out="$(OSRC_BLIND_TURN_GUARD=0 _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "OSRC_BLIND_TURN_GUARD=0 silences the guard (escape hatch)" \
  || bad "the escape hatch did not silence the guard (rc=$rc)"

# --- the caller's own Claude Code session is not a delegate. Recorded case: every outsourcerer call
# from one session printed "1 live delegate(s) need you ... <that session's id> MAYBE STUCK", because
# the orchestrator shows up in the snapshot as a cc-peer that reads unresponsive? while it waits on a
# long tool call. It is excluded by its PID being one of this process's ancestors, or by
# CLAUDE_CODE_SESSION_ID. A bare sid match is not proof of self: the env var is inherited by every
# process the session spawns (a tmux server, later panes), so a shell in such a pane shares the sid
# while the real session with that sid is a DIFFERENT, possibly stuck, peer. When the ancestor walk
# is usable, a sid-matched row must also prove it by pid ancestry. ---
far_pid="$(osrc_test_dead_pid)"   # provably dead, never an ancestor (lib_scratch.sh)
# The real caller row: same sid as the env var AND a pid that sits in our ancestry.
peer_self_stuck='{"owner":"cc-peer","job_id":null,"session_id":"caller-sess","pid":'"$$"',"state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"orchestrator","cwd":"/repo"}'
# A peer whose sid matches but whose pid is NOT an ancestor (the actual stuck peer).
peer_sid_only_stuck='{"owner":"cc-peer","job_id":null,"session_id":"caller-sess","pid":'"$far_pid"',"state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"orchestrator","cwd":"/repo"}'
# A sid-matched row with no pid at all cannot be disproven; it stays excluded.
peer_nopid_stuck='{"owner":"cc-peer","job_id":null,"session_id":"caller-sess","state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"orchestrator","cwd":"/repo"}'
write_snapshot "$(snapshot_with "$peer_self_stuck")"
out="$(CLAUDE_CODE_SESSION_ID=caller-sess _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "the caller's own session (sid match + ancestor pid) is not reported as a stuck delegate" \
  || bad "the guard flagged the caller's own session (rc=$rc): $out"
write_snapshot "$(snapshot_with "$peer_sid_only_stuck")"
if ps -o ppid= -p "$$" >/dev/null 2>&1; then
  out="$(CLAUDE_CODE_SESSION_ID=caller-sess _blind_turn_guard 2>&1)"; rc=$?
  [ "$rc" = 7 ] && grep -q 'caller-sess' <<<"$out" \
    && ok "a sid-matched peer whose pid is not our ancestor is still reported (sid alone is not proof of self)" \
    || bad "a sid-matched non-ancestor peer was wrongly hidden (rc=$rc): $out"
else
  echo "SKIP: ancestor walk unusable on this host; non-ancestor sid-match case not exercised"
fi
# A dead start pid makes the walk yield itself alone, so sid-only exclusion is the fallback.
out="$(CLAUDE_CODE_SESSION_ID=caller-sess OSRC_FLEET_SELF_PID=$far_pid _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "with no usable ancestor walk, a sid match still excludes (the Git Bash fallback)" \
  || bad "the sid-only fallback did not exclude the caller (rc=$rc): $out"
write_snapshot "$(snapshot_with "$peer_nopid_stuck")"
out="$(CLAUDE_CODE_SESSION_ID=caller-sess _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "a sid-matched peer with no pid cannot be disproven and stays excluded" \
  || bad "a pid-less sid-matched peer was wrongly reported (rc=$rc): $out"
write_snapshot "$(snapshot_with "$peer_sid_only_stuck")"
out="$(CLAUDE_CODE_SESSION_ID=some-other-sess _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'caller-sess' <<<"$out" \
  && ok "a different session with the same state is still reported" \
  || bad "a non-caller stuck peer was not reported (rc=$rc)"
peer_ancestor_stuck='{"owner":"cc-peer","job_id":null,"session_id":"ancestor-sess","pid":'"$$"',"state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"orchestrator","cwd":"/repo"}'
peer_self_waiting='{"owner":"cc-peer","job_id":null,"session_id":"caller-sess","pid":'"$$"',"state":"blocked?","state_label":"Waiting on you","waiting_for":"approval","display_name":"orchestrator","cwd":"/repo"}'
write_snapshot "$(snapshot_with "$peer_self_waiting" "$managed_blocked")"
out="$(CLAUDE_CODE_SESSION_ID=caller-sess _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'job-7' <<<"$out" && ! grep -q 'caller-sess' <<<"$out" \
  && grep -q '1 live delegate' <<<"$out" \
  && ok "the caller is also excluded on the needs-you path, and real blocked work still refuses" \
  || bad "caller exclusion on the needs-you path is wrong (rc=$rc): $out"
write_snapshot "$(snapshot_with "$peer_ancestor_stuck")"
# OSRC_FLEET_SELF_PID pins the walk's start so this does not depend on `ps` being allowed here.
out="$(unset CLAUDE_CODE_SESSION_ID; OSRC_FLEET_SELF_PID=$$ _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "without the env var, a peer whose PID is our ancestor is treated as the caller" \
  || bad "the ancestor-PID fallback did not exclude the caller (rc=$rc): $out"
write_snapshot "$(snapshot_with "$peer_self_stuck" "$peer_blocked")"
out="$(CLAUDE_CODE_SESSION_ID=caller-sess _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'sess-42' <<<"$out" && ! grep -q 'caller-sess' <<<"$out" \
  && grep -q '1 live delegate' <<<"$out" \
  && ok "real delegates are still reported alongside an excluded caller, and the count drops the caller" \
  || bad "caller exclusion hid or miscounted real delegates (rc=$rc): $out"

# --- end-to-end through main: a DELEGATING command refuses to end blind (rc=7) when work is blocked.
# route_delegate is stubbed to a no-op so `run` dispatches instantly (no network) and reaches the
# turn-end hook cleanly — the guard then refuses because the snapshot has a blocked delegate.
# NOTE: OSRC_PREFLIGHT=1 can no longer stand in as the dispatch shortcut here — a route preflight is
# now (correctly) EXEMPT from the blind-turn guard, so exercising the guard must reach main by a real
# delegating dispatch, which the stub provides without a network call. ---
write_snapshot "$(snapshot_with "$managed_blocked")"
out="$(OSRC_HEARTBEAT_DISABLED=1 OUTSOURCERER_DEPTH=0 bash -c '
  S="$1"; set --; . "$S" >/dev/null 2>&1
  route_delegate() { return 0; }   # no-op dispatch: reach the turn-end guard without a real run
  main run "x"
' _ "$SRC" 2>&1)"; rc=$?
[ "$rc" = 7 ] \
  && ok "main returns 7 (refuse to end blind) after a DELEGATING command with blocked work" \
  || bad "a delegating command did not refuse (rc=$rc) with blocked work present"
grep -q 'blind-turn guard' <<<"$out" \
  && ok "the guard notice fires through main at a delegating command's turn-end" \
  || bad "the guard notice did not fire through main on a delegating command"

# --- end-to-end: a NON-delegating command surfaces the guard as a backstop NOTICE but keeps its own
# exit code (a successful utility command must not turn non-zero because of parked fleet state). ---
write_snapshot "$(snapshot_with "$managed_blocked")"
out="$(OSRC_HEARTBEAT_DISABLED=1 bash "$SRC" tab 2>&1)"; rc=$?
[ "$rc" = 0 ] \
  && ok "a non-delegating command (tab) keeps exit 0 even with blocked fleet work" \
  || bad "a non-delegating command's exit code was overridden by the guard (rc=$rc)"
grep -q 'blind-turn guard' <<<"$out" \
  && ok "the guard still surfaces as a backstop notice on a non-delegating command" \
  || bad "the guard did not surface on a non-delegating command"

# --- end-to-end: a LOOKING command does NOT trigger the guard (the orchestrator is supervising) ---
out="$(OSRC_HEARTBEAT_DISABLED=1 bash "$SRC" fleet ls 2>&1)"; rc=$?
# fleet ls calls _fleet_snapshot_refresh which overwrites $SNAP with a real (empty) collect; that is
# fine — we only assert the guard did not append a refusal to a looking command's output.
grep -q 'blind-turn guard' <<<"$out" \
  && bad "the guard fired on a looking command (fleet) — it must not interrupt supervision" \
  || ok "a looking command (fleet) does not trigger the blind-turn guard"

# --- the guard is a single bounded pass: it must not spawn a jq per session. Verify structurally
# that the guard body contains exactly one jq invocation over the snapshot (the selection pass),
# then confirm a 40-item healthy fleet stays silent (no per-item fan-out, no false refusal). ---
# "have jq" is a presence check, not a jq pass; count only real invocations (jq with a flag).
guard_jq="$(awk '/^_blind_turn_guard\(\)/,/^}/' "$SRC" | grep -c 'jq -')"
[ "$guard_jq" = 1 ] \
  && ok "the guard makes exactly one jq pass over the snapshot (bounded, not per-session)" \
  || bad "the guard makes $guard_jq jq pass(es) (expected exactly 1)"
# Newline-separated so command substitution word-splits into 40 distinct item args.
write_snapshot "$(snapshot_with $(for i in $(seq 1 40); do
  printf '{"owner":"managed","job_id":"j%d","session_id":null,"state":"working","state_label":"Working","waiting_for":null,"display_name":"w%d","cwd":"/r"}\n' "$i" "$i"
done))"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] \
  && ok "40 working delegates stay silent (healthy fleet, bounded pass)" \
  || bad "40 working delegates were not silent (rc=$rc)"

# --- another orchestrator's parked run is not "yours": owners/<other sid>/<id> hides it ---
other_blocked='{"owner":"managed","job_id":"job-other","session_id":null,"state":"blocked?","state_label":"Waiting on you","waiting_for":"approval prompt","display_name":"their task","cwd":"/repo"}'
mkdir -p "$OSRC_HOME/owners/sess-other" "$OSRC_HOME/owners/sess-me"; : > "$OSRC_HOME/owners/sess-other/job-other"
write_snapshot "$(snapshot_with "$other_blocked")"
out="$(CLAUDE_CODE_SESSION_ID=sess-me _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q 'job-other' <<<"$out" \
  && ok "another orchestrator's parked run does not hold this turn" || bad "another orchestrator's run was blamed on this one (rc=$rc): $out"
: > "$OSRC_HOME/owners/sess-me/job-other"
out="$(CLAUDE_CODE_SESSION_ID=sess-me _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'job-other' <<<"$out" && ok "a run owned by both sessions still shows" || bad "a co-owned run was hidden (rc=$rc)"
write_snapshot "$(snapshot_with "$managed_blocked")"
out="$(CLAUDE_CODE_SESSION_ID=sess-me _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "no ownership record stays silent" || bad "unowned job: $out"
out="$(unset CLAUDE_CODE_SESSION_ID; _blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "unknown caller stays silent" || bad "unknown caller: $out"
write_snapshot "$(snapshot_with \
  '{"owner":"cc-peer","session_id":"sess-42","kind":"interactive","cc_status":"busy","state":"unresponsive?"}' \
  '{"owner":"cc-peer","session_id":"sess-4","state":"blocked?"}' \
  '{"owner":"managed","session_id":"adopted","state":"unresponsive?"}')"
: > "$mine/adopted"
out="$(_blind_turn_guard 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'adopted' <<<"$out" && ! grep -q 'sess-4' <<<"$out" \
  && ok "only the adopted session shows, not a busy person or an ID prefix" || bad "wrong sessions: $out"
rm -rf "$OSRC_HOME/owners"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
