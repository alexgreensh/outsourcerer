# PR verdicts: #98, #94, #97, #91, #96 (lane `prs`, 2026-12-11)

Base: `origin/main` 24ac252. Integration branch: `osrc100x/prs` = main + #98 + #94 + #97 + #91 + #96,
each merged with `git merge --no-ff`, so every author's commits are kept. Host: macOS, `/bin/bash` 3.2. The
Mac ran at load 75-180 on 18 cores the whole time (other lanes, plus the MCP leak from PLAN.md D8), so
every timing-sensitive failure below was rerun against main under the same load before anyone got blamed.

## Verdicts

| PR | Verdict | Must-fix / note |
|---|---|---|
| #98 supervise --stop | **MERGE with the lint fix `c9b8a2f`** | Must-fix (done on this branch): two `printf | grep -q` lines in its new test failed `test_no_pipe_grep_q`. Nit: a waiter armed with explicit ids and no session (key `ids-<cksum>`) cannot be stopped by `--stop`; stale `stop.<pid>` files left by a race are cleared only when that pid is reused. |
| #94 cloud vehicle checks | **MERGE** | Nit: `OSRC_CLOUD_ASSUME_TTY=1` says "hosts that provide a terminal another way", but `_cloudrun_launch` (cloudrun.sh:426) only gives claude a terminal through tmux. Setting the knob on a host without tmux brings back the 30 s failure from #92. It's a test hook in practice; either say so or remove it from the user docs. |
| #97 resume jitter | **MERGE** | None. Jitter is deterministic per lane and reset, capped at 3600 s, and handles octal and overflow input. |
| #91 Devin free rate limit + `done?` (danikdanik) | **MERGE** | Minor claim error: the description says outsourcerer.sh "ends 3 lines shorter"; numstat is +11/-11 (net 0). The ratchet still passes. |
| #96 Devin plan-tier refusal | **MERGE after the two fixes below (already on this branch)** | (1) Its block was appended after `_OSRC_LIBEND_DEVINFREE=1`, the sentinel that proves the lib loaded whole. (2) Its file-size assertion could not fail (`ok` on both branches) and diffed a path that does not exist from `tests/`. |

## Bugs found and fixed (separate commits)

0. `c9b8a2f` **#98's new test broke the repo's quiet-grep lint**: here-strings instead of `printf | grep -q`.

