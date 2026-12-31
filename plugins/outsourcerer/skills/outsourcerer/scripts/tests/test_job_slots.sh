#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_job_slots.sh -- one cap on background jobs for the whole machine (lib/job_slots.sh). Each job here is a
# real _supervise run in its own process, as `bg` starts it.
#   cap      eight jobs from different owners, cap 2: never more than two at once, and all eight finish;
#   order    the job that waited longest goes first;
#   wait     a waiting job reads as launching, says why (status, watch, Mission Control), is not called
#            stillborn, and `cancel` stops it and takes the note away;
#   crash    a killed job's slot is free again, but not while the delegate it started still runs;  nested: a job started inside a job never waits;
#   zone     a job started under another TZ keeps its slot;  cost: one ps per look, however many wait;
#   break    a left-behind lock is removed once, and never the live lock that took its place;
#   zombie   a job that ended gives its slot back even where nobody collects ended processes (containers);
#   nostart  a ps without lstart keeps the cap;
#   off      OSRC_JOBS_MAX=0, and a folder that cannot be used, never hold a job back.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-job-slots.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
export HOME="$TMP/home"; mkdir -p "$HOME"
trap 'touch "$TMP/stop"; sleep 1; rm -rf "$TMP"' EXIT
DEAD="$(osrc_test_dead_pid)"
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
# In a pair home: also until two ran at once, 60 s at most. Two short jobs may miss each other on a slow machine.
n=0; while [ -e "$OSRC_HOME/pair" ] && [ "$n" -lt 60 ] && ! grep -qx 2 "$OSRC_HOME/peak"; do sleep 1; n=$((n+1)); done
rm -f "$OSRC_HOME/on.$1"; echo "This is the finished answer of the job"
EOS
job() { mkdir -p "$J/$1"; echo launching > "$J/$1/status"; date +%s > "$J/$1/started_at"
  bash -c '. "$0" >/dev/null 2>&1; OSRC_JOBS="$OSRC_HOME/jobs"; _supervise "$1" 60 120 300 -- bash "$TMP/work.sh" "${1##*/}" "$2"' "$SRC" "$J/$1" "$2" >/dev/null 2>&1 & JP=$!; }
await() { local n=0; while ! eval "$1"; do n=$((n+1)); [ "$n" -lt "${2:-150}" ] || return 1; sleep 0.2; done; }

home cap; export OSRC_JOBS_MAX=2; PS=""; : > "$OSRC_HOME/pair"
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
case "$(cat "$J/b/progress")" in "waiting for a free slot: 1 of 1 jobs running"*) ok "with the numbers first, before a narrow table cuts the line" ;; *) no "note: $(cat "$J/b/progress")" ;; esac
case "$(lib _watch_digest b 60 - launching)" in *"last: waiting for a free slot: 1 of 1"*) ok "watch shows the reason too" ;; *) no "watch: $(lib _watch_digest b 60 - launching | tr '\n' ' ')" ;; esac
q="$(lib _osrc_hub_job_state b)/$(lib _osrc_hub_job_state a)"
[ "$q" = queued/running ] && ok "Mission Control tells the queued job from the running one" || no "hub states: $q"
case "$(lib _osrc_hub_lane_status queued '')|$(lib _osrc_hub_lane_state b)" in "Queued||waiting for a free job slot"*"|queued "*) ok "and shows it as Queued, with the reason" ;; *) no "hub: $(lib _osrc_hub_lane_status queued '') $(lib _osrc_hub_lane_state b)" ;; esac
[ "$(lib _osrc_hub_lane_activity b | awk '{ print $NF }')" = 1 ] && ok "a project whose only job is queued still counts as live" || no "activity: $(lib _osrc_hub_lane_activity b)"
sleep 4
[ "$(OSRC_LAUNCH_GRACE=3 lib _reconcile_status b)" = launching ] && ok "past its launch grace it still reads launching, not stillborn" || no "waiting job reads $(cat "$J/b/status")"
job d 1; D=$JP; await 'grep -q "waiting for a free slot" "$J/d/progress" 2>/dev/null'
lib cmd_cancel d > "$TMP/cancel" 2>&1; wait "$D"
[ "$(cat "$J/d/status")" = canceled ] && ! grep -qx d "$OSRC_HOME/order" && [ -z "$(ls "$OSRC_HOME/job-slots" | grep '\.d$')" ] \
  && [ ! -s "$J/d/progress" ] && ok "cancel stops a waiting job, it never runs, and its waiting note is gone" || no "cancel: $(cat "$J/d/status") $(cat "$TMP/cancel")"
