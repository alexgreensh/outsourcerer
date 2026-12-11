# fanout.sh: how wide `plan start` / `plan run` launch when nobody set a cap, and the critical path.
# Sourced by outsourcerer.sh's lib/*.sh glob; only CALLS other lib functions at run time.
#
# The default launch cap is derived from this machine, not a flat number:
#   cpu room    = 2 x idle cores (cores minus the 1-minute load). A lane is mostly waiting on a remote
#                 model, so it uses about half a core on average.
#   memory room = available memory / OSRC_FACTORY_LANE_MB (768 MB per lane, a CLI agent plus its tools).
#   plan room   = how many tasks the plan holds (more slots than tasks buys nothing).
#   ceiling     = OSRC_FACTORY_PARALLEL_MAX (16).
# The cap is the smallest of these, but never below 2 while two tasks exist: the cap throttles, it
# never serialises independent work. A machine that is truly overloaded is paused by the resource
# gate (load per core, swap, disk) pass by pass, which is the right tool for "not now".
# Readings come through seams the tests replace: _osrc_fp_ncpu, _osrc_fp_load1, _osrc_fo_mem_mb.

# _osrc_fo_mem_mb -> available memory in MB (free + reclaimable), else nothing.
# Linux: MemAvailable. macOS: vm_stat free + inactive + speculative + purgeable pages.
_osrc_fo_mem_mb() {
  local kb
  if [ -r /proc/meminfo ]; then
    kb="$(awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null)"
    case "$kb" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s' $(( kb / 1024 )); return 0
  fi
  command -v vm_stat >/dev/null 2>&1 || return 0
  vm_stat 2>/dev/null | awk '
    /page size of/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) ps = $i }
    /^Pages (free|inactive|speculative|purgeable):/ { v = $NF; gsub(/\./, "", v); n += v }
    END { if (ps > 0 && n > 0) printf "%d", n * ps / 1048576 }'
}

# _osrc_fo_num <value> -> rc0 when value is a plain non-negative number.
_osrc_fo_num() { case "$1" in ''|.|*[!0-9.]*|*.*.*) return 1 ;; esac; return 0; }

# _osrc_fo_auto_cap [plan-tasks] -> "N<TAB>why". N is the launch cap; why names every reading used.
_osrc_fo_auto_cap() {
  local tasks="${1:-}" n l m lane ceil cap why cpu="" mem="" lim
  ceil="${OSRC_FACTORY_PARALLEL_MAX:-16}"
  case "$ceil" in ''|*[!0-9]*|0) ceil=16 ;; esac
  [ "$ceil" -le 32 ] || ceil=32
  lane="${OSRC_FACTORY_LANE_MB:-768}"
  case "$lane" in ''|*[!0-9]*|0) lane=768 ;; esac
  n="$(_osrc_fp_ncpu)"; l="$(_osrc_fp_load1)"; m="$(_osrc_fo_mem_mb)"
  _osrc_fo_num "$n" || n=""; _osrc_fo_num "$l" || l=""; _osrc_fo_num "$m" || m=""
  cap="$ceil"; lim="ceiling $ceil (OSRC_FACTORY_PARALLEL_MAX)"; why=""
  if [ -n "$n" ]; then
    cpu="$(awk -v n="$n" -v l="${l:-0}" 'BEGIN { i = n - l; if (i < 0) i = 0; printf "%d", i * 2 }')"
    why="$n cores at load ${l:-unknown} leave room for $cpu"
    [ "$cpu" -ge "$cap" ] || { cap="$cpu"; lim="cpu"; }
  else why="core count unknown"; fi
  if [ -n "$m" ]; then
    mem="$(( ${m%%.*} / lane ))"
    why="$why; $(awk -v m="$m" 'BEGIN { printf "%.1f", m / 1024 }') GB free fits $mem at $lane MB each"
    [ "$mem" -ge "$cap" ] || { cap="$mem"; lim="memory"; }
  else why="$why; free memory unknown"; fi
  if [ -n "$tasks" ] && [ "$tasks" -gt 0 ] 2>/dev/null; then
    why="$why; the plan holds $tasks task(s)"
    [ "$tasks" -ge "$cap" ] || { cap="$tasks"; lim="plan size"; }
  fi
  why="$why; ceiling $ceil"
  # Never serialise: two independent tasks always get two slots (the gate pauses a busy machine).
  if [ "$cap" -lt 2 ]; then
    if [ -n "$tasks" ] && [ "$tasks" -le 1 ] 2>/dev/null; then cap=1
    else cap=2; lim="floor 2 (the cap throttles, it never runs independent tasks one by one; the load gate pauses a busy machine)"; fi
  fi
  printf '%s\t%s (limit: %s)' "$cap" "$why" "$lim"
}

# _osrc_fo_paths <rows> -> two lines from plan-start rows (fields split by \036: key prompt after ...):
#   "path<TAB>k1 -> k2 -> k3"  the longest after= chain (ties: the first listed)
#   "now<TAB>N"                tasks with no after= and no hold= (the parser puts "--hold\037" in extra),
#                              i.e. ready to start at once
# after= only names earlier lines (the parser enforces it), so one pass in order is enough.
_osrc_fo_paths() {
  printf '%s\n' "$1" | awk -F '\036' '
    NF == 0 || $1 == "" { next }
    {
      k = $1; d = 1; p = ""
      na = split($3, a, ",")
      for (i = 1; i <= na; i++) { if (a[i] in depth && depth[a[i]] + 1 > d) { d = depth[a[i]] + 1; p = a[i] } }
      depth[k] = d; prev[k] = p
      if (d > best) { best = d; last = k }
      if ($3 == "" && index($5, "--hold\037") == 0) now++
    }
    END {
      s = last; path = last
      while (prev[s] != "") { s = prev[s]; path = s " -> " path }
      printf "path\t%s\nnow\t%d\n", path, now
    }'
}

# _osrc_fo_report <rows> <cap> -> the lines plan start prints about width and the critical path.
_osrc_fo_report() {
  local rows="$1" cap="$2" out path now total steps
  out="$(_osrc_fo_paths "$rows")"
  path="$(printf '%s\n' "$out" | sed -n 's/^path	//p')"
  now="$(printf '%s\n' "$out" | sed -n 's/^now	//p')"; now="${now:-0}"
  total="$(printf '%s\n' "$rows" | awk -F '\036' '$1 != "" { c++ } END { print c + 0 }')"
  steps="$(printf '%s' "$path" | awk -F ' -> ' '{ print NF }')"
  [ "$now" -le "$cap" ] 2>/dev/null && printf 'In parallel now: %s of %s task(s) start together (cap %s).\n' "$now" "$total" "$cap" \
    || printf 'In parallel now: %s of %s task(s) start together (cap %s); %s more start as slots free.\n' "$cap" "$total" "$cap" "$(( now - cap ))"
  printf 'Critical path (%s step(s), the shortest the plan can take): %s\n' "${steps:-0}" "$path"
}
