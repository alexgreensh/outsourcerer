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
sent job:        offered -> accepted -> running -> done        (here; `unknown` while it cannot ask)
                     |  one request, one answer     ^
hosted job:      absent -> accepted -> running -> done         (on the other computer)
```

## Condition wait

Each owner and key has one target in `$OSRC_HOME/waitfor/`. The creation check
counts. A terminal result stays available until the owner cancels the key.

<!-- machine: waitfor; files: lib/waitfor.py; start: waiting; final: fired gave-up canceled -->

| From | Event | To | Code |
|---|---|---|---|
| waiting | First sample, mismatch, timeout or failed check with retries left | waiting | `_sv_observe_waitfor` |
| waiting | Supervisor restarts, resume with the saved count and baseline | waiting | `_sv_observe_waitfor` |
| waiting | Exit matches or stdout changes | fired | `_sv_observe_waitfor` |
| waiting | Budget used up or state unreadable | gave-up | `_sv_observe_waitfor` |
| waiting | Owner cancels | canceled | `cmd_waitfor` |
| fired | Owner clears key | canceled | `cmd_waitfor` |
| gave-up | Owner clears key | canceled | `cmd_waitfor` |
## Mission Control questions

Each question lives in `hub/decisions/<session>.json`. Snoozing leaves the
question unanswered. Readers show it again at the deadline even after a restart.

<!-- machine: card; files: lib/hub_cards.py; start: wait; final: done; derived: snoozed -->

| From | Event | To | Code |
|---|---|---|---|
| wait | post, refresh a repeat or retry a failed write | wait | `cmd_hub_report` |
| wait | snooze until a time or event | snoozed | `cmd_hub_cards` |
| snoozed | timeout, event or cancel snooze | wait | `cmd_hub_cards` |
| snoozed | failed change, retry or give feedback | snoozed | `cmd_hub_cards` |
| wait | close question | done | `cmd_hub_report` |
| snoozed | close question | done | `cmd_hub_report` |
| done | resume with a near repeat within five minutes | wait | `cmd_hub_report` |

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

## Heavy admission

Each `heavy run` holds its place by process ID and start time. The command takes over that
process. The next queue read reclaims finished or abandoned places. A quiet reservation
has a deadline and survives the session that asked for it.

<!-- machine: admission; files: lib/admit.sh; start: absent; final: absent; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | join in arrival order | waiting | `_osrc_admit_step` |
| waiting | earlier request, quiet time or insufficient room, retry | waiting | `_osrc_admit_step` |
| waiting | at the front with room | running | `_osrc_admit_step` |
| waiting | canceled, loop lock timeout or waiter died | absent | `_osrc_admit_step` |
| running | exit, failed launch, signal or dead holder | absent | `_osrc_admit_step` |
| absent | reserve quiet time | quiet | `_osrc_admit_step` |
| quiet | extend deadline | quiet | `_osrc_admit_step` |
| quiet | deadline expires or resume, waiters retry | absent | `_osrc_admit_step` |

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

<!-- machine: task; files: factory-tasks.sh factory-flow.sh factory-land.sh lib/factory-parallel.sh lib/rules.sh; start: todo; final: done -->

| From | Event | To | Code |
|---|---|---|---|
| todo | claimed for launch | running | `_task_claim_locked` |
| todo | needs a person first, or `task hold` | held | `_task_claim_locked` |
| todo | a question answered by its default | done | `_ff_dispatch` |
| held | Deadline default unless explicitly marked person-only | todo | `_ff_apply_defaults` |
| held | Terminal answer, registered orchestrator relaying a person, or agent on ordinary holds | todo | `_task_cli_release` |
| held | Invalid relay, incomplete risk setup, or agent or deadline on explicit person-only hold | held | `_rules_transition` |
| todo | approved rule answers a new hold | todo | `_rules_transition` |
| todo | undo receipt before dispatch | held | `_rules_undo` |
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
| canceled | retry with unanswered explicit risk | held | `_task_cli_retry` |
| failed | retry with unanswered explicit risk | held | `_task_cli_retry` |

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

## Sent job

A job this computer sent to another one. Record: `$OSRC_HOME/machines/jobs/<id>.json`. `known` keeps the last
state the other side confirmed; answers that arrive late never move it back. **Only `refused` or `canceled` means
the work may run somewhere else.** `bg --on` saves the destination before sending. A finished job
stays unknown here until its branch arrives and Git verifies its head and base.

<!-- machine: sent; files: lib/machine.sh; start: offered; final: refused done failed blocked canceled -->

| From | Event | To | Code |
|---|---|---|---|
| offered | the other computer saved the job | accepted | `_machine_apply` |
| offered | no answer, or an answer that makes no sense | unknown | `_machine_unsure` |
| offered | withdrawn before it arrived: the id is reserved there, so a late offer is refused | refused | `_machine_reclaim` |
| accepted | a worker started | running | `_machine_apply` |
| accepted | no answer | unknown | `_machine_unsure` |
| accepted | `cancel` before a worker started | canceled | `_machine_cancel` |
| running | no answer | unknown | `_machine_unsure` |
| running | finished | done | `_machine_apply` |
| running | result transfer interrupted or invalid | unknown | `_machine_unsure` |
| running | the worker failed | failed | `_machine_apply` |
| running | the worker needs a person | blocked | `_machine_apply` |
| running | `cancel` | canceling | `_machine_cancel` |
| canceling | the worker stopped | canceled | `_machine_apply` |
| canceling | the worker finished first | done | `_machine_apply` |
| canceling | no answer | unknown | `_machine_unsure` |
| unknown | asked again: an unconfirmed offer or cancel is sent again | accepted | `_machine_sync` |
| unknown | asked again: it runs | running | `_machine_sync` |
| unknown | asked again: it ended | done | `_machine_sync` |
| unknown | still silent | unknown | `_machine_sync` |
| unknown | cancel confirmed | canceled | `_machine_cancel` |
| unknown | cancel in progress | canceling | `_machine_sync` |
| unknown | worker failed | failed | `_machine_sync` |
| unknown | needs a person | blocked | `_machine_sync` |
| unknown | withdrawn, and it never arrived | refused | `_machine_reclaim` |

## Hosted job

The same job on the computer that runs it. Record: `$OSRC_HOME/machine-host/jobs/<id>.json`, created in one step,
so two offers, or an offer and a withdrawal, cannot both win. An unreadable record is an error, never `absent`.

<!-- machine: hosted; files: lib/machine-host.sh; start: absent; final: refused done failed blocked canceled; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | offer | accepted | `_mhost_offer` |
| absent | withdrawal: reserves the id | refused | `_mhost_withdraw` |
| absent | cancel: reserves the id | canceled | `_mhost_cancel` |
| accepted | one worker takes it | running | `_mhost_start` |
| accepted | logged-in worker never claimed it before the deadline | failed | `_mhost_expire` |
| accepted | cancel | canceled | `_mhost_cancel` |
| running | finished | done | `_mhost_end` |
| running | failed | failed | `_mhost_end` |
| running | launcher died, resume tracking the linked background job | running | `_mhost_reconcile` |
| running | launcher or background job died without a result | failed | `_mhost_reconcile` |
| running | needs a person | blocked | `_mhost_end` |
| running | cancel | canceling | `_mhost_cancel` |
| canceling | the worker stopped | canceled | `_mhost_end` |
| canceling | the worker finished first | done | `_mhost_end` |
| canceling | linked job failed before cancellation | failed | `_mhost_end` |
| canceling | linked job blocked before cancellation | blocked | `_mhost_end` |

## Folder claim

Claims and requested build folders start with a pending condition. An already
ended owner, existing tag, elapsed deadline or already idle tree is refused
without replacing a claim. All transitions leave the folder in place.

A merge requires the branch tip in the base. The claim remembers the latest
tip seen outside the base, at registration or during a check. Later tips must
descend from it. Without that observation, only a new tip off the base's
first-parent chain proves a merge. A fast-forward between checks looks like
an update from the base. Use `disk release` for that case or a squash merge.

Checks read live records first. Before job gc or registry compaction drops
an end, it archives the result. A failed archive write stops that removal.
An unreadable journal skips trimming for the pass. Unknown session ends stay
in the registry. Only manual release persists across changes to the evidence.

<!-- machine: folder; files: lib/disk_sweep.py; start: claimed; final: ended -->

| From | Event | To | Code |
|---|---|---|---|
| claimed | Record the first claim or renew it | claimed | `register` |
| claimed | Allocate a build folder on request | claimed | `build_dir` |
| claimed | Branch still at its already merged starting tip | claimed | `git_end` |
| claimed | Save a new tip outside the base, including after unrelated base commits | claimed | `current` |
| claimed | Branch deleted, rewritten or indistinguishable from a base update | kept | `check` |
| claimed | Observed work reached the base or a side branch merge proves it | ended | `git_end` |
| claimed | Condition still pending | claimed | `check` |
| claimed | Condition met, including a canceled job | ended | `check` |
| claimed | Check fails, times out or folder changes identity | kept | `check` |
| claimed | A renewal, release or another check changed the journal | kept | `current` |
| kept | Retry after interruption, evidence still missing | kept | `check` |
| kept | Resume with a pending condition | claimed | `check` |
| kept | Retry confirms the condition | ended | `check` |
| claimed | Release by hand | ended | `release` |
| kept | Release the original folder by hand | ended | `release` |
| ended | Renew with a new reason and condition | claimed | `claim` |
| ended | Archived job or session end still applies | ended | `archived_end` |
| ended | Activity resumes or the condition no longer holds | claimed | `check` |
| ended | Lost evidence or changed folder | kept | `check` |

## Disk inventory

Each scan starts fresh. Only watch roots, claims and measurements persist.
Cancel leaves the last complete snapshot available. Retry with `disk scan`.
No result grants permission to remove a folder.

Missing watches appear in `gone_watched` and hold nothing. A replacement
holds its subtree until verified with `disk watch ROOT` or forgotten with
`disk unwatch ROOT`. Unwatch appends to the watch log even for a missing
path. Claims and the keep list remain in force.

<!-- machine: inventory; files: lib/disk_scan.py; start: found; final: candidate kept review unclaimed -->

| From | Event | To | Code |
|---|---|---|---|
| found | No claim, list only | unclaimed | `inspect_folder` |
| found | Replaced watch, matching damaged record, unreadable keep list, active use or failed check | kept | `inspect_folder` |
| found | Checkout output with tracked files, incomplete ignore evidence or a nested repository | kept | `inspect_folder` |
| found | Special files or over 10,000 entries or 0.2 seconds to verify inactivity | review | `inspect_folder` |
| found | Marked output, own ended claim, quiet for at least 1 hour, no open files, Git checks pass where applicable | candidate | `inspect_folder` |
| unclaimed | Adopt under a watched root and rescan | found | `adopt` |
| kept | Retry after failure, timeout or renewal | found | `inspect_folder` |
| review | Retry on scan or check a large claimed folder in full during sweep | found | `inspect_folder` |
| candidate | Recheck on the next scan | found | `inspect_folder` |

## Disk sweep

The switch belongs to one state home. Only an explicit interactive opt-in
enables heartbeat passes. Preview never advances the cursor or resumes an intent.
Off stops admission immediately. A crash before intent leaves nothing to recover.
After intent, the next enabled pass checks both names under the claim lock.
The detached worker budgets 25 seconds and 3 slots. It stops after the
first large folder. Hard links share data across names. Symlinks are
checked and unlinked by their own identity. Neither blocks recovery.

<!-- machine: sweep; files: lib/disk_pass.py; start: off; final: off removed kept interrupted -->

| From | Event | To | Code |
|---|---|---|---|
| off | Missing or damaged switch, off, renewal, crash or busy machine | off | `switch` |
| off | Person enables this home | on | `configure` |
| on | Off or invalid switch | off | `switch` |
| on | Busy, another pass, renewal or crash before selection, retry next beat | on | `run_pass` |
| on | No intent and original gone (report once, retain journal) or active job, session or date, skip without a slot | on | `run_pass` |
| on | Select next claim, up to 300,000 entries | checking | `inspect_claim` |
| on | Unfinished intent found | interrupted | `recover` |
| checking | Off, busy, timeout, waiting renewal, special file or incomplete open-file check | kept | `inspect_claim` |
| checking | Crash before intent, retry from cursor | on | `run_pass` |
| checking | Candidate verified under lock and intent saved | moving | `move` |
| moving | Off, busy, renewal or mismatch, restore only to a vacant name | kept | `restore` |
| moving | Crash, timeout or restore conflict | interrupted | `recover` |
| moving | Moved identity and open files checked again | removing | `finish` |
| removing | Off, crash, renewal, busy, permission error or timeout, save remainder | interrupted | `finish` |
| removing | Directory gone and receipt logged | removed | `receipt` |
| interrupted | Off, crash, busy or timeout, leave intent alone | interrupted | `recover` |
| interrupted | Original intact, forget intent and retry later | on | `recover` |
| interrupted | Renewal or ambiguous identity, keep and report | kept | `recover` |
| interrupted | Verified private directory and unchanged claim, resume | removing | `finish` |
| interrupted | Removal complete, reconcile receipt once | removed | `receipt` |
| kept | Off or damaged switch | off | `switch` |
| kept | Renewal, crash, busy or next pass, recheck from scratch | on | `run_pass` |
| removed | Off or damaged switch | off | `switch` |
| removed | Renewal, crash, busy or next pass, never reuse a verdict | on | `run_pass` |

## Not tabulated yet

Listed so nobody takes this map for complete. Tabulate one when you change it.

- `lib/disk_policy.sh`, `lib/cleanup.sh`: pause records and what cleanup may delete.
- `lib/limits.sh`: plan limits and parked lanes.
- `lib/screen.sh`: what a live screen shows (idle, working, approval, question).
- `lib/send.sh`: delivery of a message to a session.
- Landing steps in `factory-land.sh`, proof rounds in `lib/proof.sh`, sessions and their obligations and wake
  queue in `outsourcerer.sh`, cloud starts in `lib/cloudrun.sh`, leases in `lib/lease.sh`.

## Default proof observations

Each hand-in records what enforcement would have done for that head. Observations
never spend proof rounds. A retry keeps the earlier evidence for the report.

<!-- machine: observation; files: lib/proof_observe.py; start: pending; final: passed flagged; derived: pending -->

| From | Event | To | Function |
|---|---|---|---|
| pending | checks pass on the exact head | passed | `osrc_proof_observe` |
| pending | missing evidence, failure, timeout or cancelled check | flagged | `osrc_proof_observe` |
| pending | interrupted before recording, resume or retry | pending | `osrc_proof_observe` |

## Settled answers and review guards

Only an explicit `paid`, `money`, `irreversible`, `delete`, `access`, `publish` or `public` risk
requires a person. Risk words and nonlocal delivery only exclude learning and matching.
For all personal rule changes, a registered orchestrator can relay the person's words.
Refused relays leave the rule unchanged. A successful relay records the session and quote.

<!-- machine: rules; files: lib/rules.py; start: learning; final:  -->

| From | Event | To | Function |
|---|---|---|---|
| learning | Two matching personal answers | draft | `_rules` |
| learning | Two distinct reviews report the same finding | observe | `_rules` |
| draft | Different personal answer, start over | learning | `_rules` |
| draft | Person accepts in terminal or through registered orchestrator | active | `cmd_rules` |
| draft | Invalid relay or canceled confirmation, retry with same ID | draft | `cmd_rules` |
| draft | Cancel by deleting | deleted | `cmd_rules` |
| active | Matching safe hold, save receipt | active | `_rules` |
| active | Different personal answer, start over | learning | `_rules` |
| active | Pause or undo, restore hold on undo before work starts | draft | `cmd_rules` |
| active | Delete | deleted | `cmd_rules` |
| observe | Person refines the literal | observe | `cmd_rules` |
| observe | Person enables enforcement | enforce | `cmd_rules` |
| enforce | Person pauses enforcement | observe | `cmd_rules` |
| observe | Delete | deleted | `cmd_rules` |
| enforce | Delete | deleted | `cmd_rules` |
| deleted | Ignore matches for 30 days | deleted | `_rules` |
| deleted | Resume learning on fresh evidence after 30 days | learning | `_rules` |
| learning | Failure or lock timeout, retry on next answer or review | learning | `_rules` |

## Open gaps

| Gap | Effect | Status |
|---|---|---|
| A killed loop can leave its delegate running for a while | a quick resume may share the checkout with it; `--worktree` does not help, it is the same worktree | open |
| `loop escalate` cannot be resumed | a killed or blocked ladder starts over | open, by design so far |
| A hosted worker that dies leaves its job `running` or `canceling` there | the sender waits for an ending that never comes | open: the worker must tie the record to its bg job before `--on` ships |
| A job the other computer accepted and then lost the record of | stays `unknown`; `cancel` closes it, but cannot prove nothing still runs there | open |
