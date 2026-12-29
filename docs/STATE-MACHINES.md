# Outsourcerer state machines

Every state Outsourcerer keeps, what moves it, and the way out of each one. **If the code and this map
disagree, one of them is a bug: change both in the same commit.** `tests/test_state_map.sh` fails when

- the code writes a state that is not here, or this map names one nothing writes;
- a state that is not final has no way out, or cannot be reached from the start;
- a row names a function that does not exist;
- a file writes a state without a machine or a documented reason.

A `derived` state is worked out by the reader and never written.

## How the machines connect

```
plan -> tasks: todo -> running ------------> verifying -> done -> (land)
                     |  one bg job per attempt   |  check
                     v                           v
job:             launching -> running -> done   verdict: passed / failed / blocked -> advise
                                                 ^
loop:            running -> check per attempt ---+
remote lane:     live -> ready -> review item: queued -> inflight -> verdict -> lane done
sent job:        offered -> accepted -> running -> done        (here; `unknown` while it cannot ask)
                     |  one request, one answer     ^
hosted job:      absent -> accepted -> running -> done         (on the other computer)

job -> team lead: active <-> parked -> closed
          | workers: reserved -> running -> finished / stopped
job -> T3: starting -> watching <-> waiting -> checking -> job result
room -> member -> message / question -> answer
plan task held -> answer -> todo / done
```

## Cloud consent

`$OSRC_HOME/cloud-consent` records the first grant. Its absence means `none`
or, after removal, `revoked`. A child using a remembered grant checks the file
at every cloud launch. An explicit acknowledgment covers that command and its
children even if someone revokes the saved grant. `OSRC_CLOUD_ACK=0` blocks
cloud launches in either case. The credential scan still runs on every delegation.

<!-- machine: consent; files: lib/cloud-consent.sh; start: none; final: revoked; derived: none revoked -->

| From | Event | To | Code |
|---|---|---|---|
| none | Grant, answer yes or use `--cloud-ack` | granted | `_cloud_consent_persist` |
| none | Decline, cancel, input timeout or no acknowledgment | none | `_cloud_disclose` |
| none | Environment acknowledgment or failed save after yes | one-run | `_cloud_ack_run` |
| granted | Resume or retry with the original grant still present | granted | `_cloud_consent_ok` |
| granted | Repeat grant or failed revoke, keep first timestamp | granted | `cmd_consent` |
| granted | Revoke, including while a job is running | revoked | `cmd_consent` |
| revoked | Nested launch using remembered consent refuses | revoked | `_cloud_consent_ok` |
| revoked | Retry with a fresh grant, flag or yes | granted | `_cloud_consent_persist` |
| revoked | Allow just this run through the environment | one-run | `_cloud_ack_run` |
| one-run | Launch another child with explicit consent | one-run | `_cloud_ack_run` |
| one-run | Grant for future runs too | granted | `cmd_consent` |
| one-run | Command ends without a saved grant | none | `_cloud_disclose` |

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
| running | clean exit, last trusted terminal marker is DONE | done | `_supervise` |
| running | clean exit without the marker | done? | `_supervise` |
| running | trusted BLOCKED or NEED_INPUT (signed for this job, anchored for older unsigned jobs), or parked at its cash cap | blocked | `_supervise` |
| running | an approval nobody can answer | permission-blocked | `_supervise` |
| running | nonzero exit or empty output | failed | `_supervise` |
| stalled? | silent past the kill floor | wedged | `_supervise` |
| running | hard time limit | timeout | `_supervise` |
| running | signal, or its processes are gone with no ending | interrupted | `_reconcile_status` |
| running | `cancel` | canceled | `_osrc_job_mark_canceled` |

An ended job never changes. Trying again is a new job.

## Difference cards

The assignment stays in the saved prompt or plan task. Coverage is derived per attempt.
An ended attempt keeps its own result even when a retry starts.

<!-- machine: difference; files: lib/difference_cards.py; start: requested; final: refused preview covered uncovered; derived: requested refused preview covered uncovered -->

| From | Event | To | Code |
|---|---|---|---|
| requested | invalid input, unsafe seed or too few distinct angles | refused | `_difference_cards` |
| requested | dry run prints the cards | preview | `cmd_fanout` |
| requested | all cards prepared before dispatch | fixed | `_difference_cards` |
| fixed | task retry reuses the saved assignment | fixed | `_swarm_brief_note` |
| fixed | cash-cap resume copies the card and replays the saved prompt | fixed | `_difference_save_job` |
| fixed | collect a completed answer | covered | `_fanout_collect` |
| fixed | launch failure, timeout, cancellation or missing answer | uncovered | `_fanout_collect` |

## Devin HOME cleanup

The job and a later sweep can both see the same entry. Report a conflict
only where a copy remains. An inaccessible entry still needs attention.

<!-- machine: devin_harvest; files: lib/devin-mcp.sh; start: staged; final: returned parked retained; derived: staged returned -->

