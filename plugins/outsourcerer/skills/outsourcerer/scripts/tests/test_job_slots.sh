#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_job_slots.sh -- one cap on background jobs for the whole machine (lib/job_slots.sh). Each job here is a
# real _supervise run in its own process, as `bg` starts it.
#   cap      eight jobs from different owners, cap 2: never more than two at once, and all eight finish;
#   order    the job that waited longest goes first;
#   wait     a waiting job reads as launching, says why, is not called stillborn, and `cancel` stops it;
#   crash    a killed job's slot is free again;  nested: a job started inside a job never waits;
#   off      OSRC_JOBS_MAX=0, and a folder that cannot be used, never hold a job back.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-job-slots.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
trap 'touch "$TMP/stop"; sleep 1; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
export OSRC_SOURCED=1 OSRC_JOBS_POLL=1 TMP
unset OUTSOURCERER_DEPTH OSRC_JOBS_MAX
home() { export OSRC_HOME="$TMP/$1"; J="$OSRC_HOME/jobs"; mkdir -p "$J"; }
lib() { bash -c '. "$0" >/dev/null 2>&1; OSRC_JOBS="$OSRC_HOME/jobs"; "$@"' "$SRC" "$@"; }
# job <id> <secs>: the delegate notes how many delegates run beside it, then works for <secs>.
cat > "$TMP/work.sh" <<'EOS'
echo "$1" >> "$OSRC_HOME/order"; : > "$OSRC_HOME/on.$1"; ls "$OSRC_HOME" | grep -c '^on\.' >> "$OSRC_HOME/peak"
n=0; while [ "$n" -lt "$2" ] && [ ! -e "$TMP/stop" ] && [ ! -e "$OSRC_HOME/go" ]; do sleep 1; n=$((n+1)); done
rm -f "$OSRC_HOME/on.$1"; echo "This is the finished answer of the job"
EOS
job() { mkdir -p "$J/$1"; echo launching > "$J/$1/status"; date +%s > "$J/$1/started_at"
  bash -c '. "$0" >/dev/null 2>&1; OSRC_JOBS="$OSRC_HOME/jobs"; _supervise "$1" 60 120 300 -- bash "$TMP/work.sh" "${1##*/}" "$2"' "$SRC" "$J/$1" "$2" >/dev/null 2>&1 & JP=$!; }
await() { local n=0; while ! eval "$1"; do n=$((n+1)); [ "$n" -lt "${2:-150}" ] || return 1; sleep 0.2; done; }

home cap; export OSRC_JOBS_MAX=2; PS=""
for i in 1 2 3 4 5 6 7 8; do job "c$i" 2; PS="$PS $JP"; done
wait $PS
peak="$(sort -n "$OSRC_HOME/peak" | tail -1)"
[ "$peak" = 2 ] && ok "eight jobs, cap 2: at most two ran at once" || no "peak was $peak"
[ "$(sort -u "$OSRC_HOME/order" | grep -c .)" = 8 ] && [ "$(cat "$J"/*/exit | grep -vc '^$')" = 8 ] && ok "all eight ran" || no "ran: $(tr '\n' ' ' < "$OSRC_HOME/order")"

home wait; export OSRC_JOBS_MAX=1
job a 90; A=$JP; await '[ -e "$OSRC_HOME/on.a" ]' || no "first job never started"
job b 1; B=$JP; await 'ls "$OSRC_HOME"/job-slots/wait.*.b >/dev/null 2>&1'; sleep 1.2
job c 1; C=$JP; await 'ls "$OSRC_HOME"/job-slots/wait.*.c >/dev/null 2>&1'
await 'grep -q "waiting for a free slot" "$J/b/progress" 2>/dev/null' && ok "a waiting job says why: $(cat "$J/b/progress")" || no "no reason written"
sleep 4
[ "$(OSRC_LAUNCH_GRACE=3 lib _reconcile_status b)" = launching ] && ok "past its launch grace it still reads launching, not stillborn" || no "waiting job reads $(cat "$J/b/status")"
job d 1; D=$JP; await 'ls "$OSRC_HOME"/job-slots/wait.*.d >/dev/null 2>&1'
lib cmd_cancel d > "$TMP/cancel" 2>&1; wait "$D"
[ "$(cat "$J/d/status")" = canceled ] && ! grep -qx d "$OSRC_HOME/order" && [ -z "$(ls "$OSRC_HOME/job-slots" | grep '\.d$')" ] \
  && ok "cancel stops a waiting job and it never runs" || no "cancel: $(cat "$J/d/status") $(cat "$TMP/cancel")"
OUTSOURCERER_DEPTH=1; export OUTSOURCERER_DEPTH; job n 1; N=$JP; unset OUTSOURCERER_DEPTH
wait "$N"; grep -qx n "$OSRC_HOME/order" && ok "a job started inside another job does not wait" || no "nested job waited"
kill -9 "$A" 2>/dev/null; wait "$A" 2>/dev/null
wait "$B" "$C"
[ "$(grep -xE 'b|c' "$OSRC_HOME/order" | tr -d '\n')" = bc ] && ok "a killed job's slot is freed, and the longest waiter goes first" || no "order: $(tr '\n' ' ' < "$OSRC_HOME/order")"
[ -z "$(cat "$J/b/progress" 2>/dev/null)" ] && ok "the waiting note is gone once it runs" || no "note left: $(cat "$J/b/progress")"
: > "$OSRC_HOME/go"

home off; export OSRC_JOBS_MAX=0; job x 1; wait "$JP"
[ -e "$OSRC_HOME/order" ] && [ ! -e "$OSRC_HOME/job-slots" ] && ok "OSRC_JOBS_MAX=0 turns the cap off" || no "off"
home bad; export OSRC_JOBS_MAX=1; : > "$OSRC_HOME/job-slots"; job y 1; wait "$JP"
[ -e "$OSRC_HOME/order" ] && ok "a slot folder that cannot be used never holds a job back" || no "bad folder"
unset OSRC_JOBS_MAX
got="$(bash -c '. "$0" >/dev/null 2>&1; for n in 2 8 18 64 ""; do eval "_osrc_fp_ncpu() { printf %s \"$n\"; }"; printf "%s " "$(_osrc_slots_max)"; done; OSRC_JOBS_MAX=08 _osrc_slots_max' "$SRC")"
[ "$got" = "4 5 12 16 5 8" ] && ok "default cap: 4, 5, 12, 16 for 2, 8, 18, 64 cores" || no "defaults: $got"
echo "RESULTS: $pass pass $fail fail"
[ "$fail" -eq 0 ]
