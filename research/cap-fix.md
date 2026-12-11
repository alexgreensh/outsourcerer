# cap-fix: cash cap is real or it refuses (torture H1 H2 H3 M1 M2 M3)

Branch osrc100x/cap-fix. All six findings were real. Each now has a test that was red on the
HEAD code (6d46bc8) and is green after the fix. New suite: `tests/test_cash_cap_failclosed.sh`.
Red run: a copy of `scripts/` with HEAD's `lib/cashcap.sh`, `lib/watchdog.sh` and `lib/spend.sh`
restored and the new test added gave **passed=3 failed=19**. After the fix: **passed=22 failed=0**.

| # | Finding | Fix | Test (red -> green) |
|---|---|---|---|
| H1 | Cap claimed "capped at $N" on lanes it reads as $0 live | `_osrc_cashcap_live_meter`: only `or` (per-generation pricing) can be read while a job runs. A metered/unknown lane with no live meter **refuses** the job before launch (status `failed`, reason `cash-cap-refused: ... cannot read its spend ...`). `lane cash-cap <lane> <usd>` refuses such lanes too. A pre-existing standing default on one refuses at launch and names `lane cash-cap <lane> --clear`. Subscription/free lanes stay "recorded but idle" | tokenrouter + gi jobs refused, delegate never ran; lane verb refused; stale default refused; `or` still arms applied. Red: rc 0, delegate ran |
| H2 | Fails open: lib missing, no jq, failed write | `_osrc_spend_libs_ok` now also requires `_OSRC_LIBEND_CASHCAP` (missing or truncated lib turns every spend gate into the rc 70 refusal). `cashcap.sh` unsets its sentinel on its first line, so a truncated reload stays unset. `_osrc_cashcap_arm` returns 2 with a reason when jq is missing, the cap is malformed, the lane is unknown while standing defaults exist, or `cashcap.json` cannot be written and read back. `_supervise` refuses the job on rc 2, and also when the arm function is gone while a cap is asked for | missing lib -> libs_ok fails, gate rc 70; truncated lib -> libs_ok fails; no jq -> refused; chmod 500 job dir -> arm rc 2, no cashcap.json; arm unset -> refused. Red: all ran uncapped |
| H3 | `resume` ran any number of times on one parked job | Atomic `mkdir <job>/.resume.claim` after validation. A second resume dies with "already resumed". Legacy `.resumed=true` without a claim also refuses. A relaunch that fails releases the claim (still parked, retryable). `.resumed=true` is written only after a successful launch | sequential second resume refused (1 launch); 4 racing resumes -> exactly 1 launch; failed launch -> retry works. Red: 2 and 4 launches |
| M1 | `$(case ... subscription|free)` bash 3.2 syntax error, rc 0 with garbage | Note computed in a plain `case` before the echo | output is exactly one clean line. Red: parse error text in the output |
| M2 | session/continue refusal recommended `bg ... session ...` | Separate message: a session cannot be capped; drop the flag or use `bg --cash-cap N edit "<task>"` | no `bg --cash-cap 3 session` in the error. Red: it was there |
| M3 | `--cash-cap` accepted and ignored on second-opinion/image | `second-opinion|second|image` refuse it | all three refuse. Red: rc 0 |

Docs: SKILL.md's cash-cap line now says only `or` is metered live, other paid lanes refuse,
missing jq/lib refuses, and a parked job resumes once. The lib header says the same.

## Suites run (bash 3.2, load average 40-64 throughout)

- test_cash_cap_failclosed 22/0, test_cash_cap 34/0
- Green: autodetach, blind_turn_guard (54/0), devin_grant_lock_share (34/0), devin_nowrite_floor,
  devin_printmode_hang, devin_refusal_overlap, handover, hardening, job_rc_guard_leak,
  lib_symlink_loader, naming_aliases, noinit_cap, nowrite_watchdog, output_truncation, p56_r2,
  preflight_map, rv_watch, supervise (101/0), supervise_dedupe, supervise_events,
  supervise_lifecycle, supervise_pgroup_kill, supervise_pid_baseline, supervise_stop,
  tests_set_home, wrapper_liveness (on a serial rerun), skill_bundle (107/0), limit_gate (133/0),
  conformance_suite_timeout (on a serial rerun)
- Red, also red on HEAD code under the same load (wall-clock watchdog tests, not this change):
  test_job_lifecycle "watchdog stopped killing genuinely dead jobs" (HEAD: same FAIL),
  test_devin_liveness "future-dated log defeated the stall arm" (HEAD: same FAIL),
  test_agy_headless (HEAD 3 FAIL, new 2 FAIL, all elapsed-time asserts)
- Red, not compared against HEAD: test_watchsvc (7 FAIL: watcher loop/lock timing) and
  test_disk_policy ("re-paused after manual resume"). Neither touches the cash-cap code. With no
  cap set and no `lane-cash-caps` file, the new `_supervise` lines do nothing.

## Not verified

- `tests/conformance.sh` (the full conformance run) was not run.
- No live paid run. H1's refusal covers every lane except `or`. `or`'s live meter (`_or_gen_cost`) is
  exercised only through the existing stub in test_cash_cap §8.
- test_watchsvc and test_disk_policy were not rerun on HEAD to prove they are load-only failures.
- A `bg --cash-cap` launch on a non-`or` lane now starts the detached job, which then fails with
  `cash-cap-refused`. It does not refuse in the foreground before detaching, because the lane is
  only known after routing. The job's status/reason say why.

## Worksheet

- Gate: added `tests/test_cash_cap_failclosed.sh`. Changed `tests/test_cash_cap.sh` §10: it resumed the
  same parked job twice, which is the H3 bug itself. The `--spend-ok` passthrough assertion is
  unchanged and now runs on a second parked copy (`coop2`). A new assertion checks that a second resume
  of `coop` is refused. Nothing was loosened. `_osrc_spend_libs_ok` is now stricter (5 sentinels).
- Real work: one commit. H1/H2/H3/M1/M2/M3 change behaviour as in the table. Proof:
  `bash tests/test_cash_cap_failclosed.sh` (22/0) and `bash tests/test_cash_cap.sh` (34/0).
- Honesty: no mocks stand in for the claims. The jq-missing case overrides `have` so that jq reads as
  missing; that is the same probe the code uses. The lib-missing cases use a real copied install in a
  fresh bash process. Nothing claimed above went unrun, except the items under Not verified.