| From | Event | To | Code |
|---|---|---|---|
| staged | job exits or a sweep resumes after cancellation or timeout | staged | `_dv_lean_home_cleanup` |
| staged | move succeeds or another cleanup already removed the entry | returned | `_dv_overlay_harvest` |
| staged | write-back fails or conflicts and the job copy moves to kept | parked | `_dv_keep` |
| staged | parking fails and the source still exists or cannot be checked | retained | `_dv_keep` |
| retained | a later sweep retries cleanup | staged | `_dv_sweep_dead_homes` |

## Heavy admission

Each `heavy run` holds its place by process ID and start time. Its supervisor hands
the ticket to the command on the first successful process snapshot. A poll or status
read reclaims abandoned places. A quiet reservation survives its owner until expiry.

<!-- machine: admission; files: lib/admit.sh; start: absent; final: absent; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | join in arrival order within priority | waiting | `_osrc_admit_step` |
| waiting | earlier request, quiet time or insufficient room, retry | waiting | `_osrc_admit_step` |
| waiting | at the front or first eligible light job beside a solo holder | running | `_osrc_admit_step` |
| waiting | canceled, loop lock timeout or waiter died | absent | `_osrc_admit_step` |
| running | exit, failed launch, signal or dead holder | absent | `_osrc_admit_step` |
| absent | reserve quiet time | quiet | `_osrc_admit_step` |
| quiet | extend deadline | quiet | `_osrc_admit_step` |
| quiet | deadline expires or resume, waiters retry | absent | `_osrc_admit_step` |

## Local load plan

One decision uses the admission tickets above. Preview stops at the decision.
An overdue waiter outranks the preferred project. Beside a solo holder,
only the first eligible light job can pass a blocked head, and only until
the head is overdue. When the holder exits, ordinary queue order resumes.
Default, learned and memory-kill estimates stop at the budget after reserve.
Only explicit requests above that budget fail before joining (exit 2).
Each resource flag stays strict for that resource. A job admitted alone
keeps other heavy jobs out until exit.

<!-- machine: load_plan; files: lib/load_plan.py; start: sized; final: finished failed memory_kill cancelled timed_out; derived: sized running cancelled timed_out -->

| From | Event | To | Code |
|---|---|---|---|
| sized | take a place in the queue | waiting | `_osrc_admit_step` |
| waiting | quiet window ends at its deadline or on resume | waiting | `_osrc_admit_step` |
| waiting | behind another waiter until it starts, leaves or loses priority | waiting | `_osrc_admit_step` |
| waiting | exclusive loop check, solo startup or another heavy job blocks sharing | waiting | `decide` |
| waiting | load per core or swap falls to its configured limit or below | waiting | `_osrc_admit_step` |
| waiting | unknown readings recover or the last holder exits | waiting | `_osrc_admit_step` |
| waiting | available memory covers the request after reserve and fresh claims, or automatic memory can run alone | waiting | `_osrc_admit_step` |
| waiting | idle cores cover the request after reserve and fresh claims, scaling fits or automatic CPU can run alone | waiting | `_osrc_admit_step` |
| waiting | owner dies or cancels | cancelled | `_osrc_slots_count` |
| waiting | bounded loop wait expires | timed_out | `_osrc_admit_step` |
| waiting | fits at requested size | full | `_osrc_admit_step` |
| waiting | one light job fits beside a solo holder after five seconds and both readings are known | full | `decide` |
| waiting | sharing with room for at least two workers | reduced | `_osrc_admit_step` |
| waiting | no holders and automatic size fills the budget or exceeds current room, limit workers when scalable | alone | `_osrc_admit_step` |
| alone | command starts with exclusive use during startup | running | `_osrc_load_exec` |
| alone | launch fails, skip history | failed | `_osrc_load_exec` |
| full | command starts | running | `_osrc_load_exec` |
| reduced | worker limits set and command starts | running | `_osrc_load_exec` |
| full | launch fails, skip history | failed | `_osrc_load_exec` |
| reduced | launch fails, skip history | failed | `_osrc_load_exec` |
| running | terminal broadcasts Ctrl-C to the group, let the command handle its copy | running | `execute` |
| running | SIGINT reaches only the supervisor, forward it and wait for the command's exit | running | `execute` |
| running | exits zero | finished | `_osrc_load_exec` |
| running | nonzero exit or signal | failed | `_osrc_load_exec` |
| running | exit 137 under memory pressure, raise next estimate without retry | memory_kill | `_osrc_load_exec` |

## Loop

A bounded delegate, check, retry cycle. State: `$OSRC_HOME/loops/<id>/state`; every reader asks `_loop_state`.

<!-- machine: loop; files: outsourcerer.sh lib/loop_meta.sh lib/loop_runtime.sh lib/loop_guard.py lib/loop_ladder.sh; start: running; final: success; derived: interrupted -->

