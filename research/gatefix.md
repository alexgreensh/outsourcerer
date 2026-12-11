# Lane gatefix (wave 2): three gate bugs from the review harvest

Base: 84e3c58. Paths below are under `plugins/outsourcerer/skills/outsourcerer/scripts/`.
The host ran at load average 410-450 for the whole session (macOS, `/bin/bash` 3.2). Every suite ran under `nice -n 10`.

## What changed

### 1. B32-N1: zero selected suites now fail the gate (fixed)
`tests/conformance.sh`: after the shard, INT-skip and `OSRC_CONFORMANCE_SUITES` filters, a set-but-empty
`_RUN_SUITES` prints `FAIL: zero unit suites selected (...)` and exits 1 before any suite runs. Unset or
empty `OSRC_CONFORMANCE_SUITES` with no shard still means "every suite". This applies to whitespace-only
filters, a named suite outside its shard, and a shard index past the end of the list (`n > #suites`).
New suite `tests/test_conformance_zero_suites.sh`, registered.

### 2. Devin probes now know the free-model rate limit (fixed, doctor and sibling probe)
- `_devin_probe_classify` returns a new `free-rate-limited` verdict when it sees Devin's
  `Reached free model rate limit` wording. That check runs before plan tier and paid tier, and a bare
  "rate limit" still reads as `down-error`.
- doctor: a new `free-rate-limited)` arm calls `_devin_doctor_rate_limited` (lib/devin-free.sh). It prints
  RATE-LIMITED with Devin's stated reset and wording. It parks dv for that window plus 60 s, keeps a
  longer existing mark, and labels the estimate when no reset parses. It writes no failover signal,
  because no job was refused. Before this, doctor printed "UNCONFIRMED (bounded probe rc=1, did not time out)".
- Sibling probe (`_devin_plan_quota_block`): the raw probe still reads a rate-limit refusal as
  `limit-refused`, and that used to CONFIRM the daily plan quota. **A 20-minute rate limit on the probe
  parked dv for 11h26m** (shown on the old HEAD below). The block now re-labels that verdict as `rate-limited`
  and hands off to `_devin_free_rate_limit_block` on the probe output. The lane parks for the rate limit's
  own window, the log says the plan bucket is NOT confirmed, and the failover signal names the rate limit.
  `_devin_free_rate_limit_block` takes an optional 4th arg so it stops claiming "No sibling swe model
  was probed" when one was.
- `_devin_free_rate_limit_mark` (keep-longer + mark) is extracted and shared by the dispatch block and the doctor.
- `_devin_free_own_quota` moves from the engine into lib/devin-free.sh.
  `tests/test_devin_free_guard.sh` now `sed`-extracts it from there: one path change, no assertion touched.
- outsourcerer.sh: +7 / -13 vs 84e3c58 (it shrinks).
- New suite `tests/test_devin_probe_ratelimit.sh`, registered.