OUTSOURCERER_DEPTH=1; export OUTSOURCERER_DEPTH; job n 1; N=$JP; unset OUTSOURCERER_DEPTH
wait "$N"; grep -qx n "$OSRC_HOME/order" && ok "a job started inside another job does not wait" || no "nested job waited"
dp="$(cat "$J/a/pid")"; kill -9 "$A" 2>/dev/null; wait "$A" 2>/dev/null
await '[ "$(head -1 "$OSRC_HOME/job-slots/run.a" 2>/dev/null)" = "$dp" ]' && kill -0 "$dp" 2>/dev/null && ! grep -qxE 'b|c' "$OSRC_HOME/order" \
  && ok "supervisor killed, delegate still running: the slot stays taken" || no "orphan: slot $(head -1 "$OSRC_HOME/job-slots/run.a" 2>/dev/null), delegate $dp, order $(tr '\n' ' ' < "$OSRC_HOME/order")"
kill -9 "$dp" 2>/dev/null
wait "$B" "$C"
[ "$(grep -xE 'b|c' "$OSRC_HOME/order" | tr -d '\n')" = bc ] && ok "a killed job's slot is freed, and the longest waiter goes first" || no "order: $(tr '\n' ' ' < "$OSRC_HOME/order")"
[ -z "$(cat "$J/b/progress" 2>/dev/null)" ] && ok "the waiting note is gone once it runs" || no "note left: $(cat "$J/b/progress")"
: > "$OSRC_HOME/go"

home zone; export OSRC_JOBS_MAX=1
TZ=UTC job z1 6; Z=$JP; await '[ -e "$OSRC_HOME/on.z1" ]' || no "zone: first job never started"
TZ=Asia/Tokyo job z2 1; wait "$Z" "$JP"
[ "$(sort -n "$OSRC_HOME/peak" | tail -1)" = 1 ] && ok "a job started under another TZ keeps its slot" || no "zone: $(sort -n "$OSRC_HOME/peak" | tail -1) ran at once, cap 1"

# Started under a shell that turns into a sleep: nobody collects the supervisor, so it stays a zombie once it ends.
home zombie; export OSRC_JOBS_MAX=1
( job e1 1; echo "$JP" > "$OSRC_HOME/sup"; exec sleep 90 ) & ZP=$!
await 'case "$(cat "$J/e1/status" 2>/dev/null)" in done*) ;; *) false ;; esac' && await '[ ! -e "$OSRC_HOME/job-slots/run.e1" ]' 25 \
  && ok "a job that ended gives its slot back itself" || no "slot after the end: $(cat "$J/e1/status") $(ls "$OSRC_HOME/job-slots" | tr '\n' ' ')"
( job k1 90; echo "$JP" > "$OSRC_HOME/sup"; exec sleep 90 ) & ZQ=$!
await '[ -e "$OSRC_HOME/on.k1" ] && [ -s "$J/k1/pid_start" ]' || no "zombie: k1 never started"
s1="$(cat "$OSRC_HOME/sup")"; kill -9 "$s1" "$(cat "$J/k1/pid")" 2>/dev/null
await 'case "$(ps -o stat= -p "$s1")" in Z*) ;; *) false ;; esac' && kill -0 "$s1" 2>/dev/null || no "zombie: the killed supervisor is not one: $(ps -o stat= -p "$s1")"
rm -f "$OSRC_HOME/on.k1"; job k2 1; K=$JP
await 'grep -qx k2 "$OSRC_HOME/order"' 60 && ok "a zombie holds no slot" || { no "a killed job nobody collected keeps its slot: $(cat "$J/k2/progress" 2>/dev/null)"; kill "$K" 2>/dev/null; }
kill "$ZP" "$ZQ" 2>/dev/null; wait "$K" "$ZP" "$ZQ" 2>/dev/null

