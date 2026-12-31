#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_job_rc_guard_leak.sh — a supervised job's exit code must be the delegate's, and a devin
# non-interactive reject must read as permission-blocked, not failed or done?.
#
# The recorded failure (fixtures/devin-rc7): two devin bg jobs ended status=failed, exit=7,
# reason=exit-nonzero:rc=7. Devin itself exited 0 in both. The 7 came from the blind-turn guard,
# which ran at the end of the job's OWN child process (run_job re-enters the script as `<verb> ...`)
# and returned 7 because unrelated fleet state needed attention. One job had a complete review as
# its deliverable; the other had landed its edits and then been refused a verification command.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"; export SRC
FIX="$HERE/fixtures/devin-rc7"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }

FIXTURE="$(mktemp -d "${TMPDIR%/}/test-rc-guard.XXXXXX")"
trap 'rm -rf "$FIXTURE"' EXIT
export OSRC_HOME="$FIXTURE/home"
mkdir -p "$OSRC_HOME"
# Job-child env must not leak into this harness: run_job exports OSRC_JOB_DIR/OSRC_STREAM (and
# OUTSOURCERER_PROVIDER) into the child it supervises, so a suite run INSIDE a job would otherwise
# leave the "is this a job child" calls below ambiguous, write captures into a foreign job dir, and
# feed the provider-env lane fallback.
unset OSRC_JOB_DIR OSRC_STREAM OUTSOURCERER_PROVIDER

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

set --; . "$SRC" >/dev/null 2>&1
# Re-arm AFTER sourcing: the engine installs its own EXIT trap, which replaces this one --
# without it the whole fixture (decoded reject line + job logs) leaks onto disk after the run.
trap 'rm -rf "$FIXTURE"' EXIT

# The recorded devin warning lives here only rot13'd -- no repo file may carry the literal (a
# delegate reading fixtures or sources must not look like devin stopping; see fixtures/devin-rc7/
# README.md). Decode it, then prove the assembled needle IS the recorded line: filling the fixture
# from _noninteractive_reject_needle itself would let a wrong needle fill in its own fixture.
recorded="$(printf '%s' 'jneavat: erwrpgrq n gbby pnyy gung erdhverf pbasvezngvba. Ehaavat va aba-vagrenpgvir zbqr' | tr 'A-Za-z' 'N-ZA-Mn-za-m')"
[ "$(_noninteractive_reject_needle)" = "$recorded" ] \
  || { echo "FAIL: needle drifted from the recorded warning: '$(_noninteractive_reject_needle)'"; exit 1; }
mkdir -p "$FIXTURE/fix"
cp "$FIX/readonly-review.delegate.txt" "$FIXTURE/fix/"
sed "s|@@DEVIN_REJECT@@|$recorded|" "$FIX/edit-reject.delegate.txt" > "$FIXTURE/fix/edit-reject.delegate.txt"
grep -qF "$recorded" "$FIXTURE/fix/edit-reject.delegate.txt" || { echo "FAIL: fixture placeholder not filled"; exit 1; }
FIX="$FIXTURE/fix"

# A fresh fleet snapshot with one delegate that needs attention, so the guard WILL refuse wherever
# it runs. This is the state the recorded jobs launched into.
export CLAUDE_CODE_SESSION_ID=guard-control
mkdir -p "$OSRC_HOME/owners/guard-control"
: > "$OSRC_HOME/owners/guard-control/other-job"
blocked='{"owner":"managed","job_id":"other-job","session_id":null,"state":"unresponsive?","state_label":"Maybe stuck","waiting_for":null,"display_name":"unrelated","cwd":"/repo"}'
( umask 077; jq -cn --argjson it "$blocked" '{schema_version:"1",generation:"g",captured_at:(now|todateiso8601),items:[$it]}' > "$OSRC_FLEET_SNAPSHOT" )

# The job's child, as run_job launches it: this script re-entered as `--osrc-job-child-internal
# run ...` -- the private argv sentinel is what exempts it from the blind-turn guard (env alone
# must not, see the inherited-OSRC_JOB_DIR case below). JOBCHILD=1 adds the sentinel. The dispatch
# is stubbed to replay a recorded delegate transcript and exit with devin's real code.
child() { # <transcript> <delegate-rc> [fd: 1=stdout (default), 2=stderr like devin's warning]
  OSRC_HEARTBEAT_DISABLED=1 OUTSOURCERER_DEPTH=0 bash -c '
    S="$1"; T="$2"; R="$3"; FD="$4"; JC="$5"; set --; . "$S" >/dev/null 2>&1
    route_delegate() { if [ "$FD" = 2 ]; then cat "$T" >&2; else cat "$T"; fi; return "$R"; }
    main ${JC:+"$JC"} run "x"
  ' _ "$SRC" "$1" "$2" "${3:-1}" "${JOBCHILD:+--osrc-job-child-internal}"
}
newjob() { # <name> [cwd] [lane]
  local jd="$OSRC_JOBS/$1"; mkdir -p -m 700 "$jd"
  jq -cn --arg id "$1" --arg cwd "${2:-}" --arg lane "${3:-dv}" '{id:$id,provider:"devin",verb:"run",model:"swe-2-high",lane:$lane} + (if $cwd=="" then {} else {cwd:$cwd} end)' > "$jd/meta.json"
  : > "$jd/.startmark"; : > "$jd/.fsmark"
  printf '%s' "$jd"
}