### 3. NEW-1: wall-clock bounds under load (partly fixed)
- **plumbing P4 e2e (`tests/test_plumbing_lanes_plans.sh`)**: the wait no longer counts lines in a shared
  log. It waits for the worker's own handshake (`e2e.log.fin`, written after the nested call returns), so a
  slow run's late line can't land in the next case's truncated log. That was the harvest's inferred cause
  of the lone `mode=accept-edits` in the devin case. The ceiling is now a measured hang guard: 30 s + 4 × one
  timed `outsourcerer.sh --version`, so it stays ~31 s on an idle host. The assertions are unchanged. Result: it is **still red at load ~400** (the ceiling measured 150 s, and one worker's nested call alone took 112 s). What this change does fix: the cross-case log race, and it replaces a fixed number with a measured one. It does not make P4 green on this host today. A ceiling that would have passed here means nested calls must be sped up or bounded on the engine's own clock, not wall time.
- **test_agy_headless 3d/3e/3g: NOT fixed, change reverted.** I tried two measured bounds and both failed honestly:
  - An additive allowance (supervise round trip of an instant job) measured 2-4 s while the cases took 36-47 s.
  - A proportional factor (supervise a 3 s sleep job, scale N by cal/5) measured ≤5 s, a factor of 1-1.4,
    while 3d took 55 s. That is longer than its own 25 s hard timeout, so the extra time is spent in the
    kill and reap path, not in startup or polling.

  At load 430-450 the stretch is too bursty for a one-shot calibration to predict. I did not commit an
  unproven bound. Two real findings for the next owner:
  - 3g failed with `rc=0 reason=` (the job finished, no stall kill), not on time. Under load each poll
    is seconds apart, so the per-poll CPU delta of the trickle passes `OSRC_CPU_LIVENESS_MIN`. The
    threshold is per poll, not per second. That is a product question (rate-based CPU liveness), not a test bound.
  - 3a (CPU-active job, `OSRC_NOINIT_SECS=3`) is killed by no-init under this load too.

  A real fix probably needs the watchdog to log its own decision time (fire time minus child start, both
  on the watchdog's clock) and the tests to bound that instead of outer wall clock.
- `test_stall.sh` (:94, :145): not touched. The harvest lists it as "likely, not traced", and it is out of my time budget.
- `test_devin_plan_quota_probe.sh` "probe: took 9s, not bounded" (bound ≤8 s, `OSRC_LANE_PROBE_SECS=1`): the same
  NEW-1 class, seen in this session. It's in `_lane_free_probe`, which I did not change. Left red, reported here.

## Proof (commands run in `tests/`, `nice -n 10`, load 410-450)

| Command | Result |
|---|---|
| `bash test_conformance_zero_suites.sh` (with fix) | 6 passed, 0 failed (36 s) |
| same, `conformance.sh` reverted to 84e3c58 (`git diff > patch; git checkout; run; git apply`) | 2 passed, 4 failed: all 4 zero-suite cases had no `zero unit suites` FAIL and ran on |
| `OSRC_CONFORMANCE_SUITES="  " bash conformance.sh` | `FAIL: zero unit suites selected (...)`, rc=1, in 1 s |
| `bash test_devin_probe_ratelimit.sh` (with fix) | 24 passed, 0 failed |
| same test on a `git archive 84e3c58` copy | 10 passed, 14 failed. Includes `sibling rate-limited: dv down for 41218s`, `reason: plan quota exhausted`, `still CONFIRMED the plan quota`, `classifier: rate-limit refusal -> 'down-error'` |
| `bash test_devin_free_guard.sh` | 23 passed, 0 failed |
| `bash test_devin_plan_tier.sh` | 19 passed, 0 failed |
| `bash test_devin_free_ratelimit.sh` | 85 passed, 0 failed (pins the dispatch block's messages I touched) |
| `bash test_devin_refusal_overlap.sh` | 21 passed, 0 failed |
| `bash test_session_probe_sigpipe.sh` | 20 passed, 0 failed (`_devin_free_own_quota` from its new home) |
| `bash test_devin_plan_quota_probe.sh` | 52 passed, 1 failed: `probe: took 9s, not bounded` (NEW-1, untouched code) |
| `bash test_agy_headless.sh`, unchanged after the revert | last runs with my attempts: 20/4 and 19/5, failures listed in section 3. Not re-run after the revert: the file is byte-identical to 84e3c58 |
| P4 e2e replica (suite preamble lines 1-33 + the edited block 141-172), load ~400 | 1 passed, 2 failed: `no worker handshake after 150s: 30 s + 4 x 30s engine start` for both nested checks (one bare `--version` took 30 s). Still RED under this load. |
| the fake droid worker driven directly (no bg, no job runner), same env | rc=0 in 112 s, and `e2e.log.fin` written after the nested call: the handshake itself works. The nested call is simply slower than 150 s at load 400. (Outside the suite's tmux sandbox it detached into a session on the default tmux server; I stopped it with `session stop` and confirmed it was gone.) |
| `python3 scripts/check_file_size.py` (repo root) | `file-size: OK (18 changed file(s) checked, limit 1000)` |
| `bash -n` on every touched .sh | clean |

## Not verified
- The full `tests/conformance.sh` gate: not run (brief: the orchestrator runs it at integration).
- The full `test_plumbing_lanes_plans.sh`: I started it, but after 30 min at load 450 it had not reached the e2e
  block, so I stopped my run and ran the block on its own with the suite's own preamble (row above).
- A real `outsourcerer.sh doctor` against a rate-limited Devin: not run (live quota). The doctor arm is checked
  statically (grep in the test), and `_devin_doctor_rate_limited` runs directly.
- The plan-quota block with a real Devin: only the fake `devin` on PATH (same pattern as test_devin_plan_quota_probe).
- Idle-host timing of anything: the host never dropped below load 400.
- `OSRC_TEST_BASH` mode for the new suites: not run.

## Worksheet
- **Gate**: did I change any test, check, golden, tolerance or CI/profile file?
  - `tests/conformance.sh`: added the zero-suite FAIL (stricter, never looser) and one registration line.
  - `tests/test_devin_free_guard.sh`: one `sed` source path follows the moved function. No assertion changed.
  - `tests/test_plumbing_lanes_plans.sh`: the e2e wait ends on a handshake. The hang-guard ceiling is 30 s
    plus a measured engine-start term, so it is ~31 s idle and larger only on a slow host. It is not a
    behaviour bound: the suite asserts env and mode content, never speed. The assertions are unchanged.
  - `tests/test_agy_headless.sh`: changed and then reverted, so the net change is none.
  - New suites: test_conformance_zero_suites, test_devin_probe_ratelimit.
- **Real work** (commits):
  - 8227ce9: the doctor and sibling probe classify the free-model rate limit. Proof: `bash tests/test_devin_probe_ratelimit.sh` (24/0; 10/14 on the old HEAD).
  - a942f68: zero selected suites fail the gate. Proof: `bash tests/test_conformance_zero_suites.sh` (6/0; 2/4 with conformance.sh reverted).
  - Final commit: the plumbing e2e handshake wait, CHANGELOG, this file. Proof: the direct-worker row (the handshake fires). The P4 replica is still red at load 400 and is reported as red.
- **Honesty**:
  - Mocks: only the fake `devin` and fake workers the suites already use. Nothing else was mocked.
  - Not run: the full plumbing suite and the full gate (listed above).
  - Uncomfortable under a line-by-line re-check: nothing. The agy timing attempt failed, and I say so rather than ship it.
