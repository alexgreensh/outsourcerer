#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_watcher.sh — a detached job must never run unobserved without the tool saying so.
#
# Observed repeatedly in real sessions: the orchestrator launches a background job and then moves on,
# and nobody notices it wedged until the user asks. Documentation did not fix it, because "remember to
# watch" is exactly the kind of instruction a busy session drops. So the tool tracks attention itself:
# it demands a watcher at launch, and any later invocation reports jobs nobody has looked at.
set -uo pipefail
# Conformance disables the status beacon globally for isolation. This suite exercises
# the auto-arm path itself, so it deliberately opts back in.
export OSRC_HEARTBEAT_DISABLED=0

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }

TMP="$(mktemp -d)"; export OSRC_HOME="$TMP"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# OSRC_DOCTOR_OFFLINE=1: this test calls `doctor` repeatedly to check watcher-warning behaviour,
# not lane liveness — the live network probes (OpenRouter credits, session-limit meter, claudex
# ping) are pure latency here and previously made the test take minutes and wedge the suite.
run() { PATH="/usr/bin:/bin" OSRC_HOME="$TMP" OSRC_DOCTOR_OFFLINE=1 /bin/bash "$SRC" "$@"; }
mkjob() { mkdir -p "$TMP/jobs/$1"; printf '%s\n' "$2" > "$TMP/jobs/$1/status"
          printf '%s\n' "$(( $(date +%s) - ${3:-600} ))" > "$TMP/jobs/$1/started_at"; }

# --- a live job nobody has looked at must be reported, unprompted ---
mkjob lonely running 600
out="$(run doctor 2>&1)"
grep -q 'nobody has looked at them' <<<"$out" \
  && ok "an unobserved running job is reported on the next invocation" \
  || bad "a job running for 10 minutes with no observer went unmentioned"
grep -q 'watch lonely' <<<"$out" \
  && ok "the warning names the exact command to start watching" \
  || bad "warning does not give the watch command"
grep -qE '^>>> +lonely +\(unobserved' <<<"$out" \
  && ok "the per-job warning line has the shape the negative checks below anchor on" \
  || bad "per-job warning line changed shape; the 'finished'/'fresh' checks would pass vacuously"

# --- looking at it counts; the tool must stop nagging once you have ---
run status lonely >/dev/null 2>&1
grep -q 'nobody has looked at them' <<<"$(run doctor 2>&1)" \
  && bad "still warned about a job that was just inspected" \
  || ok "the warning clears once someone actually looks"

# --- a finished job is not 'unwatched'; only live work can be neglected ---
mkjob finished done 900
grep -qE '^>>> +finished +\(unobserved' <<<"$(run doctor 2>&1)" \
  && bad "a completed job was reported as needing a watcher" \
  || ok "terminal jobs are never reported as unwatched"

# --- a job that just started gets a grace period, or every launch would cry wolf ---
mkjob fresh running 5
grep -qE '^>>> +fresh +\(unobserved' <<<"$(run doctor 2>&1)" \
  && bad "warned about a job that started seconds ago (cries wolf on every launch)" \
  || ok "a just-launched job is given a grace period before it counts as neglected"

# --- a job its owner's live `supervise` covers is watched; with the waiter gone it is not ---
mkjob covered running 600; mkdir -p "$TMP/owners/orch1" "$TMP/supervise/orch1"; : > "$TMP/owners/orch1/covered"
printf '#!/bin/sh\nsleep 60\n' > "$TMP/supervise.sh"; sh "$TMP/supervise.sh" & waiter=$!
printf '*\n' > "$TMP/supervise/orch1/armed.$waiter"
grep -qE '^>>> +covered +\(unobserved' <<<"$(run doctor 2>&1)" \
  && bad "a job under a running supervise was reported as unwatched" || ok "a job under a running supervise is not reported"
printf 'other\n' > "$TMP/supervise/orch1/armed.$waiter"
grep -qE '^>>> +covered +\(unobserved' <<<"$(run doctor 2>&1)" \
  && ok "a waiter for another job does not cover this one" || bad "a waiter for another job hid an unwatched job"
printf '*\n' > "$TMP/supervise/orch1/armed.$waiter"; kill "$waiter"; wait "$waiter" 2>/dev/null
grep -qE '^>>> +covered +\(unobserved' <<<"$(run doctor 2>&1)" \
  && ok "once the waiter is gone the job is reported again" || bad "a dead waiter still hides an unwatched job"

