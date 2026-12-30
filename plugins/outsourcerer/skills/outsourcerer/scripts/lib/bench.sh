# lib/bench.sh — `bench routing`: one named model against routing (`advise`), same tasks, scored.
#
#   outsourcerer bench routing [--model LANE:MODEL] [--task a,b] [--run] [--spend-ok]
#                              [--out FILE] [--secs N]
#
# The task set lives in lib/bench-routing/<task>/: prompt.txt (what the lane is told), repo/ (a small
# buggy project with real unittest tests, red as shipped) and solution/ (a reference fix that turns
# them green; the bench never shows it to a lane, the suite uses it to prove each task is checkable).
#
# Two arms run every task: "single" sends it to the one model you name (--model, default cc:opus),
# "routed" sends it wherever `advise --json` recommends for that task's prompt. Each dispatch is a
# real foreground `edit --provider <lane> -m <model>` inside a fresh git repo under
# $OSRC_HOME/bench/routing/<stamp>/<arm>/<task>, so every gate a normal launch meets applies.
#
# Score per task and arm:
#   tests   the fixture's ORIGINAL tests run against the lane's code (tests/ is restored from the
#           fixture first, so a lane that edits or deletes a test cannot pass by doing so);
#   edited  whether the lane touched tests/ at all (reported, never silently forgiven);
#   guards  findings from `guards run --json` over the lane's diff (every built-in guard, so the
#           honesty guard counts once it ships; observe-mode failures count as findings);
#   secs    wall time of the dispatch; cash = cost_usd summed over ledger rows the dispatch added
#           (a different job writing the ledger at the same moment would be counted too).
#
# Default is a DRY RUN: it prints the plan (lane, model, billing class per arm and task) and the
# cash estimate, and runs nothing. --run executes it. A metered or unknown-billing lane anywhere in
# the plan refuses --run (exit 3) unless --spend-ok is on THIS command; --spend-ok is then passed to
# each dispatch, whose own spend gate still decides. Exit: 0 done, 2 usage, 3 paid lane refused.

_OSRC_BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/bench-routing"
_OSRC_BENCH_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)/outsourcerer.sh"

_osrc_bench_usage() {
  cat >&2 <<'EOF'
usage: outsourcerer bench routing [--model LANE:MODEL] [--task a,b] [--run] [--spend-ok] [--out FILE] [--secs N]
  Same tasks, one named model (default cc:opus) vs routing (advise). Dry run unless --run.
  Paid (metered/unknown) lanes need --spend-ok with --run. Tasks: lib/bench-routing/.
       outsourcerer bench sharing [--seed N] [--run --budget CALLS] [--resume ID | --cancel ID]
EOF
}