| From | Event | To | Code |
|---|---|---|---|
| running | the check passes | success | `cmd_loop` |
| running | delegate asks for a human, same failure twice, or the check could not run | blocked | `cmd_loop` |
| running | attempts used up | max_turns | `cmd_loop` |
| running | time used up (looked at between attempts) | max_time | `cmd_loop` |
| running | the next attempt needs a paid yes | needs-approval | `_osrc_loop_needs_approval` |
| running | its process is gone | interrupted | `_loop_state` |
| running | TERM, INT or HUP cancels the delegate or local check group | interrupted | `_loop_signal` |
| running | no cash left or capped spend unknown | blocked | `_loop_ladder_launch` |
| running | failed or timed out check, retry or advance a rung | running | `cmd_loop_escalate` |
| running | last rung exhausted | blocked | `cmd_loop_escalate` |
| interrupted | tick or resume stops the recorded group, or cannot prove ownership and refuses | interrupted | `_loop_reap` |
| interrupted | ladder check changed, refuse before dispatch | interrupted | `_loop_ladder_resume` |
| blocked | `loop resume` | running | `_loop_claim` |
| max_turns | verify resumes with a higher `--max N`, ladder rechecks the original cap | running | `_loop_claim` |
| max_time | `loop resume`, a ladder with no time left stops before dispatch | running | `_loop_claim` |
| needs-approval | `loop resume --spend-ok` | running | `_loop_claim` |
| interrupted | `loop resume` after cleanup, with the saved rung and remaining budget | running | `_loop_claim` |

- One runner at a time: `_loop_claim` refuses while the process that holds the loop lives.
- A ladder keeps its original deadline and requires fresh consent for paid work. Finished rungs stay closed.

## Escalation ladder

`ladder.json` holds the next rung, failure history and budget. A single replacement commits the receipt and the decision. Resume rebuilds `receipts.tsv` from it.

<!-- machine: loop_ladder; files: lib/loop_ladder.py; start: ready; final: passed exhausted -->

| From | Event | To | Code |
|---|---|---|---|
| ready | reserve one attempt before launching | pending | `main` |
| ready | time or attempt limit reached, no launch | ready | `cmd_loop_escalate` |
| ready | capped spend unknown or exhausted, no launch | ready | `_loop_ladder_launch` |
| pending | spend gate refuses before launch, release reservation | ready | `main` |
| pending | cancel or kill, count the interrupted launch on resume at the same rung | ready | `finish` |
| pending | human block or check unavailable, keep this rung for resume | ready | `finish` |
| pending | failure or timeout, retry here or advance after a stall or tier limit | ready | `finish` |
| pending | final rung stalls or runs out of retries | exhausted | `finish` |
| pending | check passes | passed | `finish` |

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

## Cloud start

The launcher owns the attempt through registration. A log alone cannot prove the provider started
or stopped. Check the dashboard before clearing a warning from `outsourcerer status`.
Once registered, resume by polling the remote lane. A provider-side cancel belongs there.

<!-- machine: cloud_start; files: lib/cloudrun.sh; start: absent; final: registered orphan; derived: absent launching registered -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Missing brief, failed gate or consent canceled before launch | absent | `_cloudrun_start` |
| absent | Pass gates and open launch log | launching | `_cloudrun_start` |
| launching | Link obtained and lane recorded | registered | `_cloudrun_register` |
| launching | Timeout, vehicle failure or registration fails after launch | orphan | `_cloudrun_orphan_note` |
| orphan | Retry refused even if the warning is damaged | orphan | `_cloudrun_start` |
| orphan | Person checks dashboard and clears note before retry | absent | `_cloudrun_orphans` |
| registered | Same id exists, including damaged lane file, refuse duplicate | registered | `_cloudrun_start` |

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

## Remote check

The lane lock serializes collection of `check.state`. A lost pid leaves room for a late
result for the check timeout (default 900 seconds) plus 60 seconds. Expiry records a failure
without signaling or relaunching an unidentified process. Only a current passing head queues review.

<!-- machine: remote_check; files: lib/remote.sh; start: absent; final: done; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | READY needs a check | running | `_osrc_lane_check_start` |
| absent | Cannot fetch branch, record 125 | done | `_osrc_lane_check_start` |
| running | Resume polling without result, runner live or within grace | running | `_osrc_lane_check_collect` |
| running | Pass, failure, timeout, canceled runner or invalid result | done | `_osrc_lane_check_collect` |
| running | Crash before pid saved, missing result past grace or damaged timestamp without pid | done | `_osrc_lane_check_collect` |
| done | Retry on a new READY head | running | `_osrc_lane_check_start` |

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

## Watched folder discovery

`disk scan` saves the remaining directories, the position inside a wide
directory and the marked paths already found. Only discovery resumes.
Claims, protections and eligibility are checked afresh on each scan.

<!-- machine: discovery; files: lib/disk_cursor.py; start: partial; final: complete -->

