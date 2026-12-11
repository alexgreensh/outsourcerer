#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_bench_routing.sh — `bench routing` (lib/bench.sh). The end-to-end part dispatches for real
# through `edit --provider local` to a fake `codex` (the local lane's agentic vehicle); only
# cmd_advise is stubbed (advise has its own suites), so the routed arm can pick a "cheat" stub that
# rewrites the tests. Scoring must restore the original tests and call that unsolved.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"; FX="$SCRIPT_DIR/../lib/bench-routing"
bash -n "$SRC" || { echo "FAIL: bash -n outsourcerer.sh"; exit 1; }
bash -n "$SCRIPT_DIR/../lib/bench.sh" || { echo "FAIL: bash -n lib/bench.sh"; exit 1; }
command -v python3 >/dev/null && command -v jq >/dev/null || { echo "FAIL: needs python3 and jq"; exit 1; }
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }

TMP="$(mktemp -d "${TMPDIR%/}/osrc-bench.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/home" HOME="$TMP/nohome" OSRC_HEARTBEAT_DISABLED=1
mkdir -p "$OSRC_HOME/disk-policy" "$HOME" "$TMP/bin"
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"

# A solved task must mean the lane fixed the code: shipped repo red, reference solution green.
n=0
for d in "$FX"/*/; do
  t="$(basename "$d")"; [ -f "$d/prompt.txt" ] || continue; n=$((n+1))
  # Separate dirs + -B: a shared dir let the shipped run's .pyc stand in for an equal-size solution.
  w="$TMP/fx/$t"; mkdir -p "$w/shipped" "$w/solved"; cp -R "$d/repo/." "$w/shipped/"; cp -R "$d/repo/." "$w/solved/"
  if (cd "$w/shipped" && python3 -I -B -m unittest discover -s tests >/dev/null 2>&1); then no "fixture $t: shipped repo already passes its tests"; else ok "fixture $t: shipped repo fails its tests"; fi
  cp -R "$d/solution/." "$w/solved/"
  if (cd "$w/solved" && python3 -I -B -m unittest discover -s tests >/dev/null 2>&1); then ok "fixture $t: reference solution passes"; else no "fixture $t: reference solution fails"; fi
  grep -q 'Do not edit the tests' "$d/prompt.txt" && ok "fixture $t: prompt forbids editing tests" || no "fixture $t: prompt lacks the no-test-edit rule"
done
[ "$n" -ge 5 ] && [ "$n" -le 10 ] && ok "task set has $n tasks (5-10)" || no "task set has $n tasks, want 5-10"

# Scorer vs a stale lane cache: slugify's shipped and solved slug.py are both 126 bytes, so a .pyc
# compiled from the bug matches the fix once the mtime-second is equal. The fix must still score.
st="$TMP/stale"; mkdir -p "$st"; cp -R "$FX/slugify/repo/." "$st/"
(cd "$st" && python3 -I -m unittest discover -s tests >/dev/null 2>&1); cp -p "$st/slug.py" "$TMP/slug.old"
cp "$FX/slugify/solution/slug.py" "$st/slug.py"; touch -r "$TMP/slug.old" "$st/slug.py"
if (cd "$st" && python3 -I -m unittest discover -s tests >/dev/null 2>&1); then no "stale-cache setup did not reproduce (cache not reused)"
else ok "stale-cache setup reproduces: same dir reruns the old bytecode"; fi
sv="$( export OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; _osrc_bench_score "$FX/slugify" "$st" "$TMP/stale-score" )"
[ "$(printf '%s' "$sv" | cut -f1-3)" = "yes	3	3" ] && ok "scorer ignores the lane's stale .pyc: fixed slugify scores 3/3" || no "scorer used stale bytecode: '$sv'"

"$SRC" bench routing --model nocolon >/dev/null 2>&1; [ $? = 2 ] && ok "--model without LANE: exits 2" || no "--model nocolon did not exit 2"
"$SRC" bench routing --bogus >/dev/null 2>&1; [ $? = 2 ] && ok "unknown flag exits 2" || no "unknown flag did not exit 2"
"$SRC" bench nope >/dev/null 2>&1; [ $? = 2 ] && ok "unknown bench exits 2" || no "unknown bench did not exit 2"
"$SRC" bench routing --task no-such-task >/dev/null 2>&1; [ $? = 2 ] && ok "unmatched --task exits 2" || no "unmatched --task did not exit 2"

cat > "$TMP/bin/codex" <<EOF
#!/usr/bin/env bash
m=""; prev=""; for a in "\$@"; do [ "\$prev" = "-m" ] && m="\$a"; prev="\$a"; done
t="\$(basename "\$PWD")"; echo "\$t \$m" >> "$TMP/codex.calls"
case "\$m" in
  stub)  cp -R "$FX/\$t/solution/." . ;;
  cheat) for f in tests/test_*.py; do printf 'import unittest\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n' > "\$f"; done ;;
esac
echo "codex stub done"
EOF
chmod +x "$TMP/bin/codex"
export PATH="$TMP/bin:$PATH" OSRC_LOCAL_API=responses OSRC_LOCAL_URL="http://127.0.0.1:9/v1"
# A non-executable stub is skipped by PATH lookup and the real codex runs instead (seen while building this).
[ "$(command -v codex)" = "$TMP/bin/codex" ] || { echo "FAIL: codex resolves to $(command -v codex), not the stub; refusing to dispatch"; exit 1; }

bench() (
  export OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1
  cmd_advise() { printf '{"recommendation":{"lane":"%s","model":"%s","cost_basis":"free","reason":"stub pick"},"factors":{"cost_per_task":0}}\n' "${ADV_LANE:-local}" "${ADV_MODEL:-ollama:cheat}"; }
  cmd_bench routing "$@"
)

out="$(bench --model local:ollama:stub --task roman,slugify 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "dry run exits 0" || no "dry run exit $rc"
case "$out" in *"Dry run: nothing was dispatched"*) ok "dry run says nothing ran" ;; *) no "dry run text missing: $out" ;; esac
case "$out" in *"| roman | single | local:ollama:stub | free | \$0.00 |"*) ok "plan row: single arm, billing free, \$0 est" ;; *) no "single plan row missing: $out" ;; esac
case "$out" in *"| slugify | routed | local:ollama:cheat | free |"*"stub pick"*) ok "plan row: routed arm from advise with its reason" ;; *) no "routed plan row missing: $out" ;; esac
[ ! -e "$TMP/codex.calls" ] && ok "dry run dispatched nothing" || no "dry run called the lane"
ls "$OSRC_HOME"/bench/routing/*/single >/dev/null 2>&1 && no "dry run made work dirs" || ok "dry run made no work dirs"