1. `f975dcb` **devin-free.sh ends with its load sentinel again.** #91 and #96 both appended to
   `lib/devin-free.sh`. Git merged them with no conflict and left #96's plan-tier block *after*
   `_OSRC_LIBEND_DEVINFREE=1` (the same was true on #96 alone). A copy cut off inside that block still set
   the sentinel, so `_osrc_spend_libs_ok` called the lib whole while the plan-tier helpers were missing.
   Proof: `test_devin_refusal_overlap.sh` fails 3 sentinel assertions on the unfixed merge
   (`last line is '}'`, `_devin_plan_tier_note at line '405', sentinel at '377'`, `a truncated lib still
   sets the sentinel`), and 21/21 pass with the fix.
2. `9d533d7` **New overlap suite `test_devin_refusal_overlap.sh`** (registered in conformance.sh). It drives the real
   `run` verb on a stub devin. A plan-tier refusal prints the `[plan-tier]` note and does not park dv or print the
   rate-limit block or the ACU mis-gate wording. A rate-limit refusal parks dv for the stated 20 min (+60 s) and
   prints no plan-tier note. It also pins the disjoint matchers ("Upgrade to Pro" vs "Upgrade to Max"), the
   probe classifier, and `done?` -> `completed_unverified`.
3. `8a85a16` **#96's file-size check can fail now.** It diffs `outsourcerer.sh` itself, fails on growth,
   and prints SKIP (not PASS) without `origin/main`. Checked: appending one line to outsourcerer.sh makes it
   print `FAIL: ... grew by 1 lines`.

## Overlap #91 / #96: how both behaviours survive

There was no textual conflict. #96's hook sits before both dispatch failure chains, and #91's detector is the
first branch inside each chain. The wordings are disjoint: #96's RE needs "upgrade ... to pro", and #91's
needs "reached free model rate limit". Devin's rate-limit line says "Upgrade to **Max**", so it never trips
the plan-tier note. With both merged:
- plan-tier refusal is named, dv stays up (no reset will fix a plan tier);
- rolling free-model rate limit parks dv until Devin's stated reset, reason `rate_limited`;
- `done?` records `completed_unverified`.
All three are pinned by `test_devin_refusal_overlap.sh` (21/21).

Gap I left alone, outside the lanes' scope: `_devin_probe_classify` (doctor, sibling probe) still doesn't know
the rate-limit family. #91's description says so itself (point 3).

## Test evidence (macOS, /bin/bash 3.2)

Per PR, on its own branch:
- #98: test_supervise_stop 10/10, test_supervise_signal.py OK, test_supervise_pid_baseline 8/8,
  test_supervise 101/101, test_supervise_dedupe 47/47, test_supervise_pgroup_kill 14/14, test_supervise_auto.py
  OK, test_supervise_tick.py OK, test_supervise_lifecycle 43/43 (first run 39/43 under load; rerun 43/43 on both
  #98 and main side by side).
- #94: test_cloudrun 146/146 (on the integration branch; includes the 6 new #92/#93 assertions).
- #97: the jitter block 13/13, plus "incident 4" limit tests 13/14. The one failure ("continued a lane
  disowned after its banner") fails identically on main. The full test_watchsvc hangs in the "stop guard"
  section *before* the jitter block, on main and on the integration branch alike (both `timeout 900` -> rc 124,
  both stuck after the same 74 lines). So the jitter block was run from a scratch copy of the suite containing
  only setup + incident 4 + jitter. That copy was not committed and is deleted.
- #96: test_devin_plan_tier 19/19, test_devin_free_guard 23/23, test_devin_plan_quota 50/50,
  test_devin_probe_strict 33/33, test_devin_catalog_free_tier 34/34, test_devin_plan_quota_probe 52/53 under load
  ("probe took 9s, not bounded"), then 53/53 on both main and the integration branch when rerun.
- #91: test_devin_free_ratelimit 85/85, test_lane_down_marker 35/35, test_lane_down_gate 16/16,
  test_devin_plan_quota 50/50, test_lib_symlink_loader 4/4.
- Integration: test_devin_refusal_overlap 21/21, test_devin_plan_tier 19/19, test_supervise_stop 10/10,
  `scripts/check_file_size.py --base origin/main` OK (17 files).

`test_job_lifecycle` "watchdog stopped killing genuinely dead jobs (got 'failed')": failed on the integration
branch, and then on every PR checkout including #94 and #97, which touch nothing near `_supervise`. Main
passed it once early (32/32), then failed it the same way twice when rerun at the same load. It's
load-sensitive on main (a 3 s stall window), not caused by a PR.

## Conformance (full static gate, default 4 jobs, same host, same hours)

Both runs used `bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/conformance.sh`, overlapping in time on the same
overloaded host (load 75-180 on 18 cores).

| Tree | RESULT |
|---|---|
| main 24ac252 | 259 passed, 35 failed, 7 skipped (22 of the failed suites timed out at 600 s) |
| osrc100x/prs (before c9b8a2f) | 270 passed, 28 failed, 7 skipped (15 timed out) |

21 failing suites are common to both runs (cleanup_manifest, conformance_suite_timeout, disk_policy,
factory_exclude/flow/land/pstack/tasks, fleet_cc_peers, hub_truth, plumbing_lanes_plans, proof,
remote_review, rv_disk, session_exit_liveness, spend_attack, spend_r2, stall, supervise,
supervise_lifecycle, watchsvc). Main alone failed 14 more that passed on the integration run.

Failures on the integration run only, each rerun one by one against main:
- `test_no_pipe_grep_q`: **real, caused by #98.** Its new test piped `printf | grep -q` twice, which the
  repo's quiet-grep lint forbids. Fixed in `c9b8a2f`: lint passes, test_supervise_stop still 10/10.
- `test_approver_table` 469/469, `test_wrapper_liveness` 22/22, `test_disk_r3` 10/10, `test_hub_speed` 27/27
  when rerun on the integration branch (main the same): load timing.
- `test_job_lifecycle`: fails the same way on main when rerun at this load (see above).
- Static check "INSTALL DRIFT: ~/.claude/skills/outsourcerer/... differs from the tree under test": expected on
  any branch with new code. The installed copy matches main, and the main run passed it.

New and changed suites green inside conformance: test_devin_refusal_overlap, test_devin_plan_tier,
test_devin_free_ratelimit, test_supervise_stop, test_cloudrun. "Every test_*.sh/py is registered" passes.

Net: no conformance regression from the five PRs once `c9b8a2f` is in. The 21 shared failures are not
explained by these PRs, and this host can't tell timeout from bug for them. A run on a quiet machine
(or CI) is still needed before release.

## Did any PR weaken a test or check? (doctrine applied to their diffs)

- #98 edits `test_supervise_signal.py`: the mutation key is updated to the new trap text, and the mutation is unchanged. Honest.
- #97 exports `OSRC_WATCH_RESUME_JITTER=0` at the top of test_watchsvc so older limit tests that pin exact
  times keep pinning them. The new block sets its own jitter values. Honest: it's a new knob held at "off" for
  the old assertions, not a loosened one.
- #94 sets `OSRC_CLOUD_ASSUME_TTY=1` only when the host has no tmux, so claude-vehicle tests still run there.
  The tmux gate is tested explicitly with it unset. Honest, but see the nit above about the knob's user-facing
  wording.
- #96 adds the plan-tier constant to `test_devin_free_guard`'s extracted harness. Honest. Its own ratchet
  assertion was a check that could not fail (fixed in `8a85a16`).
- #91: new suite only, plus a conformance registration. No existing assertion touched.

## #92 (Windows): fixed or fallback?

Fallback only. #94 makes `_cloudrun_vehicle_ok claude` refuse up front when tmux is missing, so `--vehicle
auto` picks codex or devin, and an explicit `--vehicle claude` fails at once with a reason instead of after
30 s. Still open on Windows:
- `claude --cloud` still has no terminal on Git Bash. Launching it through the existing winpty broker
  (`outsourcerer-winpty-broker.sh`, already used by `session`) is #92's first suggestion and isn't done.
- `doctor` doesn't list "cloud: claude vehicle" as unavailable on Git Bash (#92 suggestion 3).
- #93's side note is also unaddressed: new-style `ccarenv_` Codex environments can't be used by `codex
  cloud exec --env`. A doctor hint would help.
#92 should stay open after #94 merges, relabelled "claude vehicle on Windows via winpty".

## Suggested reply for #91 (danikdanik)

> Thank you for this, it's a careful piece of work. The rate-limit family, the clock-vs-duration reset
> parsing and the `done?` fix all checked out here: your suite passed 85/85 on macOS bash 3.2, and the
> neighbouring Devin and lane-down suites stayed green.
>
> We merged it together with #96, which adds a separate Devin refusal family for "Upgrade to Pro to access
> this model" (Free-plan model gating, #95). The two don't conflict: the wordings are disjoint
> ("Upgrade to Max" in yours vs "Upgrade to Pro"), your detector stays first inside both failure chains, and
> a plan-tier refusal deliberately does not park the lane, since no reset fixes it. We added
> `test_devin_refusal_overlap.sh` to pin both behaviours side by side, and moved the lib's load sentinel
> back to the last line after both blocks.
>
> On your open questions: whole-lane `dv` parking and failover-on-rate-limit stay as you wrote them for
> now. Teaching the doctor and sibling probes about this family is a good follow-up if you want it. One small
> correction for the record: outsourcerer.sh's net line change is 0 (+11/-11), not -3. The ratchet passes
> either way.

(Draft only: not posted.)

## Not verified

- Windows (Git Bash) and Linux/GNU date: nothing ran there. #91's reset parsing and #97's `cksum` path are
  covered on macOS only.
- CI: no GitHub Actions run was started.
- Real Devin, Codex or Claude cloud accounts: every provider was a stub. The "Upgrade to Pro" wording comes from #95's
  report and the rate-limit wording from #91's.
- The full `test_watchsvc` suite: it hangs on main too, in the stop-guard section (cause not investigated; it
  looks like a `watcher run` child that never exits under this load).
- The 21 suites that failed on both trees were not rerun one by one. They're treated as host load because
  they also fail on main, but that is not proof they're healthy on a quiet machine.
- Full conformance was not rerun after `c9b8a2f`. That commit touches one test file, and the lint plus the
  suite were rerun directly.

## Worksheet

- **Gate:** I changed three test or check files, all to make them stricter:
  - `tests/test_devin_plan_tier.sh`: a ratchet assertion that could not fail now can, and it diffs the real file.
  - `tests/test_supervise_stop.sh`: `printf | grep -q` became a here-string, with the same assertions and the same strings.
  - `tests/conformance.sh`: registers the new overlap suite.

  No assertion, tolerance, timeout or golden was loosened. The jitter-only scratch copy of test_watchsvc was
  never committed and is deleted.
- **Real work:**
  - Merges `28d54c4` #98, `c9377b0` #94, `0481e01` #97, `72d36ba` #91 and `cb19807` #96: the PRs' own behaviour.
    Proof: each PR's suites (listed above) on the integration branch.
  - `f975dcb`: the devin-free lib sentinel is last again. Proof: `bash tests/test_devin_refusal_overlap.sh`
    (3 fails without the fix, 21/21 with it).
  - `9d533d7`: the overlap suite. Proof: the same command.
  - `8a85a16`: the plan-tier ratchet check can fail. Proof: append a line to outsourcerer.sh and run
    `bash tests/test_devin_plan_tier.sh`; it reports `FAIL ... grew by 1 lines`.
  - `c9b8a2f`: the quiet-grep lint passes. Proof: `bash tests/test_no_pipe_grep_q.sh`.
  - `fe5ff6f` plus the READY commit: this report.
- **Honesty:**
  - Every provider was a stub (devin, codex, claude). That's the suites' design, and real accounts were never touched.
  - #97's jitter block ran only from a scratch copy, because the full suite hangs on main first.
  - The 21 shared conformance failures are called "load" on the strength of main failing them too, not on a clean run.
  - Full conformance was not rerun after `c9b8a2f`.