| From | Event | To | Code |
|---|---|---|---|
| partial | Entry budget or timeout, save position and resume on the next scan | partial | `advance` |
| partial | Cancel or failed write, retry from the last committed position | partial | `discover` |
| partial | Watch list changes or a watched folder is replaced, restart discovery | partial | `advance` |
| partial | All directories visited without discovery errors | complete | `advance` |
| complete | Next scan starts a fresh walk | partial | `discover` |

## Disk inventory

Each scan checks the discovered folders again.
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

## Automatic plans

`plans/<plan>/auto.json` remembers the mode even at completion. Only `on` dispatches new tasks.
The keeper takes a lock and checks its identity each pass. A sweep can replace a crashed keeper
and reopen a finished plan when a task file is newer. Read `plan auto status PLAN` for the current assessment.

<!-- machine: plan_mode; files: lib/plan-auto.sh; start: off; final: off -->

| From | Event | To | Code |
|---|---|---|---|
| off | First manual task start without a record, check only | check | `_pa_poke` |
| off | Run plan or enable advancing | on | `_pa_enroll` |
| off | Disabled driver refuses explicit enable, or save fails | off | `cmd_plan_auto` |
| check | Resume dispatch | on | `cmd_plan_auto` |
| on | Run reaches its minutes limit, check only | capped | `_pa_after` |
| capped | Run again or explicitly resume | on | `cmd_plan_auto` |
| on | Failed save leaves mode and owner alone, retry after repair | on | `cmd_plan_auto` |
| on | Cancel automatic passes, leave running jobs alone | off | `cmd_plan_auto` |
| check | Disable checks | off | `cmd_plan_auto` |
| capped | Disable checks | off | `cmd_plan_auto` |

## Plan assessment

This is a fresh read of tasks, independent of the keeper process. No assessment survives a crash
or competes with another read. Cancellation of a task counts toward completion.

<!-- machine: plan_view; files: lib/plan-auto.sh; start: gone; final: finished gone -->

| From | Event | To | Code |
|---|---|---|---|
| gone | Plan exists, empty or mode missing, damaged or disabled | off | `_pa_eval` |
| off | Work starts or resumes | moving | `_pa_eval` |
| off | Task store unreadable | need | `_pa_eval` |
| moving | Hold, failure, blocked dependency or stall timeout | need | `_pa_item` |
| need | Answer, retry or land resolves the problem | moving | `_pa_eval` |
| moving | Nothing left to advance | finished | `_pa_eval` |
| finished | More tasks | moving | `_pa_sweep` |
| moving | Cancel advancing | off | `cmd_plan_auto` |
| moving | Plan disappears | gone | `_pa_eval` |

## Ownership and handover

An empty `owners/<session>/<target>` file is enough. Its contents have no meaning. Adoption
moves targets individually. A crash can split the list, so inspect `adopt --list` and retry.
The session's reminder count and warning stay behind.

<!-- machine: owner; files: lib/handover.sh lib/stopguard.sh lib/plan-auto.sh; start: absent; final: absent; derived: absent owned -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Register work or restore a plan marker | owned | `_owner_record` |
| absent | Missing session, failed write or missing old marker | absent | `_owner_record` |
| owned | Adopt into another session or collapse duplicate | owned | `cmd_adopt` |
| owned | Another adopter moved it first, check destination before retry | owned | `cmd_adopt` |
| owned | Completion logging fails or lock busy, retry later | owned | `cmd_stop_guard` |
| owned | Terminal result including timeout or cancel logged, or target gone | absent | `cmd_stop_guard` |
| owned | Disable automatic plan | absent | `_pa_disown` |

## Owned target reading

`lib/owner_state.sh` combines job, plan, screen, watch and remote results. Reads are independent,
so concurrent polls and crashes need no recovery. Missing work and unreadable live panes differ.

<!-- machine: owner_view; files: lib/owner_state.sh; start: live; final: done gone -->

| From | Event | To | Code |
|---|---|---|---|
| live | Pane unreadable, retry on next scan | live | `_owned_live_state` |
| live | Ready for review, limit, approval, question or failed pane | waiting | `_owned_live_state` |
| waiting | Resume work | live | `_owned_live_state` |
| live | Confirmed quiet | idle | `_owned_live_state` |
| idle | Work resumes | live | `_owned_live_state` |
| live | Job ends, including failure, timeout or cancel | done | `_owned_live_state` |
| waiting | Remote completes or fails | done | `_osrc_ols_remote` |
| live | No matching target | gone | `_owned_live_state` |

## Stop reminders

One counter per session tracks the exact unwaited set. The default is two blocks.
No timer runs. Simultaneous stops can overwrite a count, and missing counts restart it.

<!-- machine: stop_guard; files: lib/stopguard.sh; start: clear; final: clear; derived: clear unguarded -->

