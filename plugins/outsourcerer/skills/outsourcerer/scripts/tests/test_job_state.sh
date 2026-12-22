#!/usr/bin/env bash
# sealed-run-requires: process-inspection
# test_job_state.sh -- one meaning per job state (lib/job_state.sh), and the cancel transition:
# a job canceled while it launches never starts, a finished job keeps its result, and History, the
# disk policy and "sessions now" read every state the same way.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OUTSOURCERER_DEPTH=0; mkdir -p "$HOME" "$OSRC_HOME/jobs"
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
bad(){ echo "FAIL: $1"; fail=$((fail+1)); }
OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; set +e
J="$OSRC_JOBS"
mk() { mkdir -p "$J/$1"; echo "$2" > "$J/$1/status"; date +%s > "$J/$1/started_at"; }
WORK='echo ran > "$OSRC_JOB_DIR/RAN"; echo hi; echo "OSRC::DONE ok"'

echo "=== cancel ==="
mk c1 launching; cmd_cancel c1 >/dev/null
( _supervise "$J/c1" 60 120 300 -- sh -c "$WORK" ) >/dev/null 2>&1; rc=$?
[ ! -f "$J/c1/RAN" ] && [ "$(cat "$J/c1/status")" = canceled ] && [ "$rc" = 130 ] \
  && ok "a job canceled while launching never starts" || bad "canceled launch ran: status=$(cat "$J/c1/status") rc=$rc"
# The gap: cancel lands after the first check and before the pid is on record, so cancel has nothing to kill.
mk c2 launching
( _pid_start_identity() { : > "$J/c2/cancel-requested"; return 1; }
  _supervise "$J/c2" 60 120 300 -- sh -c 'sleep 30; echo ran > "$OSRC_JOB_DIR/RAN"' ) >/dev/null 2>&1
p="$(cat "$J/c2/pid" 2>/dev/null)"
[ "$(cat "$J/c2/status")" = canceled ] && [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null && [ ! -f "$J/c2/RAN" ] \
  && ok "a cancel in the gap before the pid is recorded still stops the job" || bad "gap: status=$(cat "$J/c2/status") pid=$p"
mk c3 launching
( _supervise "$J/c3" 60 120 300 -- sh -c 'echo working; sleep 60' ) >/dev/null 2>&1 & sup=$!
i=0; while [ ! -s "$J/c3/supervisor_pid" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
cmd_cancel c3 >/dev/null; wait "$sup"
[ "$(cat "$J/c3/status")" = canceled ] && [ "$(cat "$J/c3/reason")" = canceled:operator ] \
  && ok "canceling a running job ends as canceled, never failed" || bad "running cancel: $(cat "$J/c3/status") $(cat "$J/c3/reason" 2>/dev/null)"
for st in done 'done?' failed blocked; do
  mk e1 "$st"; rm -f "$J/e1/cancel-requested"; cmd_cancel e1 >/dev/null
  [ "$(cat "$J/e1/status")" = "$st" ] && ok "canceling a job that ended as $st keeps its result" || bad "$st became $(cat "$J/e1/status")"
done

echo "=== one meaning per state ==="
for st in done 'done?' failed blocked permission-blocked timeout wedged interrupted canceled; do _osrc_job_ended "$st" || bad "$st not ended"; done
for st in launching running 'stalled?' 'exploring?' no-progress-writes '?' donex; do _osrc_job_ended "$st" && bad "$st reads ended"; done
ok "ended and live states are told apart"
got=""; for st in done 'done?' wedged permission-blocked canceled interrupted launching 'stalled?' no-progress-writes; do _osrc_job_outcome "$st"; got="$got $_OSRC_JO"; done
[ "$got" = " finished unverified failed failed stopped stopped running running running" ] && ok "History names every state" || bad "outcomes:$got"
_osrc_disk_target_paused() { return 0; }
for st in blocked timeout wedged permission-blocked canceled; do _osrc_hub_paused x "$st" && bad "a $st job reads as paused for disk"; done
_osrc_hub_paused x running && ok "only a live job can be paused for disk" || bad "a live paused job is not shown paused"

echo "=== sessions now ==="
n="$(jq -cn "$_OSRC_HUB_DERIVE_JQ"'[{status:"Building",state:"working"},{status:"Blocked",state:"approval"},{status:"Unverified",state:"done"},
  {status:"Unverified"},{status:"Merged, main green"},{status:"Failed",state:"failed"},{status:"Idle",state:"idle"},{status:"Building",state:"working",ended:true}] | map(select(dnow)) | length')"
[ "$n" = 1 ] && ok "only a job at work counts as working now: not one held, unchecked, idle or ended" || bad "sessions now: $n, want 1"
# No reader keeps its own list of ended states.
own="$(grep -nE "(done\\?'?|failed)\|.*wedged.*canceled.*interrupted\) *(return 0|continue|;;)" "$HERE/../outsourcerer.sh" "$HERE"/../lib/*.sh | grep -v job_state.sh)"
[ -z "$own" ] && ok "no second list of ended states" || bad "own list: $own"

echo "test_job_state: $pass passed, $fail failed"; [ "$fail" = 0 ]
