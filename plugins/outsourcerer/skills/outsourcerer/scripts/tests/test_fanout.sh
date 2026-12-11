#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_fanout.sh -- the default launch cap comes from cores, load, free memory and plan size, never a
# flat 3, and never below 2 while two tasks exist; plan start's width and critical-path lines.
# OFFLINE ONLY: cores, load and memory come through the seams the product reads (_osrc_fp_ncpu,
# _osrc_fp_load1, _osrc_fo_mem_mb); the vm_stat and /proc parsers are fed stub output via PATH.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/osrc-test-fanout.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/state" HOME="$TMP/home"; mkdir -p "$OSRC_HOME" "$HOME"
export GIT_CEILING_DIRECTORIES="$TMP"
unset OSRC_FACTORY_PARALLEL OSRC_FACTORY_PARALLEL_MAX OSRC_FACTORY_LANE_MB
export OSRC_FACTORY_PROFILE=/nonexistent
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# Machine seams: S_CPU cores, S_LOAD 1-minute load, S_MEM MB available ("" = unknown).
S_CPU=10; S_LOAD=0; S_MEM=65536
_osrc_fp_ncpu()   { printf '%s' "$S_CPU"; }
_osrc_fp_load1()  { printf '%s' "$S_LOAD"; }
_osrc_fo_mem_mb() { printf '%s' "$S_MEM"; }
cap() { _osrc_fo_auto_cap "$@" | cut -f1; }
why() { _osrc_fo_auto_cap "$@" | cut -f2-; }

# 1. A roomy idle machine with a big plan: the ceiling, not 3.
S_CPU=10 S_LOAD=0 S_MEM=65536
[ "$(cap 20)" = 16 ] && grep -q 'limit: ceiling 16' <<<"$(why 20)" \
  && ok "idle 10-core, 64 GB, 20 tasks: cap 16 (the ceiling), not a flat 3" || bad "idle roomy: $(cap 20) / $(why 20)"
[ "$(_osrc_fp_max_parallel "" 20)" = 16 ] && ok "_osrc_fp_max_parallel uses the derived cap when nothing is set" || bad "max_parallel default: $(_osrc_fp_max_parallel "" 20)"

# 2. Load eats cpu room: 10 cores at load 6 -> 4 idle -> 8 slots.
S_LOAD=6
[ "$(cap 20)" = 8 ] && grep -q '10 cores at load 6 leave room for 8' <<<"$(why 20)" && grep -q 'limit: cpu' <<<"$(why 20)" \
  && ok "load 6 on 10 cores: cap 8, and the reason names cores, load and the cpu limit" || bad "load: $(cap 20) / $(why 20)"
S_LOAD=7.5
[ "$(cap 20)" = 5 ] && ok "a fractional load is read (10 - 7.5 = 2.5 idle cores -> 5)" || bad "fractional load: $(cap 20)"

# 3. Memory: 4 GB free at 768 MB a lane fits 5.
S_LOAD=0 S_MEM=4096
[ "$(cap 20)" = 5 ] && grep -q '4.0 GB free fits 5 at 768 MB each' <<<"$(why 20)" && grep -q 'limit: memory' <<<"$(why 20)" \
  && ok "4 GB free: cap 5, limited by memory, and it says so" || bad "memory: $(cap 20) / $(why 20)"
[ "$(OSRC_FACTORY_LANE_MB=2048 cap 20)" = 2 ] && ok "OSRC_FACTORY_LANE_MB tunes the memory per lane" || bad "lane mb: $(OSRC_FACTORY_LANE_MB=2048 cap 20)"

# 4. Plan headroom: never more slots than tasks.
S_MEM=65536
[ "$(cap 6)" = 6 ] && grep -q 'limit: plan size' <<<"$(why 6)" && ok "6 tasks: cap 6 (plan size), no idle slots" || bad "plan size: $(cap 6) / $(why 6)"
[ "$(cap 1)" = 1 ] && ok "a one-task plan gets cap 1" || bad "one task: $(cap 1)"

# 5. Never serialise: an overloaded or tiny machine still runs two independent tasks side by side.
S_CPU=8 S_LOAD=40
[ "$(cap 12)" = 2 ] && grep -q 'floor 2' <<<"$(why 12)" && grep -q 'never runs independent tasks one by one' <<<"$(why 12)" \
  && ok "load 40 on 8 cores: cap 2 with the floor named (the load gate pauses, the cap never serialises)" || bad "floor: $(cap 12) / $(why 12)"
S_CPU=1 S_LOAD=0 S_MEM=512
[ "$(cap 5)" = 2 ] && ok "1 core and 512 MB: still 2 (the old default was 1)" || bad "tiny: $(cap 5)"