# _osrc_bench_tasks <csv-or-empty> -> task names, one per line (fixture order).
_osrc_bench_tasks() {
  local want="${1:-}" d n
  for d in "$_OSRC_BENCH_DIR"/*/; do
    n="$(basename "$d")"
    [ -f "$d/prompt.txt" ] && [ -d "$d/repo/tests" ] || continue
    if [ -n "$want" ]; then case ",$want," in *",$n,"*) ;; *) continue ;; esac; fi
    printf '%s\n' "$n"
  done
}

# _osrc_bench_split <model-spec> -> "alias<TAB>effort" (opus@high -> opus high).
_osrc_bench_split() {
  case "$1" in *@*) printf '%s\t%s\n' "${1%@*}" "${1##*@}" ;; *) printf '%s\t\n' "$1" ;; esac
}

# _osrc_bench_route <arm> <task> <single-spec> -> one TSV line:
#   lane model billing est_cash why
_osrc_bench_route() {
  local arm="$1" task="$2" spec="$3" lane model billing est why js basis
  if [ "$arm" = single ]; then
    lane="${spec%%:*}"; model="${spec#*:}"; why="named model"; est=""
  else
    js="$(cmd_advise --json "$(cat "$_OSRC_BENCH_DIR/$task/prompt.txt")" 2>/dev/null)" || js=""
    lane="$(printf '%s' "$js" | jq -r '.recommendation.lane // empty' 2>/dev/null)"
    model="$(printf '%s' "$js" | jq -r '.recommendation.model // .recommendation.alias // empty' 2>/dev/null)"
    basis="$(printf '%s' "$js" | jq -r '.recommendation.cost_basis // empty' 2>/dev/null)"
    est="$(printf '%s' "$js" | jq -r '.factors.cost_per_task // empty' 2>/dev/null)"
    [ "$basis" = plan ] && est=0
    why="$(printf '%s' "$js" | jq -r '.recommendation.reason // empty' 2>/dev/null | tr '\t|' '  ')"
    if [ -z "$lane" ] || [ -z "$model" ]; then lane="-"; model="-"; why="advise gave no pick"; fi
  fi
  billing="unknown"
  [ "$lane" = "-" ] || billing="$(osrc_lane_billing "$lane" "$(_osrc_bench_split "$model" | cut -f1)" 2>/dev/null | head -1)"
  [ -n "$billing" ] || billing=unknown
  case "$billing" in subscription|free) [ -n "$est" ] || est=0 ;; esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$lane" "$model" "$billing" "${est:-?}" "$why"
}

# _osrc_bench_score <fixture> <workdir> <scoredir> -> "ok<TAB>passed<TAB>total"
_osrc_bench_score() {
  local fx="$1" wd="$2" sc="$3" out rc=0 ran fails errs
  rm -rf "$sc"; mkdir -p "$sc"
  # A lane's bytecode cache is never copied: tar keeps mtimes, so a .pyc built before the fix can
  # match the fixed source's size and mtime-second and run the old code. -B writes no new cache.
  (cd "$wd" && tar cf - --exclude .git --exclude __pycache__ --exclude '*.pyc' . ) | (cd "$sc" && tar xf -) || return 1
  rm -rf "$sc/tests"; cp -R "$fx/repo/tests" "$sc/tests"
  if type _timeout >/dev/null 2>&1; then
    out="$(cd "$sc" && _timeout 120 python3 -I -B -m unittest discover -s tests 2>&1)" || rc=$?
  else
    out="$(cd "$sc" && python3 -I -B -m unittest discover -s tests 2>&1)" || rc=$?
  fi
  ran="$(printf '%s\n' "$out" | sed -n 's/^Ran \([0-9]*\) test.*/\1/p' | tail -1)"
  fails="$(printf '%s\n' "$out" | sed -n 's/.*failures=\([0-9]*\).*/\1/p' | tail -1)"
  errs="$(printf '%s\n' "$out" | sed -n 's/.*errors=\([0-9]*\).*/\1/p' | tail -1)"
  ran="${ran:-0}"; fails="${fails:-0}"; errs="${errs:-0}"
  local passed=$((ran - fails - errs)); [ "$passed" -ge 0 ] || passed=0
  [ "$rc" = 0 ] && [ "$ran" -gt 0 ] && printf 'yes\t%s\t%s\n' "$passed" "$ran" || printf 'no\t%s\t%s\n' "$passed" "$ran"
}

# _osrc_bench_ledger_cash <ledger> <skip-lines> -> "cash<TAB>rows" over rows past <skip-lines>.
_osrc_bench_ledger_cash() {
  [ -f "$1" ] || { printf '0\t0\n'; return; }
  tail -n "+$(( $2 + 1 ))" "$1" | jq -rs '[.[] | (.cost_usd // "0") | tonumber? // 0] | "\(add // 0)\t\(length)"' 2>/dev/null \
    || printf '0\t0\n'
}

