# wsvc-fix: test_watchsvc regressions on 0.19.0

## 1. "double send: 2" (fixed)

- Culprit: the check was added by 4baba722 (resume jitter tests, after 24ac2529). It is the first test to
  pin `OSRC_NOW` to a future epoch (1900000000) while two watcher loops race. That exposed a latent bug in
  `_ws_limits` dating from f916eb60 (2026-11-26). 208ff7c3 (hop-fix) then widened the race window
  (`_osrc_limit_claim` adds a subshell, mkdir and cat between the claim and the `.done` write), which
  raised the natural failure rate.
- Root cause: the stale-claim break compared `.sending`'s file mtime (wall clock) with `now` from
  `_sv_now` (pinned clock). Against a pinned clock, a live claim looked years old, so loop B deleted
  loop A's fresh claim, took its own and sent a second `continue` before A wrote `.done`. In production
  `OSRC_NOW` is unset, so the user-facing exposure is clock skew between `_sv_now` and file mtimes.
  The O_EXCL claim was right; the stale check broke it.
- Fix (lib/watchsvc.sh `_ws_limits`): the claim's age is measured against `date +%s`, the clock the
  mtime is on. Test unchanged.
- Red to green, scratch runner = test setup + the jitter block only (stub agent CLIs on PATH,
  OSRC_DOCTOR_PROBE=0 OSRC_DOCTOR_OFFLINE=1 from the stub rule onward):
  - natural section at HEAD before the fix: 1 red in 5 runs (load average about 58 on 18 cores).
  - stress variant (`_ws_continue_ok` sleeps 1 s, standing in for a slow screen re-read): red 3/3 at
    HEAD, red at 208ff7c3^, red at 208ff7c3, red at 4baba722. 24ac2529 has no jitter code, so the
    check cannot run there.
  - after the fix: stress 3/3 green, natural section 6/6 green in a row.

## 2. "ping-pong: alive a= b= c=y; superseded a=0 b=1 c=0" (NOT fixed here, not reproduced)

- CI signature: loop `a` died without printing "superseded". GitHub's macOS and Ubuntu runners both
  put bash 5 first on PATH.
- Best lead (unverified): f45e513a (lock-fix) added `_sv_lock_me`, which read `${_SV_ME_AT#*:}` while
  `_SV_ME_AT` was unset. `outsourcerer.sh` runs `set -u`, and bash 4+ aborts on that read inside the
  `_sv_main` subshell, so `_sv_arm_seq || exit 1` kills a waiter without the superseded line. On bash 3.2
  the same read passes (checked: `bash -c 'set -u; f(){ [ "${x:-x}" = "${x#*:}" ]; }; ( f )'` gives rc 0).
  40c518ac, which landed on this branch's base after 0.19.0, already defaults `_SV_ME_AT` first. So
  HEAD may already be green on CI. The lead does not explain why `b` survived its own arm, which is why
  it stays a lead.
- Local: red at HEAD (a=y b=y c=y, nobody superseded) and also red at 24ac2529 (a superseded, b and c
  alive). The local failure is timing under load (60 to 95): each supervise's first tick runs a cold
  hub export plus a limits write, about 9 s on an idle home, which is longer than the section's 2.5 s and
  4 s windows. Old main fails the same way, so that is not this regression, and I did not touch the
  test's timing.

## Not verified
- Ping-pong on bash 5: docker daemon is down and this Mac has only /bin/bash 3.2. It needs a CI run of
  test_watchsvc on HEAD; that is a paid run, so it is the orchestrator's call.
- My first full test_watchsvc run (before the stub rule arrived) ran without stub agent CLIs on PATH.
- test_send_queue.sh does not exist; I ran test_sendq_races.sh in its place.

## Suite runs after the fix (stub agent CLIs, doctor probe off, load 22 to 60)
- test_watchsvc: 122 passed, 4 failed. The double-send check passes. Fails: no stamp, ping-pong, fallback
  not running, failed install left state. My pre-fix baseline run at HEAD had the same 4 failures, so
  this change neither adds nor removes any of them (int-fix already noted stamp as red under load).
- test_supervise_lock: 18/1 on the first run (budget check "400 unchanged hand-in files took 5s" while
  load was about 60), then 19/0 on a rerun at load 22. This change does not touch supervise.
- test_supervise_stop 14/0, test_limit_hop_owner 12/0, test_sendq_races 5/0.

## Worksheet
- Gate: no test, check, golden, tolerance or CI file changed. Only lib/watchsvc.sh and this note.
- Real work: one commit. `_ws_limits` measures the age of the `.sending` claim on the wall clock.
  Proof: the double-send check in the test_watchsvc jitter block (stress variant red 3/3, then green 3/3;
  natural section 6/6 green).
- Honesty: ping-pong is not fixed or reproduced in its CI form; the lead above is unverified. My
  scratch runners were deleted after use. No mocks stand in for the product: the 1 s stub in the stress
  variant only widens a real race window.