# 6. Unknown readings never shrink the cap; ceiling is tunable and bounded.
S_CPU="" S_LOAD="" S_MEM=""
[ "$(cap 30)" = 16 ] && grep -q 'core count unknown' <<<"$(why 30)" && grep -q 'free memory unknown' <<<"$(why 30)" \
  && ok "unknown cores and memory: the ceiling, and the reason says what was unknown" || bad "unknown: $(cap 30) / $(why 30)"
[ "$(OSRC_FACTORY_PARALLEL_MAX=24 cap 30)" = 24 ] && [ "$(OSRC_FACTORY_PARALLEL_MAX=99 cap 50)" = 32 ] \
  && ok "OSRC_FACTORY_PARALLEL_MAX raises the ceiling, bounded at 32" || bad "ceiling: $(OSRC_FACTORY_PARALLEL_MAX=24 cap 30) $(OSRC_FACTORY_PARALLEL_MAX=99 cap 50)"
S_CPU=abc S_LOAD=x S_MEM=y
[ "$(cap 30)" = 16 ] && ok "garbage readings count as unknown" || bad "garbage: $(cap 30)"

# 7. Explicit settings still win and are validated (1-32).
[ "$(OSRC_FACTORY_PARALLEL=20 _osrc_fp_max_parallel)" = 20 ] && ok "OSRC_FACTORY_PARALLEL=20 is accepted (the old limit was 16)" || bad "env 20"
( _osrc_fp_max_parallel 33 ) 2>/dev/null && bad "a cap of 33 was accepted" || ok "an explicit cap over 32 is refused"
( _osrc_fp_max_parallel 0 ) 2>/dev/null && bad "a cap of 0 was accepted" || ok "an explicit cap of 0 is refused"

# 8. The memory reader parses vm_stat (macOS) through a PATH stub; skipped where /proc/meminfo wins.
unset -f _osrc_fo_mem_mb; . "$SCRIPT_DIR/../lib/fanout.sh"
if [ -r /proc/meminfo ]; then
  m="$(_osrc_fo_mem_mb)"; case "$m" in ''|*[!0-9]*) bad "MemAvailable not read: '$m'";; *) ok "Linux: MemAvailable read ($m MB)";; esac
else
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/vm_stat" <<'STUB'
#!/bin/sh
cat <<'OUT'
Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                    65536.
Pages active:                                 999999.
Pages inactive:                               131072.
Pages speculative:                              1024.
Pages throttled:                                   0.
Pages wired down:                             500000.
Pages purgeable:                                1024.
OUT
STUB
  chmod +x "$TMP/bin/vm_stat"
  # (65536 + 131072 + 1024 + 1024) pages x 16 KiB = 3104 MiB; active and wired never count.
  [ "$(PATH="$TMP/bin:$PATH" _osrc_fo_mem_mb)" = 3104 ] && ok "macOS: vm_stat free+inactive+speculative+purgeable read as 3104 MB" \
    || bad "vm_stat parse: $(PATH="$TMP/bin:$PATH" _osrc_fo_mem_mb)"
fi

# 9. plan start's width and critical path, from parsed rows (key prompt after files extra hold).
RS="$(printf '\036')"
rows="api${RS}x${RS}${RS}${RS}${RS}
ui${RS}x${RS}api${RS}${RS}${RS}
e2e${RS}x${RS}ui,docs${RS}${RS}${RS}
docs${RS}x${RS}${RS}${RS}${RS}
lint${RS}x${RS}${RS}${RS}${RS}
ask${RS}x${RS}${RS}${RS}--hold$(printf '\037')pick A or B$(printf '\037')${RS}"
out="$(_osrc_fo_report "$rows" 8)"
grep -q 'In parallel now: 3 of 6 task(s) start together (cap 8)' <<<"$out" \
  && ok "3 of 6 start now: tasks with after= or hold= are not counted" || bad "now: $out"
grep -q 'Critical path (3 step(s), the shortest the plan can take): api -> ui -> e2e' <<<"$out" \
  && ok "critical path follows the longest after= chain" || bad "path: $out"
out="$(_osrc_fo_report "$rows" 2)"
grep -q 'In parallel now: 2 of 6 task(s) start together (cap 2); 1 more start as slots free' <<<"$out" \
  && ok "a cap below the ready count says how many wait for a slot" || bad "capped: $out"
flat="a${RS}x${RS}${RS}${RS}${RS}
b${RS}x${RS}${RS}${RS}${RS}"
grep -q 'Critical path (1 step(s), the shortest the plan can take): a$' <<<"$(_osrc_fo_report "$flat" 4)" \
  && ok "a flat plan's critical path is one step" || bad "flat: $(_osrc_fo_report "$flat" 4)"

echo "fanout: $pass passed, $fail failed"
[ "$fail" = 0 ]
