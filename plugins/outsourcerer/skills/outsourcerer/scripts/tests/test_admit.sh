#!/usr/bin/env bash
# Exercise independent CLI processes on a simulated two-core, four-GB machine.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
export SRC="$here/../outsourcerer.sh"
work="$(mktemp -d "${TMPDIR%/}/.test-admit.XXXXXX")" || exit 1
export work
export HOME="$work/home" OSRC_HOME="$work/state" OSRC_SOURCED=1
export OSRC_HEAVY_POLL=0.1 OSRC_JOBS_POLL=0.1 OSRC_JOBS_MAX=1 OSRC_FACTORY_LANE_MB=768
export OSRC_MAC_LOAD_MAX_PC=2 OSRC_MAC_SWAP_MAX_PCT=80 OSRC_HEAVY_SESSION=test
export OSRC_HEAVY_RESERVE_GB=0
unset OUTSOURCERER_DEPTH OSRC_JOBS_FORCE CLAUDE_CODE_SESSION_ID
mkdir -p "$HOME" "$OSRC_HOME/jobs" || exit 1
cleanup() {
  local p
  for p in $(jobs -pr); do kill "$p" 2>/dev/null; done
  wait
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
await() {
  local i=0
  until "$@"; do
    i=$((i+1)); [ "$i" -le 600 ] || fail "timed out waiting for $*"
    sleep 0.05
  done
}

pressure_contract() {
  local sample='load_per_core=2.00 swap_pct=80 available_mb=768'
  [ -z "$(_osrc_admit_pressure "$sample" 768)" ] &&
    [ -z "$(_osrc_admit_pressure 'load_per_core=? swap_pct=? available_mb=?' 768)" ] &&
    [ "$(_osrc_admit_pressure 'load_per_core=3' 768)" = 'load/core 3 above 2' ] &&
    [ "$(_osrc_admit_pressure 'swap_pct=81' 768)" = 'swap 81% above 80%' ] &&
    [ "$(_osrc_admit_pressure "$sample" 769)" = 'memory 768 MB available, need 769 MB' ] &&
    ( unset OSRC_MAC_SWAP_MAX_PCT
      [ -z "$(_osrc_admit_pressure 'load_per_core=1 swap_pct=95' 768)" ] &&
        [ "$(_osrc_admit_pressure 'swap_pct=95' 0 80)" = 'swap 95% above 80%' ] )
}
admit="$here/../lib/admit.sh"
( . "$admit" && pressure_contract ) || fail "load, swap or memory threshold"
# Prove the contract catches an off-by-one at the memory boundary in a private copy.
sed 's/< need+0/<= need+0/' "$admit" > "$work/broken.sh" || fail mutation
if ( . "$work/broken.sh" && pressure_contract ); then fail "admitted broken pressure check"; fi
pass "pressure boundaries, missing data and deliberate memory comparison error"

cat > "$work/cli" <<'EOF'
. "$SRC" >/dev/null || exit 1
_osrc_fp_ncpu() { echo 2; }
_osrc_load_idle() { echo 2; }
_osrc_fo_mem_mb() { cat "$work/available"; }
sysctl() {
  case "$2" in
    hw.ncpu) echo 2 ;;
    hw.memsize) echo 4294967296 ;;
    vm.swapusage) echo 'total = 100M used = 10M free = 90M' ;;
  esac
}
uptime() { echo "load averages: $(cat "$work/load") 0 0"; }
# Stop after bg parses flags. A fresh process inherits the override like __runjob.
_bg_capture_provider() {
  exec bash "$work/cli" slot "$@"
}
slot() {
  [ "$1" = run ] || exit 3
  local jd="$OSRC_JOBS/$2"
  mkdir -p "$jd" || exit 1
  _osrc_slots_wait "$jd" || exit 130
  echo "$2" >> "$work/started"
  while [ ! -f "$jd/end" ]; do sleep 0.05; done
  _osrc_slots_release "$jd"
}
_osrc_hub_daily_hint() { :; }
osrc_hub_beat_cmd() { :; }
if [ "$1" = loop-lock ]; then _osrc_admit_loop_lock 0 && _osrc_admit_loop_unlock; exit $?; fi
if [ "$1" = slot ]; then shift; slot "$@"; exit $?; fi
main "$@"
EOF
echo 1 > "$work/load"; echo 4096 > "$work/available"
heavy() { bash "$work/cli" heavy "$@"; }
start() {
  OSRC_HEAVY_SESSION="$1" bash "$work/cli" heavy run --cores "$2" --mem "$3" -- \
    bash -c 'echo "$$" > "$work/$1"; while [ ! -f "$work/$1.end" ]; do sleep 0.05; done' _ "$1" \
    2>"$work/$1.log" &
}
end() { touch "$work/$1.end"; wait "$2" || fail "$1 exited $?"; }

