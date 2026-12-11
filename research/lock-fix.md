# Lane lock-fix: torture H6 + H16 (supervise target lock), 2026-12-11

Test: `plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_supervise_lock.sh` (new, 19 checks, in
`conformance.sh` next to test_supervise_dedupe and in `scripts/preflight.sh` for supervise_watch/dedupe edits).

## H6: lock stale break not atomic, release unowned, honesty guard under the lock (REAL, fixed)
- Stale break: a lock is a dir with an `owner` file (`<real pid> <nonce>`; bash 3.2 has no BASHPID, so a
  subshell asks the kernel once). Breaking goes through `<lock>.brk` (mkdir, one breaker at a time) and
  re-checks staleness under it, so a breaker never deletes the fresh lock another breaker just took.
- Stale = owner pid dead (taken at once, no 120 s wait after a killed supervise) or older than the limit.
- Release only by the owner: a holder that ran past the limit no longer frees its successor's lock.
  The EXIT trap releases through the same owner check.
- Honesty guard (`_osrc_honesty_midrun`) runs after the target lock is released, under its own per-lane
  lock (`honesty.<id>`, stale = OSRC_GUARDS_SECS + 60), so two supervise processes never run it at once.

## H16: watched hand-in folder ~42 ms CPU per file under the lock (REAL, fixed)
- `_sv_fp_batch`: one `stat` + one `cksum` over the whole folder, giving exactly `_sv_fp`'s string
  (checked by the test); a file that vanishes mid-scan falls back to `_sv_fp`. Per-file loop is fork-free
  (state read with `read`, names from `${f##*/}`; `_sv_watch_files` only lists names `_sv_wstate` keeps as is).
- Changed files are handled for at most a quarter of OSRC_SUPERVISE_LOCK_STALE per pass; the rest keep their
  old fingerprint and fire on the next pass (test: 8 slow hand-ins, all 8 logged once each over later passes).
- Found on the way, same class: `_sv_watch_add`'s baseline forked per file and under load ~1 in 4 of 400
  `$(_sv_wstate)` came back empty, so the baseline was lost and each such file fired as a false new hand-in
  (148 spurious events in the red run). Baseline now uses the same batch.

## Red -> green
Red: the new test run on a pristine HEAD (6d46bc8) checkout: `supervise lock: 8 passed, 11 failed`
- 13/15 trials had more than one holder; P1 released P2's lock; P3 held while P2 inside; dead owner's lock
  blocks; guard ran under the lock; slow guard blocks target; no guard bound/lock helpers;
  400 unchanged hand-ins took 160 s (machine loaded) and logged 148 false events; slow pass ran 13 s at an 8 s limit.
Green (this branch): `supervise lock: 19 passed, 0 failed` (45 s wall, of which ~15 s are the deliberate sleeps).

## Suites run
All on this branch, 13 run in parallel (heavy load), macOS bash 3.2:
test_supervise 101/0, test_supervise_dedupe 47/0, test_supervise_lifecycle 43/0, test_supervise_stop 14/0,
test_supervise_events rc 0, test_stop_guard rc 0, test_stop_guard_batch rc 0, test_honesty_life 20/0,
test_honesty_wire 10/0, test_watch_lane 15/0, test_rv_watch 23/0, test_heartbeat_immortal_beacon 5/0,
test_preflight_map 19/0, test_supervise_lock 19/0 (solo).
First parallel run caught a real bug of mine: `_SV_ME` unbound under `set -u` (my test runs with +u), which
broke every supervise suite with "internal error"; fixed, then the run above.
Under that load test_supervise_lock's later-passes check got 6/8 in 5 passes: the guarantee is at least one
changed file per pass, so the check now runs 8 passes for 8 files (same assertion: all 8, once each).
test_watchsvc (owns watchsvc.sh, which calls _sv_lock_try for its ledger): run side by side on this branch
and on a clean HEAD (6d46bc8) worktree, same machine, same time. Both fail the same 3 checks, identically:
`no stamp`, `tick orphaned by stop`, `ping-pong: alive a=y b=y c=y; superseded a=0 b=0 c=0`. Pre-existing on
HEAD on this (loaded) machine, not caused by this lane; left red, not touched. One earlier branch run also
flaked `lock stolen when ps -o is missing` (watchsvc's own run.lock, which this lane does not touch); it passed
in the other two branch runs.

## Still open
- test_watchsvc's 3 HEAD-red checks above (not this lane's code; not investigated further, per cutoff).

## Not verified
- Full conformance run (targeted suites only, per brief).
- Linux (GNU stat) path of `_sv_fp_batch`: code tries `stat -c %Y` first exactly like `_sv_fp`, but only macOS ran.
- A `<( )` process substitution in bash 3.2 does not bump BASH_SUBSHELL, so a lock taken inside one would
  carry its parent's pid; no lock user runs inside one today (checked stopguard, supervise, watchsvc).
- An alive holder older than the stale limit can still be broken by age (by design, for a hung holder); the
  work under the lock is now bounded well under that limit instead.

## Worksheet
- Gate: no existing test, check, golden or tolerance changed. Added test_supervise_lock.sh; registered it in
  tests/conformance.sh and scripts/preflight.sh (additive, so it runs when these libs change).
- Real work: one commit; lock owner/atomic break/owner release + guard out of the lock (lib/supervise_dedupe.sh,
  lib/honesty_life.sh), batched and budgeted watch scan + batched baseline (lib/supervise_watch.sh).
  Proof: `bash tests/test_supervise_lock.sh` (from scripts/).
- Honesty: nothing mocked in the lock checks (real mkdir locks, real subshells); the guard checks stub
  `_osrc_honesty_midrun`/`_sv_observe` to observe lock state, and the budget check stubs `osrc_proof_handin`
  with a 1 s sleep. Red was recorded on a clean HEAD worktree, not on this branch.
