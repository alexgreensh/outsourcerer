# Lane retries: retries that search, not repeat (theme 7, AMS item 4)

Branch `osrc100x/retries`. Brief: `briefs/wave2/retries.md`. Research basis: AMS lessons item 4 ("Backtracking retries").

## What changed

New module `scripts/lib/attempts.sh` (sourced through the existing lib loop in `factory-tasks.sh`, so it is
available to the factory and to `loop verify`). It keeps an attempt archive, one tab-separated line per failed
attempt: number, job/loop ref, commit it ended on, check exit, passed/failed counts, change size (git
shortstat), the worker's own account of its approach (last lines of its final message), and the failure line.

**Factory task retry**
- `_ff_fail_or_retry` (automatic retry, held, and failed-for-good paths) and `task retry` (by hand) archive the
  attempt before the task is reset, to `plans/<p>/tasks/<tid>/attempts.tsv`. Idempotent on job id.
- The brief's retry block (`_task_brief`) now prints the old "Earlier attempt" text unchanged, then a
  "## Tried already" section listing every earlier approach with its check result and change size, and asks
  for a different approach.
- Dispatch branches the new worktree from the best earlier attempt's commit instead of the plan base.
  Best = most checks passing, ties to the latest, only attempts that ended on a commit. It falls back to the
  base when that commit is gone or is not built on the current base (so work landed since is never dropped).
  The task's `.base_sha` stays the plan base, so the done gate, review and land still see the whole change.
  The brief says "Your worktree starts from attempt N (commit X)".

**loop verify**
- Every failed attempt is archived to `loops/<id>/attempts.tsv`; the next prompt keeps the old feedback text
  and adds the same "Tried already" section.
- With `--worktree`, each attempt's full tree is snapshotted as an unreferenced commit (private index; the
  worktree, its index and branch are untouched, no refs left behind). When the latest attempt passed fewer
  checks than an earlier one, the worktree is reset to the best attempt's snapshot, that attempt's check
  output becomes the feedback (and the saved `feedback` file, so `loop resume` agrees), and the prompt says so.
- Without `--worktree` the loop edits the user's own tree, so it never resets it: it gets the archive and
  "Tried already" only.

Check counts are parsed from common runner output ("N passed/failing", pytest, jest, mocha, cargo; else
per-test lines: go `--- PASS`, TAP `ok`/`not ok`, `PASS:`/`FAIL:`, check marks). No counts reads as 0.

Line counts: `outsourcerer.sh` -4, `factory-tasks.sh` -2, `factory-flow.sh` 0 (call sites only).
`lib/attempts.sh` 238 lines.

## Proof

| Command (all under `nice -n 10`) | Result |
|---|---|
| `bash tests/test_retry_search.sh` (new, registered in conformance.sh) | 30 pass, 0 fail (final code; an earlier run before the last two edits: 29/29) |
| `bash tests/test_loops.sh` | 29 pass, 0 fail |
| `bash tests/test_loop_resume.sh` | 14 pass, 1 fail: "hung check is bounded" took 24s and 40s against a 20s limit. **Same failure on the pre-change commit 84e3c58: 25s.** Load average was 430-476 throughout. Not caused by this change; left red. |
| `bash tests/test_factory_pstack.sh` | 45 pass, 2 fail: `--until +2h` deadline window and the 2s hold-deadline plan run. **Identical 2 failures on 84e3c58.** Timing under load; left red. |
| `bash tests/test_factory_tasks.sh` | stopped at the deadline after 92 checks: 89 pass, 3 fail. All brief/dispatch/retry checks passed, including "a retried task's brief tells the worker what went wrong before". The 3 fails ("plan new makes the plan current" and two siblings) reproduce on 84e3c58 by hand: inside a Claude session `plans/current` also records `owner=<session>`, and the test compares exactly. Environment, not this change. |
| `bash tests/test_factory_flow.sh` | **not run** (the Mac at load ~450 took 30+ min per factory suite; out of time) |
| `python3 scripts/check_file_size.py --base HEAD` (before commit) | rc 0 |

`test_retry_search.sh` covers: count parsing (pytest, jest, TAP, none); best-attempt choice (most passing,
tie to latest, no-commit attempts never win); dedupe; factory: archive fields after `_ff_fail_or_retry`,
second dispatch branches from attempt 1's commit, a worse attempt does not move the start, a tie moves it to
the latest, a moved base falls back to the base, brief shows Tried already + start note + Earlier attempt,
`task retry` by hand archives; loop verify `--worktree` end to end with a fake delegate whose attempt 2 deletes
a passing file: attempt 3 starts from attempt 1's tree and succeeds, prompts 2 and 3 carry Tried already,
the reset feedback is attempt 1's output, the saved feedback file is rewritten, no refs are left.

## Not verified

- The full conformance suite (orchestrator runs it at integration).
- `test_factory_flow.sh` did not run at all, and `test_factory_tasks.sh` was stopped before its end (92 checks in). Both cover code I touched (`_ff_fail_or_retry`, `_task_brief`, dispatch): the orchestrator should run them first.
- Real delegates and real test runners: the loop and factory tests use fake delegates and fabricated check
  output. Count parsing is tested on hand-written samples of each runner format, not live runner output.
- Windows Git Bash (no Windows host). The code is bash 3.2 syntax and uses only git/grep/awk/sed/cut/tr.
- `loop escalate` is untouched: it still replays without "Tried already" (it climbs models, so the archive
  would need to be per rung). Next slice.
- Reviewer-FAIL rework (`_ff_review_failed`) does not go through `_ff_fail_or_retry`, so review-round rework
  is not archived. Next slice.
- The AMS "alternate even attempts from the base" guard against idea basins is not built; the brief asked for
  best-attempt start only.
- Performance on a large repo: the non-worktree loop runs `git diff --shortstat HEAD` and the worktree loop
  runs `git add -A` into a private index once per failed attempt. Cheap on the test repos; not measured on a
  big monorepo.

## Doctrine worksheet

- **Gate**: no existing test, check, golden, tolerance or CI file changed. Added one new suite and one line in
  `conformance.sh` registering it. No assertion was loosened; the three red existing suites were left red and compared against the pre-change commit instead.
- **Real work**:
  - `e732456` Retries search, not repeat. Factory: a failed attempt is archived, the next brief carries
    "Tried already", the next worktree branches from the best attempt's commit. Loop verify: same archive and
    prompt section, plus undoing an attempt that went backwards (and rewriting the saved feedback so
    `loop resume` agrees). Proof: `nice -n 10 bash tests/test_retry_search.sh` -> 30/30.
  - READY commit: this report only, no behaviour change.
- **Honesty**: everything in the Proof table was run on this Mac and the numbers are copied from its output.
  Mocked: the delegate (shell script) and the factory launcher seam `_task_bg_launch`, as every factory suite
  does; the check outputs in the factory test are written by the test. The loop test runs the real
  `cmd_loop verify --worktree`, real git worktree, real check command.
