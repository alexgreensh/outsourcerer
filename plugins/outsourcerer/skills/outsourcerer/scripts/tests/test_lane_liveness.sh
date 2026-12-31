#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_fake_clis.sh" || { echo "FAIL: fake CLI library" >&2; exit 1; }
osrc_fake_clis || { echo "FAIL: fake CLIs" >&2; exit 1; }
export HOME="$OSRC_TEST_ROOT/h"   # the sandbox home, never the real one
# test_lane_liveness.sh: "installed" must never be reported as "will answer".
#
# A lane stays installed and signed in while its plan window is used up, its token has expired, or its
# backend has stopped answering. The real `doctor` runs here against fake codex, claude, devin and agy
# CLIs that answer, hang, or refuse, and the checks read its report and the requests it sent:
#   1. A lane that does not answer is reported as NOT ANSWERING, never READY, with the reason, and the
#      probe is bounded, so a dead lane cannot hang doctor.
#   2. OSRC_DOCTOR_PING_TIMEOUT is a bare number of seconds. OSRC_DOCTOR_PROBE_TIMEOUT belongs to agy's
#      own --print-timeout flag and has an 's' suffix. Each must reach only its own user.
set -uo pipefail

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
devin_catalog glm-5-2 Free

# doctor_case <name> <shell code for codex, claude and devin> [ping]: one doctor run with its own state,
# report and call log. agy always answers.
doctor_case() {
  local name="$1" d="$OSRC_TEST_ROOT/case-$1" c t0
  mkdir -p "$d/bin" "$d/home" "$d/reply"
  cp "$OSRC_TEST_ROOT"/bin/* "$d/bin/"; cp -R "$HOME" "$d/h"; cp "$OSRC_TEST_ROOT/devin-catalog.json" "$d/"
  (
    export OSRC_TEST_ROOT="$d" PATH="$d/bin:$PATH" HOME="$d/h" OSRC_HOME="$d/home" FAKE_CALLS="$d/calls"; : > "$FAKE_CALLS"
    for c in codex claude devin; do reply "$c" "$2"; done
    reply agy 'echo ok'; reply curl 'exit 0'
    export OSRC_DOCTOR_PING="${3-1}" OSRC_DOCTOR_PING_TIMEOUT=3 OSRC_DEVIN_PROBE_SECS=3 OSRC_DOCTOR_PROBE_TIMEOUT=25s
    t0=$SECONDS; engine doctor > "$d/report"; echo $((SECONDS - t0)) > "$d/secs"
  )
}
# The cases share nothing, so they run side by side. The hanging CLI starts a grandchild: killing only
# the direct child would leave that one holding the output, and doctor waiting for it.
doctor_case answers 'echo PONG' &
doctor_case hangs 'sh -c "sleep 120; echo late"; echo PONG' &
doctor_case auth 'echo "HTTP 401 Unauthorized"; exit 1' &
doctor_case limit 'echo "429: usage limit reached"; exit 1' &
doctor_case mumbles 'echo "welcome"' &
doctor_case crashes 'echo PONG; exit 9' &
doctor_case paidout 'echo "Your weekly usage quota has been exhausted"; exit 1' &
doctor_case noping 'echo PONG' 0 &
wait
says() { grep -qE -- "$2" "$OSRC_TEST_ROOT/case-$1/report"; }
line() { grep -E -- "$2" "$OSRC_TEST_ROOT/case-$1/report" | head -2 | cut -c1-200; }

for lane in 'codex-native luna' 'claude-native haiku'; do
  says answers "$lane: READY" && ok "$lane: a lane that answers is READY" || bad "$lane answers: $(line answers "$lane")"
  for c in hangs auth limit mumbles crashes; do
    says "$c" "$lane: INSTALLED BUT NOT ANSWERING" && ! says "$c" "$lane: READY" \
      && ok "$lane: $c is NOT ANSWERING, never READY" || bad "$lane $c: $(line "$c" "$lane")"
  done
  says auth "$lane: .*auth rejected" && ok "$lane: a 401 is named as a sign-in problem" || bad "$lane auth: $(line auth "$lane")"
  says limit "$lane: .*plan window exhausted" && ok "$lane: a 429 is named as a plan limit" || bad "$lane limit: $(line limit "$lane")"
  says hangs "$lane: .*rc=124" && ok "$lane: the hang was cut off by the time limit" || bad "$lane hang: $(line hangs "$lane")"
  says noping "${lane% *} .*NOT probed for liveness" && ! says noping "$lane: " \
    && ok "$lane: without a probe the report says so" || bad "$lane unprobed: $(line noping "${lane% *}")"
done
el="$(cat "$OSRC_TEST_ROOT/case-hangs/secs")"
[ "$el" -lt 90 ] && ok "the probes are bounded: doctor came back in ${el}s with three CLIs that hang for 120s" || bad "doctor took ${el}s"

# --- Devin: its free model and its paid quota are separate verdicts ---
says answers 'Devin free model: UP' && ok "Devin: an answered probe is UP" || bad "Devin answers: $(line answers 'Devin free model')"
says hangs 'Devin free model: GENUINELY DOWN' && ! says hangs 'Devin free model: UP' && ok "Devin: a probe that times out is GENUINELY DOWN" || bad "Devin hangs: $(line hangs 'Devin free model')"
says crashes 'Devin free model: UNCONFIRMED' && ok "Devin: another failure is UNCONFIRMED, not down" || bad "Devin crashes: $(line crashes 'Devin free model')"
says paidout 'Devin paid tier: EXHAUSTED; Free models: glm-5-2' && ! says paidout 'GENUINELY DOWN' \
  && ok "Devin: a used-up paid tier does not mark the free tier down" || bad "Devin paid out: $(line paidout 'Devin (free model|paid)')"

# --- the requests themselves ---
req() { FAKE_CALLS="$OSRC_TEST_ROOT/case-answers/calls" calls "$@"; }
[ "$(req devin | tail -1)" = PONG ] && ok "the devin lane is probed with a real request" || bad "devin probe: $(req devin | tr '\n' ' ')"
[ "$(req devin | arg_after --permission-mode)" = auto ] && ok "the devin probe uses a permission mode devin accepts" || bad "devin probe mode: $(req devin | tr '\n' ' ')"
[ "$(req codex | arg_after --sandbox)" = read-only ] && ok "the codex probe is read-only" || bad "codex probe: $(req codex | tr '\n' ' ')"
# agy is asked twice: the ping, then the liveness probe, which carries the suffixed value.
grep -qx 25s <<<"$(req agy 1; req agy 2)" && ok "OSRC_DOCTOR_PROBE_TIMEOUT reaches agy with its suffix" || bad "agy probe: $(req agy 2 | tr '\n' ' ')"

# --- the launch line of a background job names the lane and model that really run ---
# The default provider is devin, and -m terra belongs to Codex.
: > "$FAKE_CALLS"; reply codex 'echo ok'
out="$(engine bg run -m terra "say hi")"
i=0; ran=""   # wait for the whole call: its arguments arrive line by line
while [ "$i" -lt 180 ]; do ran="$(calls codex | arg_after -m)"; [ -z "$ran" ] || break; sleep 0.5; i=$((i+1)); done
banner="$(grep -oE 'launched on lane [^ ,]+, model [^ ]+' <<<"$out")"
[ -n "$ran" ] && [ "$banner" = "launched on lane cxnative, model $ran" ] \
  && ok "the launch line names the lane and model that ran ($ran)" || bad "launch line '$banner', codex ran '$ran'; $(engine status 2>&1 | head -4 | tr '\n' ' ')"
grep -q 'provider=devin' <<<"$out" && bad "the launch line claims the default provider" || ok "the launch line does not claim the default provider"
[ -z "$(calls devin)" ] && ok "devin was not started" || bad "devin was started: $(calls devin | tr '\n' ' ')"
id="$(sed -n 's/.*job \([^ ]*\) launched on lane.*/\1/p' <<<"$out")"
i=0; while [ "$i" -lt 60 ] && case "$(cat "$OSRC_HOME/jobs/$id/status" 2>/dev/null)" in running|queued|'') true ;; *) false ;; esac; do sleep 0.5; i=$((i+1)); done

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