# --- the grace period is tunable rather than a magic number ---
grep -q 'OSRC_UNWATCHED_AFTER' "$SRC" "$SCRIPT_DIR"/../lib/*.sh \
  && ok "the neglect threshold is configurable" || bad "neglect threshold is hardcoded"

# --- launching must TELL you to watch, not offer it as one option among three ---
grep -q 'NOW WATCH IT' "$SRC" \
  && ok "a launch instructs you to watch rather than listing poll options" \
  || bad "launch output still presents watching as optional"

# --- the commands that mean 'someone looked' must record it, or the warning never clears ---
for c in cmd_status cmd_watch cmd_result; do
  grep -qF '_mark_watched' <<<"$(cat "$SRC" "$SCRIPT_DIR"/../lib/*.sh | awk "/^$c\(\) \{/,/_mark_watched/")" \
    && ok "$c records that the job was observed" \
    || bad "$c does not record attention (warning would never clear)"
done

# --- a detached worker must not warn about itself: it IS the work ---
grep -qF '__runjob' <<<"$(awk '/Surface neglected jobs on EVERY invocation/,/esac/' "$SRC")" \
  && ok "the detached job process is exempt from its own warning" \
  || bad "a running job would warn about itself"

# --- fleet heartbeat: one collection per tick, generation dedupe, durable and attached sinks ---
src="$SRC"; set --; . "$src" >/dev/null 2>&1
trap 'rm -rf "$TMP"' EXIT
HB_TMP="$(mktemp -d "${TMPDIR%/}/.test-watcher-heartbeat.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
old_home="$OSRC_HOME"; OSRC_HOME="$HB_TMP"; OSRC_JOBS="$HB_TMP/jobs"
OSRC_WAKE_QUEUE="$HB_TMP/wake-queue.jsonl"; OSRC_WAKE_ACK="$HB_TMP/wake-acks.jsonl"
OSRC_FLEET_SNAPSHOT="$HB_TMP/fleet-snapshot.json"; OSRC_HEARTBEAT="$HB_TMP/heartbeat"
_state_sync() { return 0; }
_fleet_snapshot_collect() {
  count="$(cat "$HB_TMP/collect.count" 2>/dev/null || echo 0)"
  count=$((count + 1)); printf '%s\n' "$count" > "$HB_TMP/collect.count"
  jq -cn --arg generation "$(cat "$HB_TMP/generation")" \
    '{schema_version:"1",generation:$generation,captured_at:"now",items:[]}'
}
printf '%s\n' generation-1 > "$HB_TMP/generation"
OSRC_HEARTBEAT_SINK="$HB_TMP/attached.log"; : > "$OSRC_HEARTBEAT_SINK"
_heartbeat_tick; _heartbeat_tick
[ "$(cat "$HB_TMP/collect.count")" = 2 ] \
  && ok "each heartbeat tick collects exactly one snapshot" \
  || bad "a heartbeat tick collected more than one snapshot"
[ "$(wc -l < "$HB_TMP/heartbeat/heartbeat.log" | tr -d ' ')" = 1 ] \
  && [ "$(wc -l < "$HB_TMP/attached.log" | tr -d ' ')" = 1 ] \
  && ok "unchanged generations are deduped across durable and attached sinks" \
  || bad "an unchanged generation emitted more than one line"

printf '%s\n' generation-2 > "$HB_TMP/generation"
OSRC_HEARTBEAT_SINK="$HB_TMP/missing/sink" _heartbeat_tick >/dev/null 2>&1 || true
pending="$(_wake_drain)"
[ "$(wc -l < "$HB_TMP/heartbeat/heartbeat.log" | tr -d ' ')" = 2 ] \
  && grep -q 'heartbeat-sink' <<<"$pending" \
  && ok "attached sink loss preserves the log and records unknown" \
  || bad "attached sink loss erased delivery or failed to surface unknown"
rm -rf "$HB_TMP"
OSRC_HOME="$old_home"

grep -qF '_heartbeat_arm_verify' <<<"$(awk '/^_bg_launch\(\)/,/^}/' "$SRC")" \
  && grep -qF '_heartbeat_start' <<<"$(awk '/^_heartbeat_arm_verify\(\)/,/^}/' "$SRC")" \
  && ok "successful background launches auto-arm heartbeat (verified via _heartbeat_arm_verify)" \
  || bad "background launch does not auto-arm heartbeat"
if grep -qF '_session_launch_finalize "$_ad_sess"' "$SRC" \
   && grep -qF '_session_launch_finalize "$SESSION_NAME"' "$SRC" \
   && grep -qF '_session_launch_finalize "$pane"' "$SRC" \
   && grep -qF '_heartbeat_arm_verify' <<<"$(awk '/^_session_launch_finalize\(\)/,/^}/' "$SRC")"; then
  ok "background and every interactive launch path share heartbeat auto-arm"
else
  bad "one or more successful launch paths omit shared heartbeat auto-arm"
fi
grep -q 'OSRC_HEARTBEAT_CADENCE:-300' "$SRC" \
  && ok "heartbeat cadence defaults to 300 seconds" \
  || bad "heartbeat cadence default is not 300 seconds"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