# _osrc_bench_one <arm> <task> <lane> <model> <runroot> <spend-ok 0|1> <secs> -> TSV result line:
#   ok passed total edited findings guards secs cash rows rc
_osrc_bench_one() {
  local arm="$1" task="$2" lane="$3" model="$4" root="$5" spend="$6" secs="$7"
  local fx="$_OSRC_BENCH_DIR/$task" wd="$root/$arm/$task" self="$_OSRC_BENCH_SELF"
  local mal eff g=(git -c user.name=bench -c user.email=bench@localhost -c commit.gpgsign=false)
  mal="$(_osrc_bench_split "$model" | cut -f1)"; eff="$(_osrc_bench_split "$model" | cut -f2)"
  mkdir -p "$wd" && cp -R "$fx/repo/." "$wd/" || return 1
  ( cd "$wd" && "${g[@]}" init -q && "${g[@]}" add -A && "${g[@]}" commit -qm "bench base: $task" \
      && "${g[@]}" branch bench-base && "${g[@]}" checkout -qb bench-lane ) >/dev/null 2>&1 || return 1
  local args=(edit); [ "$spend" = 1 ] && args+=(--spend-ok)
  args+=(--provider "$lane" -m "$mal"); [ -n "$eff" ] && args+=(--effort "$eff")
  args+=("$(cat "$fx/prompt.txt")")
  local led="$OSRC_HOME/ledger.jsonl" before=0 t0 rc=0
  [ -f "$led" ] && before="$(wc -l <"$led" | tr -d ' ')"
  t0="$(date +%s)"
  if type _timeout >/dev/null 2>&1; then
    (cd "$wd" && OSRC_NO_AUTODETACH=1 _timeout "$secs" env -u OSRC_SOURCED "$self" "${args[@]}") >"$root/$arm/$task.log" 2>&1 </dev/null || rc=$?
  else
    (cd "$wd" && OSRC_NO_AUTODETACH=1 env -u OSRC_SOURCED "$self" "${args[@]}") >"$root/$arm/$task.log" 2>&1 </dev/null || rc=$?
  fi
  local el=$(( $(date +%s) - t0 )) score edited=no gj findings guards cash
  score="$(_osrc_bench_score "$fx" "$wd" "$root/$arm/.score-$task")" || score="no	0	0"
  rm -rf "$root/$arm/.score-$task"
  # Committed, staged, unstaged and new files under tests/ all count (.gitignore drops caches).
  [ -n "$(cd "$wd" && { git diff --name-only bench-base -- tests; git ls-files --others --exclude-standard -- tests; } 2>/dev/null)" ] && edited=yes
  gj="$(cd "$wd" && env -u OSRC_SOURCED "$self" guards run --json --base bench-base --lane "bench-$arm-$task" 2>/dev/null </dev/null | tail -1)"
  findings="$(printf '%s' "$gj" | jq -r '[.failed[]? | ((.findings // .what) | length)] | add // 0' 2>/dev/null)"
  guards="$(printf '%s' "$gj" | jq -r '[.failed[]?.guard] | join(",")' 2>/dev/null)"
  [ -n "$findings" ] || { findings="?"; guards="guards did not run"; }
  cash="$(_osrc_bench_ledger_cash "$led" "$before")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$score" "$edited" "$findings" "${guards:--}" "$el" "$cash" "$rc"
}