home nostart; mkdir -p "$TMP/old"
printf '#!/bin/sh\ncase "$*" in *lstart*) echo "ps: lstart: keyword not found" >&2; exit 1 ;; esac\nPATH="${PATH#*:}" exec ps "$@"\n' > "$TMP/old/ps"; chmod +x "$TMP/old/ps"
PS=""; for i in 1 2 3; do PATH="$TMP/old:$PATH" job "o$i" 2; PS="$PS $JP"; done; wait $PS
[ "$(sort -n "$OSRC_HOME/peak" | tail -1)" = 1 ] && [ "$(grep -c . "$OSRC_HOME/order")" = 3 ] && ok "a ps without lstart keeps the cap" || no "nostart: $(sort -n "$OSRC_HOME/peak" | tail -1) at once, cap 1, $(grep -c . "$OSRC_HOME/order") of 3 ran"

home cost; mkdir -p "$OSRC_HOME/job-slots" "$TMP/bin"
printf '#!/bin/sh\necho x >> "$TMP/ps.n"\nPATH="${PATH#*:}" exec ps "$@"\n' > "$TMP/bin/ps"; chmod +x "$TMP/bin/ps"
PATH="$TMP/bin:$PATH" bash -c '. "$0" >/dev/null 2>&1; S="$OSRC_HOME/job-slots"
  for i in 1 2 3 4 5 6 7 8; do { echo $$; LC_ALL=C command ps -o lstart= -p $$; } > "$S/wait.10$i.w$i"; done; echo $$ > "$S/wait.2000.me"
  : > "$TMP/ps.n"; mkdir "$S/lock"; echo $$ > "$S/lock/pid"; for i in 1 2 3 4 5 6 7 8 9; do _osrc_slots_try "$S" "$S/wait.2000.me" me 4; done
  cp "$TMP/ps.n" "$TMP/ps.9"; rm -rf "$S/lock"; _osrc_slots_try "$S" "$S/wait.2000.me" me 4' "$SRC"
