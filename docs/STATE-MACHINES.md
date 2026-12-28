# Outsourcerer state machines

Every state Outsourcerer keeps, what moves it, and the way out of each one. **If the code and this map
disagree, one of them is a bug: change both in the same commit.** `tests/test_state_map.sh` fails when

- the code writes a state that is not here, or this map names one nothing writes;
- a state that is not final has no way out, or cannot be reached from the start;
- a row names a function that does not exist;
- a file writes a state and is not listed under [Not tabulated yet](#not-tabulated-yet) or a machine.

A `derived` state is worked out by the reader and never written.

## How the machines connect

```
plan task: todo -> running ----------------> verifying -> done -> (land)
                     |  one bg job per attempt   |  check
                     v                           v
job:             launching -> running -> done   verdict: passed / failed / blocked -> advise
                                                 ^
loop:            running -> check per attempt ---+
remote lane:     live -> ready -> review item: queued -> inflight -> verdict -> lane done
```

## Job

One delegated run. State: `$OSRC_JOBS/<id>/status`. Words and readers: `lib/job_state.sh`.

<!-- machine: job; files: outsourcerer.sh lib/watchdog.sh lib/cashcap.sh lib/job_state.sh; start: launching; final: done done? blocked permission-blocked failed wedged timeout interrupted canceled -->

| From | Event | To | Code |
|---|---|---|---|
| launching | a machine-wide slot is free and the delegate is about to start | running | `_supervise` |
| launching | refused launch, or no process within the launch grace | failed | `_reconcile_status` |
| launching | `cancel` | canceled | `_osrc_job_mark_canceled` |
| running | quiet past the warning time | stalled? | `_supervise` |
| running | reads for long without a write | exploring? | `_supervise` |
| running | many actions, no file changed | no-progress-writes | `_supervise` |
| stalled? | output again | running | `_supervise` |
| exploring? | a write | running | `_supervise` |
| no-progress-writes | a write | running | `_supervise` |
| running | clean exit, last marker `OSRC::DONE` | done | `_supervise` |
| running | clean exit without the marker | done? | `_supervise` |
| running | asks for input, or parked at its cash cap | blocked | `_supervise` |
| running | an approval nobody can answer | permission-blocked | `_supervise` |
| running | nonzero exit or empty output | failed | `_supervise` |
| stalled? | silent past the kill floor | wedged | `_supervise` |
| running | hard time limit | timeout | `_supervise` |
| running | signal, or its processes are gone with no ending | interrupted | `_reconcile_status` |
| running | `cancel` | canceled | `_osrc_job_mark_canceled` |

An ended job never changes. Trying again is a new job.

## Loop

A bounded delegate, check, retry cycle. State: `$OSRC_HOME/loops/<id>/state`; every reader asks `_loop_state`.

<!-- machine: loop; files: outsourcerer.sh lib/loop_meta.sh; start: running; final: success; derived: interrupted -->

| From | Event | To | Code |
|---|---|---|---|
| running | the check passes | success | `cmd_loop` |
| running | delegate asks for a human, same failure twice, or the check could not run | blocked | `cmd_loop` |
| running | attempts used up | max_turns | `cmd_loop` |
| running | time used up (looked at between attempts) | max_time | `cmd_loop` |
| running | the next attempt needs a paid yes | needs-approval | `_osrc_loop_needs_approval` |
| running | its process is gone | interrupted | `_loop_state` |
| blocked | `loop resume` | running | `_loop_claim` |
| max_turns | `loop resume --max N` | running | `_loop_claim` |
| max_time | `loop resume` | running | `_loop_claim` |
| needs-approval | `loop resume --spend-ok` | running | `_loop_claim` |
| interrupted | `loop resume`: runs the attempt that got no verdict again | running | `_loop_claim` |

- One runner at a time: `_loop_claim` refuses while the process that holds the loop lives.
- `loop escalate` shares the states but cannot be resumed: its rung is not saved. Start a new one.

## Verdict

What a check says about the lane and model that did the work. Rows: `$OSRC_HOME/outcomes-YYYYMM.jsonl`,
last one per job in `$OSRC_JOBS/<id>/verdict`. `advise` reads the newest verdict per run.

<!-- machine: verdict; files: lib/verdict.sh; start: none; final: ; derived: none -->

| From | Event | To | Code |
|---|---|---|---|
| none | the check passes | passed | `_verdict_job` |
| none | the check fails | failed | `_verdict_job` |
| none | timeout, missing tool, full disk or a killed check | blocked | `_verdict_outcome` |
| failed | same head, now passes | passed | `_verdict_job` |
| blocked | same head, now passes | passed | `_verdict_job` |
| blocked | same head, now fails | failed | `_verdict_job` |
| passed | same head, now fails | failed | `_verdict_job` |

- `blocked` never counts for or against a worker.
- No row at all for: a different head (later commits are not this worker's), a pass the gate refused, a dry
  run, or a run whose real lane and model are unknown.

## Plan task

State: `$OSRC_HOME/plans/<plan>/tasks/<tid>.json`. Every change goes through `_task_update` under the plan lock.

<!-- machine: task; files: factory-tasks.sh factory-flow.sh factory-land.sh lib/factory-parallel.sh; start: todo; final: done -->

| From | Event | To | Code |
|---|---|---|---|
| todo | claimed for launch | running | `_task_claim_locked` |
| todo | needs a person first, or `task hold` | held | `_task_claim_locked` |
| todo | a question answered by its default | done | `_ff_dispatch` |
| held | `task release --answer`, or the default at its deadline | todo | `_ff_apply_defaults` |
| held | the answer is the result | done | `_task_cli_release` |
| running | the job finished | verifying | `_ff_reconcile` |
| running | the job asks something, or two jobs match one attempt | held | `_ff_hold` |
| running | the launch failed, or no retries left | failed | `_ff_fail_or_retry` |
| running | failed with retries left, or its launcher died | todo | `_ff_fail_or_retry` |
| verifying | the check passes | done | `_ff_verify` |
| verifying | the check fails with retries left | todo | `_ff_verify` |
| verifying | the check fails, no retries left | failed | `_ff_fail_or_retry` |
| verifying | the check needs a person | held | `_ff_hold` |
| failed | `task retry` | todo | `_task_cli_retry` |
| failed | `task done` runs the check again | verifying | `_task_cli_done` |
| running | `task cancel` (any state but done) | canceled | `_task_cli_cancel` |
| canceled | `task retry` | todo | `_task_cli_retry` |

- A dead checker: `verifying` keeps its owner's pid and start time; `_ff_reconcile` takes it over once that
  process is gone or the claim is stale.
- `done` is reopened only for a review whose build moved to a new revision (`_ff_reconcile`).

## Review item

State: `$OSRC_HOME/review/items/<lane>-<sha7>.json`. One in flight, ever.

<!-- machine: review; files: lib/review.sh; start: queued; final: closed superseded dropped -->

| From | Event | To | Code |
|---|---|---|---|
| queued | `review next`, the reviewer is idle | inflight | `cmd_review` |
| queued | the lane pushed a newer head | superseded | `_osrc_review_supersede` |
| queued | the head already merged | closed | `_osrc_review_item_merged` |
| queued | `review drop` | dropped | `cmd_review` |
| inflight | a readable verdict on the whole change | verdict | `_osrc_review_ingest` |
| inflight | MERGE on part of the change: a full round is due | queued | `_osrc_review_ingest` |
| inflight | two unreadable verdicts | needs-you | `_osrc_review_ingest` |
| inflight | the reviewer is gone: `review rotate`, then `review requeue --force` | queued | `cmd_review` |
| needs-you | `review requeue` | queued | `cmd_review` |
| needs-you | the lane pushed a newer head | superseded | `_osrc_review_supersede` |
| verdict | `review requeue`, or a MERGE that covered only part | queued | `_osrc_review_ingest` |

- A push while `inflight` or `verdict` marks the item `stale`, so an old MERGE never counts for a new head.

## Remote lane

Work Outsourcerer cannot attach to. Record: `$OSRC_HOME/remote/<id>.json`. The state is always worked out from
that record, without the network.

<!-- machine: lane; files: lib/remote.sh; start: live; final: done gone -->

| From | Event | To | Code |
|---|---|---|---|
| live | the tip is READY and its check passed | ready | `_osrc_remote_state_rec` |
| live | branch deleted, failing check, or a failing result | failed | `_osrc_remote_state_rec` |
| ready | a push that is not READY, CHANGES, or sent back for proof | live | `_osrc_remote_state_rec` |
| ready | MERGE or BLOCK, or the head already landed | done | `_osrc_remote_state_rec` |
| failed | a new push | live | `_osrc_remote_state_rec` |
| ready | `lane rm` | gone | `osrc_remote_state` |

## Not tabulated yet

Listed so nobody takes this map for complete. Tabulate one when you change it.

- `lib/disk_policy.sh`, `lib/cleanup.sh`: disk claims and what cleanup may delete.
- `lib/limits.sh`: plan limits and parked lanes.
- `lib/screen.sh`: what a live screen shows (idle, working, approval, question).
- `lib/send.sh`: delivery of a message to a session.
- Landing steps in `factory-land.sh`, proof rounds in `lib/proof.sh`, sessions and their obligations and wake
  queue in `outsourcerer.sh`, cloud starts in `lib/cloudrun.sh`, leases in `lib/lease.sh`.

## Open gaps

| Gap | Effect | Status |
|---|---|---|
| A killed loop can leave its delegate running for a while | a quick resume may share the checkout with it; `--worktree` does not help, it is the same worktree | open |
| `loop escalate` cannot be resumed | a killed or blocked ladder starts over | open, by design so far |