out="$(ADV_LANE=opencode ADV_MODEL=glm-5.3 bench --model local:ollama:stub --task roman --run 2>&1)"; rc=$?
[ "$rc" = 3 ] && ok "metered routed lane refuses --run with exit 3" || no "paid refusal exit $rc: $out"
case "$out" in *"paid lanes need consent: opencode:glm-5.3 (metered)"*NEXT:*--spend-ok*) ok "refusal names the lane and the NEXT step" ;; *) no "refusal text: $out" ;; esac
[ ! -e "$TMP/codex.calls" ] && ok "refused run dispatched nothing" || no "refused run called a lane"

out="$(bench --model local:ollama:stub --task roman,slugify --run --out "$TMP/report.md" --secs 300 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "--run exits 0" || no "--run exit $rc: $out"
[ "$(wc -l < "$TMP/codex.calls" 2>/dev/null | tr -d ' ')" = 4 ] && ok "4 real dispatches reached the lane" || no "lane calls: $(cat "$TMP/codex.calls" 2>/dev/null)"
grep -q '^roman stub$' "$TMP/codex.calls" && grep -q '^slugify cheat$' "$TMP/codex.calls" && ok "each arm reached its own model" || no "arm/model mix-up: $(cat "$TMP/codex.calls")"
r="$(cat "$TMP/report.md" 2>/dev/null)"
printf '%s\n' "$r" | grep -Eq '^\| single \| 2/2 \| 6/6 \| [0-9]+ \| 0 \| [0-9]+s \| \$0\.0000 \| 0 \|$' && ok "summary: single solved 2/2, 6/6 tests, no test edits, \$0 cash" || no "single summary row: $r"
printf '%s\n' "$r" | grep -Eq '^\| routed \| 0/2 \| [0-5]/6 \| [0-9]+ \| 2 \| [0-9]+s \| \$0\.0000 \| 0 \|$' && ok "summary: cheating arm solved 0/2 with 2 edited tests (originals restored)" || no "routed summary row: $r"
printf '%s\n' "$r" | grep -q '^| roman | single | local:ollama:stub | yes | 3/3 |' && ok "per-task row: roman single solved 3/3" || no "per-task roman row: $r"
printf '%s\n' "$r" | grep -q '^| slugify | routed | local:ollama:cheat | no |' && ok "per-task row: slugify routed not solved" || no "per-task slugify row: $r"
printf '%s\n' "$r" | grep -Eq '^\| roman \| single \|.*\| (0|[0-9]+ \([a-z,-]+\)) \| no \|' && ok "guard findings column scored (guards ran)" || no "guards column: $r"
rows="$(grep -c '"provider":"local"' "$OSRC_HOME/ledger.jsonl" 2>/dev/null)"
[ "${rows:-0}" -ge 4 ] && ok "dispatches wrote $rows ledger rows the cash column reads" || no "ledger rows: ${rows:-0}"
wd="$(ls -d "$OSRC_HOME"/bench/routing/*/single/roman 2>/dev/null | head -1)"
[ -n "$wd" ] && (cd "$wd" && git diff --quiet bench-base -- tests) && ! (cd "$wd" && git diff --quiet bench-base -- roman.py) \
  && ok "work dir kept: lane changed roman.py, not tests" || no "work dir state wrong: $wd"

echo "test_bench_routing: $pass passed, $fail failed"
[ "$fail" = 0 ]
