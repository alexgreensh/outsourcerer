# Landed changes

Run `outsourcerer outcomes --repo . --by model --since 30` at the checkout root to compare landings from the last 30 days.
Use `--by lane` or `--by kind` to change the grouping. Omit the repo or day filter for all checkouts or all dates.

**Read the counts first.** Finished means landed and still unreverted as of the latest check.
Pending, cancelled and unknown checks cannot establish 14-day survival. Only **kept** means all measured additions remained.
With fewer than **5 finished changes** the table says **too few to judge** in place of a weekly percentage.

## What the heartbeat checks

New successful local `land` receipts start the clock, including bare jobs and recovered landings.
Opening a PR, a dry run or a failed check starts nothing. Earlier landings have no automatic backfill.
The receipt identifies the original branch and the range from its previous tip to the published commit.
This also handles a squash or a rebased series when the published range is recorded.

At **1 and 7 days**, the heartbeat looks for Git's `This reverts commit` message naming the full landed ID.
At **14 days**, it also compares nonblank added lines against the current local branch tip.
A late check uses the latest due checkpoint and the tip available then. A named revert ends the checks.
A revert undone before the check does not count. One undone after it does not reopen the checks.

Git detects renames. The comparison counts occurrences per file, ignoring whitespace and ordering.
Rewrapping a whole file without changing its non-whitespace text also preserves it.
Identical lines can substitute for one another. A rename combined with extensive edits may look like a deletion.
Additions removed by a later landing in the same plan count as **followed up**.
Of the remaining additions, losing **more than half** means mostly rewritten. Smaller losses mean partly rewritten.

Each beat checks at most **two repositories**, one landing each, with a **1.5 second** Git budget per repository.
No fetch or checkout is needed. Landings belong to the repository, so removing the worktree they came from changes nothing.
Added images, other binaries, links and files over **2,000,000 bytes** are left out of the comparison.
A moved or missing repo, shallow clone, missing commit, changed ancestry, timeout, or no measurable additions leaves the answer unknown.
Restore a moved checkout at its original path before the next due check. An interrupted check resumes on a later beat.
Run `outsourcerer outcomes --repo . --cancel FULL_SHA` to end pending checks for one unambiguous landing.

## What each finished change cost

Use `--json` for per-change counts and group totals. The group belongs to the landing worker.
The cost includes discarded attempts and linked reviewer jobs, even when another model did them.
Attempts count builder tries. Review rounds count reviewer attempts. Failed tries include discarded builds and unsuccessful review attempts.
Wall seconds sum job durations, including overlapping work. Group totals include reverted work and divide by finished changes only.
With no finished changes the per-change cost is unknown.

Missing receipts make the affected total unknown (`null`). A tilde marks an estimate.
Weekly usage estimates come from a positive movement in the same local Claude or Codex weekly meter window.
Concurrent tracked jobs on the same plan, flat readings and resets leave usage unknown.
Untracked activity on that account can inflate an estimate. A change's `weekly_share` is a fraction of a week.
The group field `weekly_pct_each` is in percentage points. Mission Control's `hub export` includes the same model groups
under `outcomes`, without individual receipts. Project-only exports need a local repo path on the card.

## Optional picker feedback

Set `OSRC_LEARN_REVERTS=1` for the heartbeat and `advise` to use named reverts. The default is off.
A verified worker's revert replaces its job verdict in that model's history for that task class, once.
The model needs at least **3** eligible results. The lane history stays unchanged.
The recommendation reason says when a candidate used revert history. Rewrites and infrastructure failures never teach this rule.

At day 14, as at days 1 and 7, only a named revert can reach advice. With learning enabled,
the heartbeat writes a monthly `reverted` outcome tagged with `survival_sha` for a verified
worker unless its run was blocked or abandoned. Advice reads that row only with the same opt-in.
Kept, rewritten, followed-up and unknown results stay in the report. Later edits can reflect new requirements.

Keep named reverts opt-in. Even an exact commit match can mean a rollout was cancelled.
At the 3-result minimum, replacing one fresh pass with a revert can move quality from +12% to -1%.
Turning it off ignores previously recorded survival feedback.

The private check queue in `$OSRC_HOME/land/survival.sqlite` keeps landing identifiers, local repo and branch,
task and worker names, timestamps and counts. It saves no source, patches, messages or author details.
Costs come from `ledger.jsonl`. Picker feedback uses the existing monthly outcome files.