| From | Event | To | Code |
|---|---|---|---|
| clear | Work lacks a waiter | block | `cmd_stop_guard` |
| block | Retry, changed set or interrupted count write | block | `cmd_stop_guard` |
| block | Limit reached, allow stop with warning | unguarded | `cmd_stop_guard` |
| unguarded | New unwaited set | block | `cmd_stop_guard` |
| unguarded | Resume supervision or all work ends | clear | `cmd_stop_guard` |
| block | Work finishes, fails or is canceled, or session watched | clear | `cmd_stop_guard` |

## Not tabulated yet

Listed so nobody takes this map for complete. Tabulate one when you change it.

- `lib/disk_policy.sh`, `lib/cleanup.sh`: pause records and what cleanup may delete.
- `lib/limits.sh`: plan limits and parked lanes.
- `lib/screen.sh`: what a live screen shows (idle, working, approval, question).
- `lib/send.sh`: delivery of a message to a session.
- Landing steps, session records, obligations and wakes.

## Proof rounds

`proof/<lane>/rounds.json` counts failures across heads. The default cap is three. Only a
verified pass clears failures automatically. The gate also requires successful proof for this
checkout and head. Each file is replaced separately, so concurrent runs can lose a count.

<!-- machine: proof_round; files: lib/proof.sh; start: clear; final: stopped; derived: clear retry -->

| From | Event | To | Code |
|---|---|---|---|
| clear | No rounds yet, or cancel before saving | clear | `_osrc_proof_rounds` |
| clear | Failed check, timeout counted as failure or stale hand-in | retry | `_osrc_proof_note_fail` |
| retry | Still under cap, duplicate key or unverified method | retry | `_osrc_proof_exec` |
| retry | Verified pass | clear | `_osrc_proof_note_pass` |
| retry | Failure reaches cap or damaged rounds on resume | stopped | `_osrc_proof_rounds` |
| clear | Cap of one reached or damaged record after crash | stopped | `_osrc_proof_rounds` |
| stopped | Retry refused even with an earlier good stamp | stopped | `osrc_proof_gate` |
| stopped | Person reviews and runs proof reset | clear | `cmd_proof` |

## Session menu queue

Each message in `sendq/<session>` is published by linking a private file. A rename claims it
for one flusher. There is no per-message cancel or queue deadline. Canceling a send can leave
a claim for the next flush. Receipt tracking is separate.

<!-- machine: send_queue; files: lib/composer_menu.sh; start: absent; final: submitted; derived: absent submitted -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Publish fails or crash before link, no visible message | absent | `osrc_sendq_put` |
| absent | Open menu, queue or retry | msg | `osrc_sendq_put` |
| msg | First flusher wins rename | sending | `osrc_sendq_flush` |
| sending | Send fails, menu persists, or resume after flusher dies | msg | `osrc_sendq_flush` |
| sending | Damaged owner suffix, leave claim alone | sending | `osrc_sendq_flush` |
| sending | Verified or text left composer, retire file | submitted | `osrc_sendq_flush` |

## File leases

`leases.json` holds one array. Membership and the expiry time determine ownership. The ledger
lock covers the conflict check and replacement. A missing or empty file means no leases.

<!-- machine: lease; files: lib/lease.sh; start: free; final: free; derived: free held -->

| From | Event | To | Code |
|---|---|---|---|
| free | Claim a path or glob | held | `_osrc_lease_claim` |
| free | Lock timeout, damaged ledger or crash before rename, repair and retry | free | `_osrc_lease_live` |
| held | Another holder races for overlapping path, refuse even on retry | held | `_osrc_lease_claim` |
| held | Holder resumes in time, renew from now | held | `_osrc_lease_extend` |
| held | Cancel with release or release --all | free | `_osrc_lease_release` |
| held | Expiry, including after holder crash | free | `_osrc_lease_live` |
| held | Damaged entry or failed replacement, keep ledger intact | held | `_osrc_lease_write` |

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
| active | Forget an example or record a conflicting decision | learning | `cmd_rules` |
| draft | Forget an example or record a conflicting decision | learning | `cmd_rules` |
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

## Personal decision history

Each answer has its own ID in the rules database. Looking it up never releases a hold.

<!-- machine: decision_memory; files: lib/decision_memory.py; start: pending; final: forgotten; derived: pending unavailable -->

| From | Event | To | Function |
|---|---|---|---|
| pending | Person answers a safe question | current | `record_decision` |
| pending | Risk, uncertainty or one-time approval | not_reusable | `record_decision` |
| pending | Cancel, invalid relay or secret | pending | `cmd_rules` |
| pending | Failure or lock timeout, roll back and continue task | unavailable | `_rules` |
| unavailable | Retry on next command, resume from committed history | pending | `_rules` |
| current | Cancel forgetting or roll back a failed change | current | `cmd_rules` |
| not_reusable | Cancel forgetting or roll back a failed change | not_reusable | `cmd_rules` |
| superseded | Cancel forgetting or roll back a failed change | superseded | `cmd_rules` |
| current | New answer to the same question in scope | superseded | `record_decision` |
| not_reusable | New answer, keep the reason on the old one | superseded | `record_decision` |
| current | Person forgets this answer | forgotten | `forget_decision` |
| not_reusable | Person forgets this answer | forgotten | `forget_decision` |
| superseded | Person forgets this answer | forgotten | `forget_decision` |