# --- control: outside a job, a delegating command still refuses to end blind (rc=7). This is the
# guard working as designed, and it proves the fixture state is enough to trigger it. ---
out="$(child "$FIX/readonly-review.delegate.txt" 0 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'blind-turn guard' <<<"$out" \
  && ok "control: an orchestrator-level run still gets the guard's rc=7" \
  || bad "control: expected rc=7 + guard notice outside a job (rc=$rc)"

# --- the env var ALONE must not exempt a run: run_job exports OSRC_JOB_DIR into the job child's
# environment, so a delegate that runs outsourcerer itself inherits it; if env were the signal,
# every nested call would run blind. Only the private argv sentinel exempts. ---
out="$(OSRC_JOB_DIR="$FIXTURE/inherited-job" OSRC_STREAM=1 child "$FIX/readonly-review.delegate.txt" 0 2>&1)"; rc=$?
[ "$rc" = 7 ] && grep -q 'blind-turn guard' <<<"$out" \
  && ok "an inherited OSRC_JOB_DIR without the sentinel still gets the guard's rc=7" \
  || bad "inherited OSRC_JOB_DIR disabled the guard (rc=$rc)"

# --- recorded job 1: read-only review, devin exit 0, complete deliverable, no OSRC::DONE ---
jd="$(newjob review)"
JOBCHILD=1 OSRC_JOB_DIR="$jd" OSRC_STREAM=1 OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c "$(declare -f child); child '$FIX/readonly-review.delegate.txt' 0" >/dev/null 2>&1
rc=$?
st="$(cat "$jd/status")"; rsn="$(cat "$jd/reason" 2>/dev/null)"
[ "$st" = "done?" ] && [ "$rc" = 2 ] \
  && ok "review job: status done? (exit 2), not failed/rc=7" \
  || bad "review job: status=$st rc=$rc reason=$rsn (expected done? / 2)"
case "$rsn" in exit-nonzero:rc=7) bad "review job: guard rc leaked into reason ($rsn)" ;; *) ok "review job: no exit-nonzero:rc=7 reason" ;; esac
grep -q 'blind-turn guard' "$jd/out.log" \
  && bad "review job: the guard notice ran inside the job child" \
  || ok "review job: the guard does not run inside the job child"
cp "$jd/out.log" "$jd/last.txt"
[ "$(_classify_job review)" = "$(printf 'REUSE-OUTPUT\tcompleted-unverified')" ] \
  && ok "review job: classify agrees (REUSE-OUTPUT completed-unverified)" \
  || bad "review job: classify said '$(_classify_job review)'"

# --- a request too long for the model says so, or a retry repeats it on the same model ---
jd="$(newjob toolong)"; printf '{"verb":"edit"}\n' > "$jd/meta.json"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c 'echo working; echo "API error 400: context_length_exceeded"; exit 1' >/dev/null 2>&1
r="$(cat "$jd/reason")"
[ "$r" = "exit-nonzero:rc=1 context_length_exceeded" ] && _task_fixed_input "$r" && ok "too-long request keeps its cause" || bad "too-long request reason: $r"
jd="$(newjob plainfail)"; printf '{"verb":"edit"}\n' > "$jd/meta.json"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c 'echo "context_length_exceeded is handled in api.py"; echo a; echo b; echo "tests failed"; exit 1' >/dev/null 2>&1
[ "$(cat "$jd/reason")" = "exit-nonzero:rc=1" ] && ok "a job that only mentions the error is not blamed on it" || bad "plain failure reason: $(cat "$jd/reason")"

# --- a reviewer that only announced itself returned nothing; a quiet edit may still have worked ---
for v in explore edit; do
  jd="$(newjob "quiet-$v")"; printf '{"verb":"%s"}\n' "$v" > "$jd/meta.json"
  OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c 'printf "%s\n" ">>> [route] x" "    tier=frontier, x" "[outsourcerer] MCP servers: none" "OSRC::PROGRESS#1 Reading the brief" "[keycard] withheld X"' >/dev/null 2>&1
  cp "$jd/out.log" "$jd/last.txt"; echo "$v $(cat "$jd/status") $(cat "$jd/reason") $(_classify_job "quiet-$v" | cut -f1)"