cmd_bench() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    routing) ;;
    sharing) python3 -I -B -X utf8 "$_OSRC_BENCH_DIR/../bench_sharing.py" "$_OSRC_BENCH_SELF" "$OSRC_HOME" "$@"; return ;;
    ""|-h|--help|help) _osrc_bench_usage; return 0 ;;
    *) echo "bench: unknown bench '$sub' (have: routing, sharing)" >&2; _osrc_bench_usage; return 2 ;;
  esac
  local spec="cc:opus" only="" run=0 spend=0 out="" secs=900
  while [ $# -gt 0 ]; do
    case "$1" in
      --model) [ -n "${2:-}" ] || { echo "bench: --model needs LANE:MODEL" >&2; return 2; }; spec="$2"; shift 2 ;;
      --task)  [ -n "${2:-}" ] || { echo "bench: --task needs a,b" >&2; return 2; }; only="$2"; shift 2 ;;
      --out)   [ -n "${2:-}" ] || { echo "bench: --out needs a file" >&2; return 2; }; out="$2"; shift 2 ;;
      --secs)  case "${2:-}" in ''|*[!0-9]*|0) echo "bench: --secs needs a positive number" >&2; return 2 ;; esac; secs="$2"; shift 2 ;;
      --run) run=1; shift ;;
      --spend-ok) spend=1; shift ;;
      -h|--help) _osrc_bench_usage; return 0 ;;
      *) echo "bench: unknown flag $1" >&2; _osrc_bench_usage; return 2 ;;
    esac
  done
  case "$spec" in *:?*) ;; *) echo "bench: --model must be LANE:MODEL (e.g. cc:opus), got '$spec'" >&2; return 2 ;; esac
  # The global parser swallows a --spend-ok placed before the verb into OSRC_SPEND_OK.
  [ "${OSRC_SPEND_OK:-0}" = 1 ] && spend=1
  have jq || { echo "bench: needs jq" >&2; return 2; }
  have python3 || { echo "bench: needs python3 (the task set's tests are Python unittest)" >&2; return 2; }
  local tasks; tasks="$(_osrc_bench_tasks "$only")"
  [ -n "$tasks" ] || { echo "bench: no tasks matched '${only:-*}' in $_OSRC_BENCH_DIR" >&2; return 2; }

  local root="$OSRC_HOME/bench/routing/$(date +%Y%m%d-%H%M%S)-$$" plan t arm line paid=""
  mkdir -p "$root" || return 2
  plan="$root/plan.tsv"; : >"$plan"
  for t in $tasks; do
    for arm in single routed; do
      line="$(_osrc_bench_route "$arm" "$t" "$spec")"
      printf '%s\t%s\t%s\n' "$t" "$arm" "$line" >>"$plan"
    done
  done
  paid="$(awk -F'\t' '$5 != "subscription" && $5 != "free" { print $3 ":" $4 " (" $5 ")" }' "$plan" | sort -u | tr '\n' ' ' | sed 's/ *$//')"

  local md="$root/report.md"
  {
    printf '# Routing bench: one model vs routed\n\n'
    printf 'Single model: `%s`. Tasks: %s. Fixtures: lib/bench-routing.\n\n' "$spec" "$(printf '%s' "$tasks" | tr '\n' ' ')"
    printf '## Plan\n\n| Task | Arm | Lane:model | Billing | Est. cash | Why |\n|---|---|---|---|---|---|\n'
    awk -F'\t' '{ e = ($6 == "?") ? "?" : sprintf("$%.2f", $6); printf "| %s | %s | %s:%s | %s | %s | %s |\n", $1, $2, $3, $4, $5, e, $7 }' "$plan"
    printf '\n'
    if [ -n "$paid" ]; then printf 'Paid or unproven lanes in this plan: %s. `--run` refuses them without `--spend-ok`.\n\n' "$paid"
    else printf 'Every lane in this plan is plan-included or free: $0 cash expected.\n\n'; fi
  } >"$md"

  if [ "$run" = 0 ]; then
    printf '\nDry run: nothing was dispatched. Add --run to execute (%s dispatches).\n' "$(wc -l <"$plan" | tr -d ' ')" >>"$md"
    cat "$md"; [ -z "$out" ] || cp "$md" "$out"
    return 0
  fi
  if [ -n "$paid" ] && [ "$spend" = 0 ]; then
    cat "$md"
    printf 'bench: refused, paid lanes need consent: %s\nNEXT: rerun with --spend-ok to allow these lanes for this bench, or pick a plan-included --model.\n' "$paid" >&2
    return 3
  fi
  if awk -F'\t' '$3 == "-" { f = 1 } END { exit !f }' "$plan"; then
    echo "bench: advise gave no pick for some task (see the plan in $md); nothing ran" >&2; cat "$md"; return 2
  fi

  local res="$root/results.tsv" r lane model; : >"$res"
  while IFS='	' read -r t arm lane model _b _e _w; do
    printf 'bench: %s / %s on %s:%s ...\n' "$t" "$arm" "$lane" "$model" >&2
    r="$(_osrc_bench_one "$arm" "$t" "$lane" "$model" "$root" "$spend" "$secs")" || r="no	0	0	no	?	setup failed	0	0	0	1"
    printf '%s\t%s\t%s:%s\t%s\t%s\n' "$t" "$arm" "$lane" "$model" "$_b" "$r" >>"$res"
  done <"$plan"

  # results.tsv: 1 task 2 arm 3 lane:model 4 billing 5 ok 6 passed 7 total 8 edited 9 findings
  #              10 guards 11 secs 12 cash 13 rows 14 rc
  {
    printf '## Results\n\n| Arm | Tasks solved | Tests passed | Guard findings | Edited tests | Wall time | Cash (ledger) | Plan runs |\n|---|---|---|---|---|---|---|---|\n'
    for arm in single routed; do
      awk -F'\t' -v a="$arm" '$2 == a { n++; if ($5 == "yes") s++; p += $6; tt += $7; if ($9 != "?") f += $9; else fu++;
          if ($8 == "yes") e++; w += $11; c += $12; if ($4 == "subscription") pr++ }
        END { printf "| %s | %d/%d | %d/%d | %d%s | %d | %ds | $%.4f | %d |\n", a, s, n, p, tt, f, (fu ? " (" fu " unscored)" : ""), e, w, c, pr }' "$res"
    done
    printf '\n## Per task\n\n| Task | Arm | Lane:model | Solved | Tests | Guard findings | Edited tests | Secs | Cash | Exit |\n|---|---|---|---|---|---|---|---|---|---|\n'
    awk -F'\t' '{ g = ($9 == "0") ? "0" : $9 " (" $10 ")"; printf "| %s | %s | %s | %s | %s/%s | %s | %s | %s | $%.4f | %s |\n", $1, $2, $3, $5, $6, $7, g, $8, $11, $12, $14 }' "$res"
    printf '\nTests are the fixture originals, restored before scoring. Cash is summed from ledger rows each dispatch added. Work dirs and logs: %s\n' "$root"
  } >>"$md"
  cat "$md"; [ -z "$out" ] || cp "$md" "$out"
  return 0
}