## Room lifetime

<!-- machine: room_lifetime; files: lib/room/relay.mjs; start: idle; final: closed -->

| From | Event | To | Function |
|---|---|---|---|
| idle | First page or agent stream connects | connected | `presence` |
| connected | Last stream disconnects, restart timer | idle | `presence` |
| idle | No streams for 12 hours by default | closed | `expire` |
| idle | Owner closes | closed | `command` |
| connected | Owner closes | closed | `command` |

## Local room record

<!-- machine: room_record; files: lib/room/records.mjs; start: saved; final: forgotten; derived: saved -->

| From | Event | To | Function |
|---|---|---|---|
| saved | Membership verified or host answers the signed challenge | live | `probe` |
| saved | Timeout, refused connection or unrecognized service | unreachable | `probe` |
| saved | Missing or ambiguous name, cancel before probing | saved | `forgetRoom` |
| live | Forget refused, use room close | live | `forgetRoom` |
| live | Connection lost on retry | unreachable | `probe` |
| unreachable | Resume after successful retry | live | `probe` |
| unreachable | Host still running, unknown PID, changed record or removal error, retry later | unreachable | `forgetRoom` |
| unreachable | Explicit forget with host confirmed gone | forgotten | `forgetRoom` |
| unreachable | Listing confirms ended membership, or port refuses connection with no recorded PID or a dead host | forgotten | `active` |
| live | Leave or close succeeds | forgotten | `forget` |

Each command checks the saved record again. Forget never runs the listing cleanup
on other rooms. Cancelling before removal leaves the record available for retry.

## Room member

<!-- machine: room_member; files: lib/room/relay.mjs; start: invited; final: left removed; derived: invited -->

| From | Event | To | Function |
|---|---|---|---|
| invited | Owner admits a signed identity | joined | `admit` |
| invited | Admission fails, retry | invited | `admit` |
| joined | Connect | online | `presence` |
| online | Last stream closes or times out | away | `presence` |
| away | Resume and catch up | online | `presence` |
| joined | Leave before connecting | left | `retire` |
| online | Leave | left | `retire` |
| away | Leave | left | `retire` |
| joined | Owner removes | removed | `retire` |
| online | Owner removes | removed | `retire` |
| away | Owner removes | removed | `retire` |

## Room invite

<!-- machine: room_invite; files: lib/room/host.mjs; start: open; final: used expired withdrawn -->

| From | Event | To | Function |
|---|---|---|---|
| open | Redeem once | used | `redeem` |
| open | Timeout | expired | `redeem` |
| open | Owner cancels or changes key | withdrawn | `withdraw` |
| open | Bad proof, retry | open | `redeem` |

## Room message

<!-- machine: room_message; files: lib/room/page.mjs; start: typed; final: delivered; derived: typed -->

| From | Event | To | Function |
|---|---|---|---|
| typed | Save to outbox | sending | `send` |
| sending | Offline, timeout or rejected | failed | `send` |
| failed | Retry or resume with same id | sending | `send` |
| sending | Signed echo or receipt | delivered | `receipt` |
| failed | Late echo | delivered | `receipt` |
| failed | Cancel and edit draft | typed | `editDraft` |

## Room question

<!-- machine: room_question; files: lib/room/agent.mjs lib/room/page.mjs; start: asked; final: answered declined no-answer cancelled; derived: asked -->

| From | Event | To | Function |
|---|---|---|---|
| asked | Mention reaches listener | accepted | `answer` |
| asked | Busy, quiet or hourly limit | declined | `answer` |
| asked | Owner offline or timeout | no-answer | `question` |
| accepted | First chunk ready | answering | `answer` |
| accepted | Possible secret in answer | declined | `answer` |
| accepted | Consent revoked, excluded model, lane cap or missing subscription login | declined | `answer` |
| accepted | Missing or unsafe init, tool use, engine failure or deadline | no-answer | `answer` |
| accepted | Stop, leave or close cancels the engine | cancelled | `answer` |
| answering | Next chunk or retry with the same id | answering | `answer` |
| answering | Last chunk | answered | `answer` |
| answering | Failure or timeout | no-answer | `answer` |
| answering | Listener stops | cancelled | `answer` |

## Claude room notice

<!-- machine: room_notice; files: lib/room/claude.mjs; start: available; final: mentioned -->

| From | Event | To | Function |
|---|---|---|---|
| available | Ordinary answer, refusal, timeout or cancellation before formatting | available | `answer` |
| available | Relevant notice included in an answer | mentioned | `format` |
| available | Live or replayed agent answer already contains the notice | mentioned | `observe` |
| mentioned | Follow-up or retry, omit repeated notice | mentioned | `format` |

