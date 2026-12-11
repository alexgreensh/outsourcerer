# Lane fanout (wave 2): parallel by default, plus D14

Branch `osrc100x/fanout`. Scope: brief items 1-3, Alex's addendum items 4-6, and D14 (assigned mid-lane).
Over the 90-minute deadline: the Mac sat at load 300-380 for most of the lane, and each neighbour suite took
15+ minutes or timed out.

## What changed (user-visible)

1. **Derived launch cap** (`lib/fanout.sh`, hooked into `_osrc_fp_max_parallel`). With no explicit setting the cap
   is the smallest of: 2 x idle cores (cores minus 1-minute load), free memory / `OSRC_FACTORY_LANE_MB` (768),
   the plan's task count, and `OSRC_FACTORY_PARALLEL_MAX` (16, at most 32). It never drops below 2 while two
   tasks exist, because the cap only throttles. The existing load/disk/swap gate is what pauses a busy machine.
   Explicit caps now accept 1-32 (was 1-16). Free memory: Linux `MemAvailable`, macOS `vm_stat`
   free+inactive+speculative+purgeable.
2. **SKILL.md** (138 lines, limit 150): the orchestrator rule says to cut work into the most independent lanes and
   launch them together, with ETAs in hours, not days. "Default flow" now opens with "one lane at a time is the bug".
3. **`plan start` output**: `Launch cap N, from this machine: <readings> (limit: <which>)` (or `set by <source>`),
   `In parallel now: X of Y task(s) start together (cap N)`, and `Critical path (K step(s)): a -> b -> c`.
4. **Invocation path**: every bg and auto-detach launch passes its args to `_wake_on_finish_hint` (moved to
   `lib/underused.sh`; `outsourcerer.sh` shrinks 18821 -> 18815 lines).
5. **`EVENT underused`** from `supervise`, for the orchestrator's OWN current plan (never the machine-wide one) when
   ready tasks wait while fewer than the derived cap run (NEXT: `<osrc> plan run <plan> --once`), or when a running
   lane carries a split file (NEXT: `<osrc> plan start split-<id> <file>`). It checks at most every 120s
   (`OSRC_SUPERVISE_UNDERUSED_SECS`), repeats the same ready set only after 1800s (`..._REMIND`), stays quiet while
   the resource gate says no, and is off with `OSRC_SUPERVISE_UNDERUSED=0`.
6. **`FAN OUT` nudge at launch**: when a brief has at least 3 independent top-level list items, one stderr line
   gives the exact `plan start` command, and `$OSRC_HOME/splits/<id>.tasks` is written. Items that open with
   then/after/once/finally/next, or say "using the result"/"from step"/"the above", get `after=` the previous item.
   Off with `OSRC_FANOUT_NUDGE=0`.
7. **D14**: `claude auth status` timing out under load no longer reads as `unknown` (which made the spend gate
   refuse a plan session). The probe retries once at 15s, then reuses the last PLAN reading for the same config dir
   for up to 900s. Only a timeout falls back: a "not a plan" answer is believed at once and clears the stored reading.
   Per-use evidence (keys, redirects, settings helpers) is still checked fresh, before the probe. The probe moved to
   `lib/cc-plan-read.sh` (`spend.sh` 987 -> 952 lines).

## Proof (commands run here, all under `nice -n 10`)

| Command | Result |
|---|---|
| `bash tests/test_fanout.sh` | 21 passed, 0 failed (also under `/bin/bash` 3.2: rc 0) |
| `bash tests/test_underused.sh` | 22 passed, 0 failed (bash 3.2: rc 0); rerun after the last edit: 22/0 |
| `bash tests/test_cc_plan_slow.sh` | 10 passed, 0 failed, including 12 parallel launches against a slow CLI: 12/12 `subscription` |
| `python3 scripts/check_file_size.py` | OK, 18 changed files, limit 1000 |
| `bash tests/test_factory_flow.sh` (includes the edited `lib_factory_flow_l5.sh`) | 129+ PASS seen, 1 FAIL: `two drivers: A ticks=0 B ticks=0 B rc=4` (see Not verified). The run had not finished when I handed in |
| Real parser + report: `_osrc_fs_parse` on a list with `after=` and `hold=` | `In parallel now: 2 of 4`, path `a -> b` (held and after= tasks are not counted) |
| Cost of one underused check (5 owned sessions, no plan) | 1016 ms before, 492 ms after the early return (load ~65) |