done > "$FIXTURE/quiet"
grep -q '^explore failed empty-output REAL-FAIL$' "$FIXTURE/quiet" && ok "read-only job with no reply: failed, empty-output" || bad "read-only job with no reply: $(cat "$FIXTURE/quiet")"
grep -q '^edit done? exited-0-without-OSRC-DONE' "$FIXTURE/quiet" && ok "quiet edit stays done?" || bad "quiet edit: $(cat "$FIXTURE/quiet")"

# --- recorded job 2: edit landed, then devin refused the verification exec and exited 0. The
# warning is replayed on STDERR, where devin writes it, to prove it reaches out.log. ---
W="$FIXTURE/work"; mkdir -p "$W"
jd="$(newjob edit "$W")"
JOBCHILD=1 OSRC_JOB_DIR="$jd" OSRC_STREAM=1 OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c "$(declare -f child); date > '$W/parser.ts'; child '$FIX/edit-reject.delegate.txt' 0 2" >/dev/null 2>&1
rc=$?
st="$(cat "$jd/status")"; rsn="$(cat "$jd/reason" 2>/dev/null)"
[ "$st" = "permission-blocked" ] && [ "$rc" = 3 ] && [ "$(cat "$jd/exit")" = 3 ] \
  && ok "edit job: devin non-interactive reject is permission-blocked (exit 3)" \
  || bad "edit job: status=$st rc=$rc exit=$(cat "$jd/exit") (expected permission-blocked / 3)"
[ "$rsn" = "permission-blocked:noninteractive-reject" ] \
  && ok "edit job: reason names the non-interactive reject" \
  || bad "edit job: reason=$rsn"
cp "$jd/out.log" "$jd/last.txt"
# Label only: whether the write or the transcript is seen first depends on mtime granularity.
[ "$(_classify_job edit | cut -f1)" = "REUSE-OUTPUT" ] \
  && ok "edit job: classify keeps the landed work (REUSE-OUTPUT)" \
  || bad "edit job: classify said '$(_classify_job edit)'"

# --- the reject is judged on the log TAIL, and a signed-off DONE wins ---
jd="$(newjob mid)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c "cat '$FIX/edit-reject.delegate.txt'; for i in \$(seq 1 40); do echo \"later work \$i\"; done" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "done?" ] \
  && ok "a reject line pushed out of the tail does not flip the verdict" \
  || bad "mid-log reject line changed status to $(cat "$jd/status")"
jd="$(newjob signed)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c "cat '$FIX/edit-reject.delegate.txt'; echo 'OSRC::DONE finished after running checks another way'" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "done" ] \
  && ok "a delegate that ends on OSRC::DONE after the reject stays done" \
  || bad "OSRC::DONE after reject gave status $(cat "$jd/status")"
jd="$(newjob otherlane "" cc)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "done?" ] \
  && ok "another lane quoting devin's warning is not mapped to permission-blocked" \
  || bad "non-devin lane quoting the warning gave status $(cat "$jd/status")"
jd="$(newjob optout)"
OSRC_NO_PRINTMODE_ABORT=1 OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "done?" ] \
  && ok "OSRC_NO_PRINTMODE_ABORT=1 also opts out of the post-exit reject mapping" \
  || bad "opt-out ignored: status $(cat "$jd/status")"

# --- lane detection degrades, not disappears: a provider-only meta.json (older shape, or written
# without the lane key) and no meta.json at all (jq absent when the child would have written it)
# still map via the provider env run_job exports ---
jd="$OSRC_JOBS/provonly"; mkdir -p -m 700 "$jd"
jq -cn '{id:"provonly",provider:"devin",verb:"run",model:"swe-2-high"}' > "$jd/meta.json"
: > "$jd/.startmark"; : > "$jd/.fsmark"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "provider-only meta.json still maps the reject" \
  || bad "provider-only meta gave status $(cat "$jd/status")"
jd="$OSRC_JOBS/nometa"; mkdir -p -m 700 "$jd"
: > "$jd/.startmark"; : > "$jd/.fsmark"
OUTSOURCERER_PROVIDER=devin OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "missing meta.json: the provider env still maps the reject" \
  || bad "missing meta.json gave status $(cat "$jd/status")"
jd="$OSRC_JOBS/nometacc"; mkdir -p -m 700 "$jd"
: > "$jd/.startmark"; : > "$jd/.fsmark"
OUTSOURCERER_PROVIDER=cc OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "done?" ] \
  && ok "missing meta.json + a non-devin provider does not map" \
  || bad "non-devin provider env mapped the reject: $(cat "$jd/status")"