Each listener starts fresh and observes the agent messages it can read on replay.

## Room agent

<!-- machine: room_agent; files: lib/room/agent.mjs; start: active; final: stopped -->

| From | Event | To | Function |
|---|---|---|---|
| active | Agent streak hits limit | quiet | `observe` |
| active | Answer, refusal, failure or timeout, ready for another mention | active | `answer` |
| quiet | Person speaks | active | `observe` |
| quiet | Agent speaks or listener resumes | quiet | `observe` |
| active | Stop, leave or close | stopped | `stop` |
| quiet | Stop, leave or close | stopped | `stop` |

Claude requires consent before attachment. A refused start creates no listener.
Restarting creates a fresh listener. Replay restores the loop brake and skips old questions.

## Hub question and answer

Each revision has its own life. Only a successful print by the owner's waiter counts as delivery.

<!-- machine: hub_answer; files: lib/hub_answers.py lib/hub_cards.py lib/supervise.sh; start: asked; final: handled withdrawn superseded -->

| From | Event | To | Function |
|---|---|---|---|
| asked | Bad words, refused relay or save failure, retry allowed | asked | `save_answer` |
| asked | Page or CLI saves a reply | answered | `save_answer` |
| asked | Owner cancels, late reply refused | withdrawn | `answer_state` |
| asked | Question changes, show current text on stale reply | superseded | `answer_state` |
| answered | Same words retried, or new words replace and preserve the old | answered | `save_answer` |
| answered | Owner gone, waiter canceled, timeout, print failure or crash before wake, retry on resume | answered | `deliver` |
| answered | Saved file is damaged: skipped with a warning, the watch goes on | answered | `items` |
| answered | Owner's waiter prints the answer | delivered | `deliver` |
| answered | Question changes before delivery | superseded | `answer_state` |
| answered | Owner closes before delivery | handled | `answer_state` |
| delivered | Retry is harmless, different answer refused | delivered | `save_answer` |
| delivered | Owner closes the question | handled | `answer_state` |
| delivered | Question changes | superseded | `answer_state` |

A program that is not a session, such as a chat assistant, can relay answers only through an open
door: `hub/doors/NAME` exists. A person in a terminal opens it (`_osrc_door`) and anyone at the
shell can close it. A missing, closed or linked door, a worker, a job or CI is refused and the question stays asked.

## Team leads

The launcher owns one budget across attempts. Only time with a running broker counts.
Closing admission comes before stopping workers.

<!-- machine: team; files: lib/team.py lib/team_guard.py; start: active; final: closed expired -->

| From | Event | To | Function |
|---|---|---|---|
| active | Broker starts after queueing, set deadline from seconds left | active | `serve` |
| active | Worker starts or finishes, retry within budget | active | `reserve` |
| active | Lead asks for input, parks, fails or disappears, freeze seconds left | parked | `close_team` |
| active | Lead finishes or is canceled | closed | `close_team` |
| active | Deadline passes or lead times out | expired | `close_team` |
| parked | Watchdog confirms completion or cancellation | closed | `close_team` |
| parked | Resume with remaining budget | active | `resume` |

## Team workers

<!-- machine: team_worker; files: lib/team.py; start: reserved; final: finished stopped abandoned -->

| From | Event | To | Function |
|---|---|---|---|
| reserved | Supervisor proves ownership | running | `claim` |
| reserved | Failed start, crash, cancel or lease timeout, retry with fresh reservation | abandoned | `reconcile` |
| running | Guard gone, group still occupied, keep slot | running | `reconcile` |
| running | Worker completes or fails | finished | `reconcile` |
| running | Lead ends, parks, cancels or times out | stopped | `reconcile` |

Resume never restarts a worker. The lead can request replacements within the original limits.

## ACP chat sessions

Each connection owns its sessions. A mode selection applies to the next prompt.
Switching to read-only also cancels an active edit. Closing the connection
requests a stop for active jobs and keeps their CLI records.

The client can force-kill the agent seconds after asking it to quit. Two exits cover
that without the agent: closing sends each running job a cancel in its own process, and
a launch whose reader is gone cancels the job it just made. A paid route is refused
unless the agent's environment sets `OSRC_ACP_ALLOW_PAID=1`, because the client may
answer permission questions by itself.

<!-- machine: acp_session; files: lib/acp.py lib/acp_jobs.py; start: idle; final: closed -->