n="$(grep -c x "$TMP/ps.n")"; [ ! -s "$TMP/ps.9" ] && ok "nine looks behind eight waiters launch nothing" || no "cost: $(grep -c x "$TMP/ps.9") ps launches at the back of the line"
[ "$n" -gt 0 ] && [ "$n" -le 2 ] && ok "the tenth checks who is still alive, with ps launched $n time(s)" || no "cost: $n ps launches for one look"
rm -f "$OSRC_HOME"/job-slots/*; for i in 1 2 3 4 5 6 7 8; do echo "$DEAD" > "$OSRC_HOME/job-slots/wait.10$i.w$i"; done
OSRC_JOBS_POLL=0.1 OSRC_JOBS_MAX=1 bash -c '. "$0" >/dev/null 2>&1; mkdir -p "$OSRC_HOME/jobs/last"; _osrc_slots_wait "$OSRC_HOME/jobs/last"' "$SRC" & LP=$!
await '[ -e "$OSRC_HOME/job-slots/run.last" ]' && ok "behind eight dead waiters it still gets its turn" || { no "stuck behind dead waiters: $(ls "$OSRC_HOME/job-slots" | tr '\n' ' ')"; kill "$LP" 2>/dev/null; }
wait "$LP" 2>/dev/null

home load; mkdir -p "$OSRC_HOME/job-slots"
try() { # <age of the wait> <reading>: does the job start with nothing else running
  rm -f "$OSRC_HOME"/job-slots/*; W="$OSRC_HOME/job-slots/wait.$(( $(date +%s) - $1 )).me"; echo $$ > "$W"
  R="$2" OSRC_JOBS_FORCE=0 OSRC_MAC_LOAD_MAX_PC=2 OSRC_FACTORY_LANE_MB=768 bash -c '. "$0" >/dev/null 2>&1; osrc_mac_load() { echo "$R"; }; _osrc_slots_try "$OSRC_HOME/job-slots" "$1" me 4' "$SRC" "$W"
}
! try 60 "load_per_core=3 available_mb=9999" && ok "a busy computer holds a new job back" || no "load: started at once"
try 700 "load_per_core=3 available_mb=9999" && ok "after ten minutes of someone else's load one job starts" || no "load: waits forever"
! try 700 "load_per_core=1 available_mb=10" && ok "low memory still holds it back" || no "load: started without memory"

home break; L="$OSRC_HOME/lock"; mkdir -p "$L"; echo "$DEAD" > "$L/pid"; PS=""
for i in 1 2 3 4 5; do ( lib _osrc_lock_break "$L" "$DEAD" 60 && echo x >> "$OSRC_HOME/broke" ) & PS="$PS $!"; done; wait $PS
[ "$(grep -c x "$OSRC_HOME/broke" 2>/dev/null)" = 1 ] && [ ! -e "$L" ] && [ ! -e "$L.break" ] && ok "five waiters, one dead lock: one of them removes it" || no "break: $(ls "$OSRC_HOME" | tr '\n' ' ')"
mkdir -p "$L"; echo $$ > "$L/pid"; ! lib _osrc_lock_break "$L" "$DEAD" 60 && [ "$(cat "$L/pid" 2>/dev/null)" = $$ ] && ok "the live lock that took its place stays" || no "break: a live lock was removed"

home row; export OSRC_JOBS_MAX=2
OSRC_JOBS="$J" bash -c '. "$0" >/dev/null 2>&1; OSRC_JOBS="$OSRC_HOME/jobs"; for i in 1 2 3 4; do mkdir -p "$OSRC_JOBS/r$i"; _supervise "$OSRC_JOBS/r$i" 60 120 300 -- bash "$TMP/work.sh" "r$i" 0; done' "$SRC" >/dev/null 2>&1 & RP=$!
await '[ "$(grep -c . "$OSRC_HOME/order" 2>/dev/null)" = 4 ]' 300 && ok "one process running four jobs in a row, cap 2, never waits for itself" || { no "jobs in a row: $(tr '\n' ' ' < "$OSRC_HOME/order")"; kill "$RP" 2>/dev/null; }
wait "$RP" 2>/dev/null

home off; export OSRC_JOBS_MAX=0; job x 1; wait "$JP"
[ -e "$OSRC_HOME/order" ] && [ ! -e "$OSRC_HOME/job-slots" ] && ok "OSRC_JOBS_MAX=0 turns the cap off" || no "off"
home bad; export OSRC_JOBS_MAX=1; : > "$OSRC_HOME/job-slots"; job y 1; wait "$JP"
case "$(lib _osrc_slots_wait "$J/y" 2>&1)" in *"cannot be used"*"without the machine-wide job cap"*) ok "and says the cap is off" ;; *) no "silent about the cap" ;; esac
[ -e "$OSRC_HOME/order" ] && ok "a slot folder that cannot be used never holds a job back" || no "bad folder"
unset OSRC_JOBS_MAX
got="$(bash -c '. "$0" >/dev/null 2>&1; for n in 2 8 18 64 ""; do eval "_osrc_fp_ncpu() { printf %s \"$n\"; }"; printf "%s " "$(_osrc_slots_max)"; done; OSRC_JOBS_MAX=08 _osrc_slots_max' "$SRC")"
[ "$got" = "4 5 12 16 5 8" ] && ok "default cap: 4, 5, 12, 16 for 2, 8, 18, 64 cores" || no "defaults: $got"
echo "RESULTS: $pass pass $fail fail"
[ "$fail" -eq 0 ]