# --- the observed reject is an exit-0 stop; a nonzero devin exit keeps its real code (and the
# exit-nonzero reason), not a rewritten 3 ---
jd="$(newjob nonzero)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- bash -c "cat '$FIX/edit-reject.delegate.txt'; exit 5" >/dev/null 2>&1
rc=$?
st="$(cat "$jd/status")"; xr="$(cat "$jd/exit")"
[ "$st" = "failed" ] && [ "$xr" = "5" ] && [ "$rc" = 5 ] \
  && ok "nonzero devin exit with reject in tail keeps exit-nonzero, not permission-blocked" \
  || bad "nonzero+reject gave status=$st exit=$xr rc=$rc"

# --- hostile renderings of the same warning must still map:
# a colorized `warning:` span inserts ANSI bytes INSIDE the needle, which a
# contiguous -F match would miss; an inherited provider env carrying case or
# whitespace variants must not break the exact lane compare; a non-numeric
# OSRC_PRINTMODE_TAIL must not make tail itself fail. ---
esc="$(printf '\033')"
printf 'work\n%s[33mwarning:%s[0m%s\n' "$esc" "$esc" "${recorded#warning:}" > "$FIX/ansi-reject.delegate.txt"
jd="$(newjob ansi)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/ansi-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "a colorized 'warning:' span (ANSI inside the needle) still maps" \
  || bad "ANSI-split needle gave status $(cat "$jd/status")"
jd="$OSRC_JOBS/lanevar"; mkdir -p -m 700 "$jd"
: > "$jd/.startmark"; : > "$jd/.fsmark"
OUTSOURCERER_PROVIDER='Devin ' OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "an unnormalized provider env ('Devin ') still maps the reject" \
  || bad "unnormalized provider env gave status $(cat "$jd/status")"
jd="$(newjob badtail)"
OSRC_PRINTMODE_TAIL=abc OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/edit-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "a non-numeric OSRC_PRINTMODE_TAIL falls back to the default tail" \
  || bad "hostile OSRC_PRINTMODE_TAIL gave status $(cat "$jd/status")"

# --- the tail scan itself must not flip on SIGPIPE: the needle on the FIRST line of a tail
# larger than the pipe buffer makes grep -q exit early, which SIGPIPEs tail/sed and pipefail
# reports a miss. Fixture: the recorded warning line, then 24 x 20KB padding lines (~480KB tail).
{
  printf '%s\n' "$recorded"
  i=0; while [ "$i" -lt 24 ]; do printf 'x%.0s' $(seq 1 20000); printf '\n'; i=$((i+1)); done
} > "$FIX/bigtail-reject.delegate.txt"
jd="$(newjob bigtail)"
OSRC_POLL=1 _supervise "$jd" 30 60 120 -- cat "$FIX/bigtail-reject.delegate.txt" >/dev/null 2>&1
[ "$(cat "$jd/status")" = "permission-blocked" ] \
  && ok "the reject on line 1 of a >128KB tail still maps (no producer-SIGPIPE miss)" \
  || bad ">128KB tail gave status $(cat "$jd/status")"

# --- _classify_job's post-hoc print-mode check is the same shape: a print-mode needle on line 1
# of a >128KB out.log tail must still read as wedge:print-mode-hang, not the generic wedge. ---
jd="$OSRC_JOBS/cls-tail"; mkdir -p -m 700 "$jd"
jq -cn '{id:"cls-tail",provider:"devin",verb:"run",model:"swe-2-high",lane:"dv"}' > "$jd/meta.json"
: > "$jd/.startmark"; : > "$jd/.fsmark"
echo permission-blocked > "$jd/status"; echo 3 > "$jd/exit"
# last.txt stays empty: a non-empty one would trip the earlier false-stall:deliverable branch
# before classify ever reaches the permission-blocked tail scan under test.
{
  _printmode_needle
  i=0; while [ "$i" -lt 24 ]; do printf 'x%.0s' $(seq 1 20000); printf '\n'; i=$((i+1)); done
} > "$jd/out.log"
[ "$(_classify_job cls-tail)" = "$(printf 'RETRY-DIFFERENT-LANE\twedge:print-mode-hang')" ] \
  && ok "classify: print-mode needle on line 1 of a >128KB tail still maps" \
  || bad "classify: >128KB tail said '$(_classify_job cls-tail)'"

# --- the needle is assembled, never verbatim in the script (reading the script must not trip it) ---
grep -aqF "$(_noninteractive_reject_needle)" "$SRC" \
  && bad "the non-interactive reject needle is verbatim in outsourcerer.sh" \
  || ok "the non-interactive reject needle is absent from outsourcerer.sh"

# --- the sentinel must reach the child: run_job is the only place the real child argv is built,
# and the JOBCHILD-injected cases above would keep passing even if run_job stopped sending it ---
grep -aqF '"$SCRIPT_PATH" --osrc-job-child-internal' "$SRC" \
  && ok "run_job launches the child with the --osrc-job-child-internal sentinel" \
  || bad "run_job child argv lost the job-child sentinel"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