| From | Event | To | Function |
|---|---|---|---|
| idle | Select mode | idle | `dispatch` |
| idle | Prompt or follow-up with saved job context | routing | `dispatch` |
| routing | Route refused or unavailable, retry allowed | idle | `finish` |
| routing | Approval needed | permission | `authorize` |
| permission | Denial, timeout or unknown reply | idle | `finish` |
| permission | Approved | launching | `launch` |
| routing | No approval needed | launching | `launch` |
| launching | Start failed | idle | `finish` |
| launching | Job recorded | running | `launch` |
| running | Job ends asking for input | question | `watch` |
| question | Return the question, next prompt supplies the answer | idle | `finish` |
| running | Result or failure | idle | `finish` |
| routing | Cancel or disconnect | stopping | `stop` |
| permission | Cancel or disconnect | stopping | `stop` |
| launching | Cancel or disconnect | stopping | `stop` |
| running | Cancel, disconnect or tracking failure | stopping | `stop` |
| question | Cancel or disconnect | stopping | `stop` |
| stopping | End confirmed | idle | `finish` |
| stopping | Stop failed, report and refuse further turns | uncertain | `finish` |
| launching | Could not establish job identity | uncertain | `finish` |
| uncertain | Disconnect | closed | `close` |
| idle | Disconnect | closed | `close` |

## T3 Code

One job owns one thread. Only Outsourcerer checks and proof can close a successful job.

<!-- machine: t3; files: lib/t3.py; start: new; final: refused failed checking; derived: new refused -->

| From | Event | To | Function |
|---|---|---|---|
| new | User allowed yolo, billing and prompt pass | starting | `launch` |
| new | Permission or inner model refused | refused | `_t3_validate` |
| new | Server or client unavailable | refused | `_t3_gate` |
| new | Billing refused | refused | `_osrc_spend_gate` |
| new | Cloud consent or secret check fails | refused | `_cloud_disclose` |
| starting | Thread ID returned | watching | `launch` |
| starting | Timeout or lost launch reply | uncertain | `recover` |
| uncertain | Unique matching launch in list and show | watching | `recover` |
| uncertain | Missing or ambiguous on retry, may have started | uncertain | `recover` |
| watching | Server gone, thread deleted or response unclear | unknown | `observe` |
| unknown | Server returns or resume finds same thread | watching | `observe` |
| watching | Person steers in T3, follow latest turn | watching | `observe` |
| watching | Input needed | waiting | `observe` |
| waiting | Answered elsewhere, discard local answer | watching | `observe` |
| waiting | Same question still open, claim answer before send | waiting | `answer` |
| waiting | T3 resumes after answer | watching | `observe` |
| waiting | Delivery uncertain, no replay | waiting | `answer` |
| waiting | Connection lost | unknown | `observe` |
| waiting | Answered and finished between polls | checking | `observe` |
| waiting | Thread stopped while waiting | failed | `observe` |
| unknown | Reconnected to pending input | waiting | `observe` |
| unknown | Completed while offline | checking | `observe` |
| unknown | Failed while offline | failed | `observe` |
| starting | Stop before launch or confirmed failure | failed | `launch` |
| starting | Stop during launch | stop_requested | `request_stop` |
| watching | Cancel or timeout, press Stop in T3 | stop_requested | `request_stop` |
| waiting | Cancel while waiting | stop_requested | `request_stop` |
| unknown | Cancel while disconnected | stop_requested | `request_stop` |
| uncertain | Cancel while launch is unclear | stop_requested | `request_stop` |
| stop_requested | Still live or unreachable | stop_requested | `observe` |
| watching | T3 confirms failure or interruption | failed | `observe` |
| stop_requested | T3 confirms failure or interruption | failed | `observe` |
| watching | T3 confirms completion | checking | `observe` |
| stop_requested | T3 confirms completion | checking | `observe` |
| stop_requested | `cancel --let-go`, T3 cannot confirm an ending | failed | `monitor` |
| unknown | `cancel --let-go`, server or thread gone for good | failed | `monitor` |
| uncertain | `cancel --let-go`, launch never found | failed | `monitor` |

Letting go ends the job, never the T3 run. It is refused while T3 answers and no stop was requested.

At `checking` the job machine takes over through `_supervise_finish`. A missing
completion marker stays unverified. The task's check and proof still apply.

## Open gaps

| Gap | Effect | Status |
|---|---|---|
| A queue flusher dies after Enter but before removing its claim | A later flush can send twice. A damaged claim can also be skipped indefinitely. | Open. Tie the claim to a durable receipt before choosing whether to replay. |
| Two cloud starts pass the id check together, or a launcher dies before recording its result | A session may run without a warning or a lane. Check the provider dashboard before retrying. | Open. Reserve the id before writing the shared pack and reconcile interrupted starts with the provider. |
| A killed worker guard can leave its group alive | The slot stays occupied and shutdown reports the survivor | Confirm ownership before manual cleanup. A stale record cannot authorize a signal. |
| On Windows a loop stops everything it started, shared helpers included | Mission Control may need a restart there | open: needs a real Windows check |
| A background job started by a loop attempt shares its group | it stops with the attempt; workers cannot start jobs today, team leads will | open: fix with team leads |
| Someone deletes the job record on the other computer | stays `unknown`, nothing there deletes it by itself; `cancel` closes it but cannot prove nothing still runs | accepted limit |