rc=0
out="$(heavy run --cores 1 --mem 1 -- bash -c 'printf "%s\n" "$@"; exit 37' _ 'two words' '$HOME' --cash-cap 4)" || rc=$?
[ "$rc" = 37 ] && [ "$out" = $'two words\n$HOME\n--cash-cap\n4' ] || fail "argv or exit code ($rc, $out)"
for pair in '0 1' '1 x' '3 1' '1 5'; do
  rc=0; heavy run --cores "${pair% *}" --mem "${pair#* }" -- touch "$work/bad" 2>/dev/null || rc=$?
  [ "$rc" = 2 ] && [ ! -e "$work/bad" ] || fail "invalid or impossible request $pair"
done
pass "exit 37 and literal arguments survive, impossible and invalid requests fail"

start alpha 1 3; a=$!
await test -s "$work/alpha"
worker="$(cat "$work/alpha")"
[ "$(ps -o ppid= -p "$worker" | tr -d ' ')" = "$a" ] || fail "command has no ticket supervisor"
echo 1024 > "$work/available"   # after five seconds only the reading shows what alpha uses
start beta 1 2; b=$!
await grep -q 'memory' "$work/beta.log"
start gamma 1 1; c=$!
await grep -q 'behind beta' "$work/gamma.log"
out="$(heavy status)" || fail status
case "$out" in *'running alpha:other'*'waiting beta:other'*memory*'waiting gamma:other'*'behind beta'*) ;; *) fail "queue: $out" ;; esac
[ ! -e "$work/beta" ] && [ ! -e "$work/gamma" ] || fail "overbooked or skipped ahead"
kill -KILL "$worker" || fail "kill command"
if wait "$a" 2>/dev/null; then fail "holder survived"; fi
echo 4096 > "$work/available"
await test -s "$work/beta"; await test -s "$work/gamma"
start delta 1 1; d=$!
await grep -q 'cores 2/2' "$work/delta.log"
[ ! -e "$work/delta" ] || fail "overbooked cores"
end beta "$b"; await test -s "$work/delta"
end gamma "$c"; end delta "$d"
pass "memory, FIFO, shared cores, status, dead holder and normal release"

heavy quiet 15m || fail reserve
start paused 1 1; p=$!
await grep -q 'quiet' "$work/paused.log"
heavy quiet 1s || fail extend
out="$(heavy status)" || fail status
case "$out" in *'quiet test:quiet for 8'??s*'waiting paused'*|*'quiet test:quiet for 900s'*'waiting paused'*) ;; *) fail "reservation shortened: $out" ;; esac
if bash "$work/cli" loop-lock; then fail "loop check ignored quiet"; fi
[ ! -e "$work/paused" ] || fail "ran in quiet time"
start gone 1 1; gone=$!
await grep -q 'quiet' "$work/gone.log"
kill -TERM "$gone" || fail "cancel waiter"
if wait "$gone" 2>/dev/null; then fail "canceled waiter ran"; fi
out="$(heavy status)" || fail status
case "$out" in *'gone:other'*) fail "dead waiter in queue" ;; esac
heavy resume || fail resume
await test -s "$work/paused"; end paused "$p"
heavy quiet 1s || fail timer
start expiry 1 1; p=$!
await test -s "$work/expiry"; end expiry "$p"
bash "$work/cli" loop-lock || fail "loop check could not resume"
pass "quiet survives its owner, drops dead waiters, resumes or expires, covers local loop checks"

echo 512 > "$work/available"
start low 1 1; p=$!
await grep -q 'memory 512 MB available' "$work/low.log"
echo 6 > "$work/load"; echo 4096 > "$work/available"
await grep -q 'load/core 3' "$work/low.log"
[ ! -e "$work/low" ] || fail "launched under pressure"
echo 1 > "$work/load"; await test -s "$work/low"; end low "$p"
pass "heavy waits on low available memory and high load, then starts"

J="$OSRC_HOME/jobs"
echo 6 > "$work/load"
bash "$work/cli" bg run slow & slow=$!
await grep -qs 'load/core 3' "$J/slow/progress"
echo 500 > "$work/available"; echo 1 > "$work/load"
await grep -qs 'memory 500 MB' "$J/slow/progress"
bash "$work/cli" bg --force run fast & fast=$!
await grep -qs '^fast$' "$work/started"
echo 4096 > "$work/available"
await grep -qs '1 of 1' "$J/slow/progress"
[ "$(cat "$work/started")" = fast ] || fail "force lost the count cap"
touch "$J/fast/end"; wait "$fast" || fail "forced job"
await grep -q '^slow$' "$work/started"
[ ! -s "$J/slow/progress" ] || fail "stale wait reason"
touch "$J/slow/end"; wait "$slow" || fail "normal job"
pass "background jobs show changing pressure, --force takes a counted slot, waiters resume"

echo 6 > "$work/load"
bash "$work/cli" bg run cancel & cancel=$!
await grep -qs 'load/core 3' "$J/cancel/progress"
touch "$J/cancel/cancel-requested"
rc=0; wait "$cancel" || rc=$?
[ "$rc" = 130 ] && [ ! -s "$J/cancel/progress" ] && ! grep -q '^cancel$' "$work/started" || fail "cancel"
pass "cancel while waiting never launches"