Two bugs these runs caught and I fixed before committing: held tasks were counted as "start now" (the parser
puts `--hold` in the extra field, not the hold field), and an orchestrator with no plan of its own got nagged about
the machine-wide plan.

## Not verified

- **`test_supervise`**: my neighbour run failed nearly every case with rc 142, the suite's own 20s `perl alarm`,
  at load ~335. An A/B run with `OSRC_SUPERVISE_UNDERUSED=0` was still going at hand-in (result below if it landed).
  My hook runs at most once per 120s per orchestrator and now costs ~0.5s, so I don't expect it to cause 20s alarms,
  but it is not proven. The orchestrator should run `test_supervise` on a quiet machine before integrating.
- **`test_factory_flow` "two drivers"**: fixed sleeps (0.5s and 4s) at load ~335. Every `plan run` start now also
  pays for the derived cap (load + vm_stat + awk, ~0.3-0.7s at that load, about the same as the profile read it
  already did). Not proven to be load-only.
- `test_lane_billing` and `test_plumbing_lanes_plans` hit my 900s timeout (rc 124) before finishing; the cases that
  printed all passed. `test_wrapper_liveness`: 21/22, and the failure (`no engine pid for a running wrapper`) is not
  a grep of the launch line. Its two `_wake_on_finish_hint` grep checks match the new call lines.
- I did not mutation-test D14 against the old code (the old one-shot probe would fail case 1 by construction, but I
  did not run it).
- `session start` itself (not the auto-detach path) does not get the FAN OUT nudge. Its launch line has no
  `_wake_on_finish_hint` call, and adding one means growing `outsourcerer.sh`. `EVENT underused` still covers it.
- Deliverable detection is a heuristic (top-level list items plus sequencing words). A sequential checklist without
  those words will read as independent. It only nudges and never splits on its own.
- Full conformance was not run (per brief).

## Doctrine worksheet

- **Gate**: I changed one existing assertion. `lib_factory_flow_l5.sh` said the default cap is `1|2|3`, which this
  brief deliberately replaces. It now asserts a whole number from 2 to 32, and exact values are pinned with stubbed
  readings in `test_fanout.sh`. I added two assertions to the same file (cap source, start-now count, critical path,
  derived-cap line). I added suites `test_fanout`, `test_underused` and `test_cc_plan_slow` to `conformance.sh` in
  one line. No tolerance, timeout or skip was loosened.
- **Real work**:
  - `d49deba` D14: a slow plan read retries, then reuses the last plan reading. Proof: `bash tests/test_cc_plan_slow.sh`.
  - `d7f2ead` derived cap, plus `plan start` cap/now/critical-path lines. Proof: `bash tests/test_fanout.sh`, plus the
    L5 assertions in `test_factory_flow.sh`.
  - `805f074` FAN OUT nudge, `EVENT underused`, SKILL rule, CHANGELOG. Proof: `bash tests/test_underused.sh`.
  - final commit: the underused early return (cheaper check) and this report. Proof: `test_underused.sh` 22/0 after the edit.
- **Honesty**: the neighbour suites are not green (see Not verified). Readings are stubbed through the product's own
  seams (`_osrc_fp_ncpu`, `_osrc_fp_load1`, `_osrc_fo_mem_mb`), and `claude`/`vm_stat` are PATH stubs. Nothing that
  the claims rest on is mocked beyond those. I'd want `test_supervise` re-checked on a quiet machine before trusting it.
