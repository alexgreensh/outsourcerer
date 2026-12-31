#!/usr/bin/env bash
# sealed-run-requires: nested-sandbox
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_conformance_shards.sh: the gate's suite list. Shards cover every suite once and take a similar
# time; a listed suite with no file fails the gate; a suite listed twice fails the gate.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib_shards.sh" || { echo "FAIL: cannot load lib_shards.sh"; exit 1; }
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
W="$OSRC_TEST_ROOT/w"; mkdir -p "$W"

# The real list: the assignments at the top of conformance.sh, run as they are.
eval "$(sed -n '/^_ALL_SUITES="test_/,/^_ALL_SUITES="$_ALL_SUITES $_PYTHON_SUITES"/p' "$HERE/conformance.sh")"
set -- $_ALL_SUITES
[ "$#" -gt 300 ] && ok "read $# suites from conformance.sh" || bad "read only $# suites from conformance.sh"
gone=""; for t in "$@"; do [ -f "$HERE/$t.sh" ] || [ -f "$HERE/$t.py" ] || gone="$gone $t"; done
[ -z "$gone" ] && ok "every suite in the real list has a file" || bad "listed with no file:$gone"
unlisted=""; for t in "$HERE"/test_*.sh "$HERE"/test_*.py; do t="${t##*/}"; t="${t%.*}"
  case " $_ALL_SUITES " in *" $t "*) ;; *) unlisted="$unlisted $t" ;; esac; done
[ -z "$unlisted" ] && ok "every suite file is in the real list" || bad "files never run by the gate:$unlisted"

secs() {   # <suite...> -> their listed seconds, added up
  printf '%s\n' "$@" | awk -v table="$(echo $_SUITE_SECONDS)" 'BEGIN { m = split(table, r, " "); for (k = 1; k <= m; k++) { split(r[k], p, ":"); w[p[1]] = p[2] } } { t += w[$0] } END { print t + 0 }'
}
: > "$W/dealt"; lo=""; hi=0
for i in 1 2 3 4; do
  part="$(_shard_suites "$i" 4 "$@")"
  printf '%s\n' $part >> "$W/dealt"
  t="$(secs $part)"; [ "$t" -gt "$hi" ] && hi="$t"
  if [ -z "$lo" ] || [ "$t" -lt "$lo" ]; then lo="$t"; fi
done
printf '%s\n' "$@" | sort > "$W/want"; sort "$W/dealt" > "$W/got"
cmp -s "$W/want" "$W/got" && ok "four shards run every suite exactly once" || bad "shards differ from the list: $(diff "$W/want" "$W/got" | head -5 | tr '\n' ' ')"
[ $(( (hi - lo) * 10 )) -le "$hi" ] && ok "the slowest shard is within 10% of the quickest (${lo}s to ${hi}s listed)" || bad "shards are uneven: ${lo}s to ${hi}s"
[ "$(_shard_suites 1 1 "$@" | wc -w)" -eq "$#" ] && ok "one shard holds the whole list" || bad "shard 1/1 lost suites"
stale=""
for r in $_SUITE_SECONDS; do case " $_ALL_SUITES " in *" ${r%%:*} "*) ;; *) stale="$stale ${r%%:*}" ;; esac; done
[ -z "$stale" ] && ok "every suite with a listed time is registered" || bad "times listed for unknown suites:$stale"

# The real runner on a copy of the tests folder that has two suites, one of them without its file.
C="$W/scripts/tests"; mkdir -p "$C"
cp "$HERE/conformance.sh" "$HERE"/lib_*.sh "$C/"
ln -s "$HERE/../outsourcerer.sh" "$W/scripts/outsourcerer.sh"; ln -s "$HERE/../lib" "$W/scripts/lib"
printf '#!/usr/bin/env bash\nexit 0\n' > "$C/test_no_subst_ppid.sh"
gate() {   # <log> <jobs>
  env -u OSRC_TEST_BASH -u OSRC_CONFORMANCE_SHARD OSRC_CONFORMANCE_LIVE=0 OSRC_CONFORMANCE_JOBS="$2" \
    OSRC_SUITE_TIMEOUT=60 OSRC_CONFORMANCE_SUITES="test_no_subst_ppid test_spend_attack" bash "$C/conformance.sh" > "$1" 2>&1
}
for j in 1 2; do
  gate "$W/gone$j.log" "$j"; rc=$?
  [ "$rc" -ne 0 ] && grep -q '^FAIL: unit suite test_spend_attack is registered but its file is missing' "$W/gone$j.log" \
    && grep -q '^PASS: unit suite test_no_subst_ppid green' "$W/gone$j.log" \
    && ok "jobs=$j: a selected suite with no file fails the gate" || bad "jobs=$j: rc=$rc $(grep 'test_spend_attack' "$W/gone$j.log" | cut -c1-200 | head -3)"
done
grep '^FAIL: registered suite(s) with no file:' "$W/gone1.log" > "$W/gone.line"
grep -q ' test_hub_mc2 ' "$W/gone.line" && ok "suites outside the selection are checked for a file too" || bad "no static check for missing files"
grep -q '^TIME: test_no_subst_ppid [0-9][0-9]*s$' "$W/gone2.log" && ok "the gate prints each suite's time" || bad "no TIME line"

grep -q '^PASS: no suite is registered twice' "$W/gone1.log" && ok "the real list has no duplicates" || bad "duplicates: $(grep 'more than once' "$W/gone1.log")"
sed 's/^_PYTHON_SUITES="/_ALL_SUITES="$_ALL_SUITES test_no_subst_ppid"\
&/' "$HERE/conformance.sh" > "$C/conformance.sh"
gate "$W/twice.log" 1
grep -q '^FAIL: suite(s) registered more than once: test_no_subst_ppid$' "$W/twice.log" && ok "a suite listed twice fails the gate" || bad "a duplicate went unnoticed"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
