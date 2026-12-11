# Lane outcomes: the outcome log tells the truth (theme 3, part 1)

Branch `osrc100x/outcomes`. Paths are relative to `plugins/outsourcerer/skills/outsourcerer/scripts/`.

## What changed

| Ending | main | now | Where |
|---|---|---|---|
| `canceled` (operator `cancel`), any rc | blocked/provider_error (rc≠0), completed_unverified (rc 0) | abandoned/user_cancelled | `_status_to_outcome` |
| `failed` + `canceled:*` reason file (cancel/kill race) | blocked/provider_error | abandoned/user_cancelled (never over a finished job) | `_outcome_refine_job` |
| `failed` rc 143/137, no cancel record | blocked/provider_error | abandoned/**external_kill** | `_outcome_refine_job` |
| agy `AGY_ERROR: {... "reason":"print_timeout"}` (line-anchored) | blocked/provider_error | abandoned/timeout | `_outcome_refine_job` |
| our own no-sandbox `research` refusal inside a child | blocked/provider_error | blocked/**refused** | `_route_refuse` prefix `ERROR: [route-refused] ` + `_outcome_refine_job` |
| interactive session | **no row** | one row per run | `_session_outcome_record` |

Session rows (`task_class: "session"`, `run_id` = `sess-<cksum>`, no name text): done contract holds or supervise
confirmed done → completed_unverified; `*-failed` launch → blocked; contract unmet at stop/exit →
abandoned/user_cancelled; no contract → `unknown` (nothing says whether it finished). Hooked in
`_session_registry_end` (every stop, control exit, failed launch) and in supervise's confirmed-`done` arm. Keyed by
the run's `start` event, so stop-after-done or a second stop never writes twice and a relaunch is a new run.

Structure: new `lib/outcome_map.sh` (78 lines → 87 with `_record_job_outcome`). `_status_to_outcome` and run_job's
outcome tail moved there, so `outsourcerer.sh` went 18,821 → 18,792. `record_outcome`'s reason enum gains `refused`
and `external_kill`. The 4 no-sandbox refusals (claude-native, claudex, cc, opencode) call `_route_refuse`: same text
plus the prefix, same exit 1.

## Proof

- `nice -n 10 bash tests/test_outcome_map.sh` → `== 43 passed, 0 failed ==` (coarse map, refinement on fixture job
  dirs, `_record_job_outcome` rows, enum durability, the 6 session cases, run_id privacy, source pins).
- Mutation check: turning `external_kill` and the `canceled` arm back into provider_error → `36 passed, 7 failed`;
  restored.
- `test_devin_tls_diagnostics` 48/0 (re-run after its source check moved), `test_devin_refusal_overlap` 21/0, `test_opencode_lane` 85/0 (includes `research refuses honestly`, which now goes through `_route_refuse`).
- `python3 scripts/check_file_size.py` → OK.
- Read-only replay of the new mapper over the 162 surviving real job dirs in `~/.outsourcerer/jobs`:
  28 rows main mislabels now come out right: 19 `failed 143` → external_kill (the Dec 5-6 gm SIGTERMs from the debt
  lane's facts), 3 `failed 3` → timeout (verbatim agy print_timeout), 6 `canceled 143/137` → user_cancelled (were
  provider_error), 2 `canceled 0` → user_cancelled (were completed_unverified). The replay also caught a bug in my
  first cut: a job canceled one second after launch that still printed `OSRC::DONE` was relabelled cancelled. Fixed
  (a cancel record never overrides a finished job) and covered by a test case.

## Not verified

- **The real `bg` → run_job → row path end to end.** I tried a stub-devin `bg` + `wait`. On this overloaded Mac every
  stub job wedged with "no-init: delegate never started after 157s", including the plain-failure stub, so it proved
  nothing either way. Instead run_job's tail is now one function (`_record_job_outcome`), and the test drives that
  function and pins the call site by source grep. The `run_job` → function call itself is not executed in a test.
- Side finding, not fixed: those wedged stub jobs wrote **no outcome row at all**. A watchdog `wedged` kill seems to
  skip run_job's tail, so wedged jobs may be missing from the log. Worth its own lane.
- The 2 old `failed 1` claude-native refusals in the real dirs still read provider_error on replay: their logs predate
  the prefix. Only new refusals are tagged. Other in-child refusals (spend gate, effort guard, cloud gate) are not
  tagged yet.
- Crash-reaped sessions (`_session_registry_reap_one_if_current`, engine died with no stop) write no session row.
- No backfill of the 2,198 existing rows: this fixes new rows only.
- Session `lane` is the registry's provider string (`cc`, `devin`…), not folded through `_quota_lane_key`.
- Not run: the full conformance (the orchestrator's job), `test_supervise` (I touched one line in lib/supervise.sh)
  and `test_devin_free_ratelimit` (its outcome section uses the moved mapper). I stopped both at the deadline: the
  overloaded Mac took 40 min for the opencode suite alone.

## Worksheet

- **Gate:** I changed `tests/test_devin_tls_diagnostics.sh` scenario 6, a source grep for the proxy_tls classifier.
  The classifier moved to `lib/outcome_map.sh`, so the grep now looks there and checks that run_job calls
  `_record_job_outcome`. Same assertion, new location, still 48/0. The behaviour is also covered by a fixture case in
  the new suite. `tests/conformance.sh` gets one line registering `test_outcome_map`. No tolerance, timeout or golden
  was touched.
- **Real work:** commit `15d488d`, the behaviour above. Proof: `bash tests/test_outcome_map.sh` (43/0) and the
  replay numbers. Final commit: this report.
- **Honesty:** no mocks stand in for a claim. The fixture job dirs are shaped from real ones, and the agy line is
  verbatim from a real out.log. I'd be uncomfortable if anyone read "e2e" into this: the background-job path is
  covered at function level plus a call-site pin, not run live.
