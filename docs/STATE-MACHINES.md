# Outsourcerer state machines

Every state Outsourcerer keeps, what moves it, and the way out of each one. **If the code and this map
disagree, one of them is a bug: change both in the same commit.** `tests/test_state_map.sh` fails when

- the code writes a state that is not here, or this map names one nothing writes;
- a state that is not final has no way out, or cannot be reached from the start;
- a row names a function that does not exist;
- a file writes a state without a machine or a documented reason.

A `derived` state is inferred from a reading, file or process. The checker looks for recognizable
writes in shell, Python and JavaScript. Computed field names and new machines in already listed
files still need review.

## Fleet main sessions

Each opening gets a fresh identity. Retry a failed, stopped or lost session by opening
the name again. A new opening never inherits the previous one's messages.

The heartbeat keeps 50 ended sessions by end time. Inside that limit it reserves
the latest opening for each retained name so a late reap cannot roll the display
back. Opening and open sessions are never aged out.

<!-- machine: fleet_main; files: lib/fleet_main.sh lib/disk_sweep.py; start: opening; final: expired -->

| From | Event | To | Code |
|---|---|---|---|
| opening | Pane verified, brief landed or waiting behind a startup question | open | `_main_open` |
| opening | Launch failed, timed out or cancelled | failed | `_main_abort` |
| opening | Interrupted opening reconciled | failed | `_main_reconcile` |
| open | Resume with matching pane, refuse unsafe stop, or tmux cannot be asked | open | `_main_sweep` |
| open | Without tmux, reading sent history skips delivery checks. The next sweep with tmux resumes them. Failure, timeout or cancellation leaves saved history available for retry. | open | `_main_dispatch` |
| open | Original pane disappeared | gone | `_main_reconcile` |
| open | Program exited or person forced stop | stopped | `_main_stop` |
| gone | Outside retained history | expired | `compact_sessions` |
| stopped | Outside retained history | expired | `compact_sessions` |
| failed | Outside retained history | expired | `compact_sessions` |
| gone | Failed archive or rewrite, retry next heartbeat | gone | `_session_registry_compact` |
| stopped | Failed archive or rewrite, retry next heartbeat | stopped | `_session_registry_compact` |
| failed | Failed archive or rewrite, retry next heartbeat | failed | `_session_registry_compact` |

## Fleet messages

<!-- machine: fleet_message; files: lib/fleet_main.sh lib/fleet-retention.sh lib/fleet_receipts.py; start: queued; final: expired -->

| From | Event | To | Code |
|---|---|---|---|
| queued | Busy or blocked, retry after resume | queued | `_main_flush` |
| queued | Claimed for one attempt | sending | `_main_flush` |
| queued | Cancel, timeout or target lost | undelivered | `_main_retire` |
| sending | Landing confirmed | landed | `_main_flush` |
| sending | Failure or interrupted attempt, never replay | undelivered | `_main_retire` |
| landed | Older than 14 days or outside newest 200 finished files per session | expired | `_main_prune` |
| undelivered | Same limits, including damaged receipts | expired | `_main_prune` |
| landed | Lock busy or file inaccessible, retry next heartbeat | landed | `_main_locked` |
| undelivered | Lock busy or file inaccessible, retry next heartbeat | undelivered | `_main_locked` |

## How the machines connect

[Plans](#automatic-plans) · [Landing](#landing-evidence) · [Proof](#proof-rounds) ·
[Cloud](#cloud-start) · [Sessions](#managed-session-registry) · [Messages](#delivery-obligations) ·
[Limits](#plan-allowance) · [Teams](#team-leads) · [T3](#t3-code) · [Rooms](#room-lifetime) ·
[Mission Control](#shared-project-exports) · [Disk](#disk-pause-records) · [Open gaps](#open-gaps)

```
plan driver (on / check / capped / off)
  task: todo -> running -> verifying -> done -> land
         |         |           |
         |         |           +-> check -> verdict -> advice
         |         +-> job: launching -> running -> done
         |                |-> team lead: active <-> parked -> closed
         |                |      workers: reserved -> running -> finished / stopped
         |                +-> T3: starting -> watching <-> waiting -> checking -> job result
         +-> held -> release with answer -> todo / done
loop: running -> check per attempt -> verdict

cloud start -> remote lane: live -> ready -> check / proof -> review -> verdict -> lane done
sent job: offered -> accepted -> running -> done (unknown while disconnected)
              | request                    ^ answer
hosted job: absent -> accepted -> running -> done

room -> member -> message / question -> answer / decline / timeout
hub question: asked -> answered -> delivered to waiter -> handled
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

## Hosted session consent

A regular `cloud-session-consent` file grants hosted launches independently of model API
consent. Presence is the signal even if the text is damaged. There is no expiry. Concurrent
changes use the last filesystem operation and do not cancel a session already launched.

<!-- machine: session_consent; files: lib/cloudrun.sh; start: absent; final: absent; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Interactive yes or explicit grant | granted | `_cloudrun_consent_grant` |
| absent | Decline, EOF, missing grant or symlink | absent | `_cloudrun_consent` |
| absent | Failed save or crash before rename, retry | absent | `_cloudrun_consent_grant` |
| granted | Resume with remembered consent | granted | `_cloudrun_consent_ok` |
| granted | Revoke failed or a concurrent grant is visible, report failure | granted | `cmd_cloud` |
| granted | Revoke succeeds | absent | `cmd_cloud` |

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

## Orchestrator presence

A live process reading wins. Without one, activity under 120 seconds old counts as working,
then idle until the gone threshold (default 240 minutes). This display has no cancel action,
shared writes or recovery step. Each retry samples again.

<!-- machine: orch_view; files: lib/hub-truth.sh; start: gone; final: gone -->

| From | Event | To | Code |
|---|---|---|---|
| gone | Busy process or recent activity on resume | working | `_osrc_hub_orch_state` |
| gone | Live but quiet | idle | `_osrc_hub_orch_state` |
| working | Quiet or aged heartbeat | idle | `_osrc_hub_orch_state` |
| idle | Activity resumes | working | `_osrc_hub_orch_state` |
| working | Process died | gone | `_osrc_hub_orch_state` |
| idle | Timeout or no usable evidence | gone | `_osrc_hub_orch_state` |

## Shared project exports

The server serializes requests and shares successful results. The shell can also share an export
by key. A follower gives up after 180 seconds by default. A failed refresh leaves the last good
snapshot available. An absent or malformed saved export requires a cold start.

<!-- machine: export; files: lib/hub-truth.sh lib/hub_server.py; start: cold; final: cached; derived: cold -->

| From | Event | To | Code |
|---|---|---|---|
| cold | Resume with a saved snapshot | warming | `load_saved` |
| cold | Acquire export lock | running | `run_export` |
| warming | Refresh saved snapshot | running | `run_export` |
| running | Validate projects and replace saved export | cached | `_export` |
| cached | Retry or request fresh plan readings | running | `run_export` |
| running | Rival waits or times out, original continues | running | `_osrc_hub_single_flight` |
| running | Failed, timed out or canceled export | failed | `note_error` |
| failed | Retry while watched | running | `refresh_loop` |
| running | Crash, recover dead owner or stale lock on next request | cold | `_osrc_hub_single_flight` |

## Screen cache

Fast exports reuse a screen sample for four seconds by default. With unchanged activity and inputs,
the default freshness window is 60 seconds. Older samples can serve during refresh for up to
600 seconds from capture. These limits apply to the display only.

<!-- machine: screen_cache; files: lib/hub-fast.sh; start: miss; final: miss; derived: miss -->

| From | Event | To | Code |
|---|---|---|---|
| miss | Save nonempty sample by rename | fresh | `_osrc_hub_scr_put` |
| fresh | Back-to-back export or unchanged inputs | fresh | `_osrc_hub_scr_get` |
| fresh | Age, activity or dependency change queues refresh | stale | `_osrc_hub_scr_get` |
| stale | Deferred refresh succeeds | fresh | `_osrc_hub_scr_flush_wanted` |
| stale | Second worker defers, retry after crash or 120 seconds without heartbeat | stale | `_osrc_hub_worker_lock` |
| stale | Maximum age exceeded after failure or cancellation | miss | `_osrc_hub_scr_get` |
| fresh | Forced refresh, missing file or unreadable header | miss | `_osrc_hub_scr_get` |

## Mission Control connection

The most recent project data request controls the connection strip. A failed save leaves
the connection alone and keeps the draft. After a failed read, the headline shows the
time of the last snapshot. A successful retry restores the current headline.
Reload or reopen after a crash starts fresh. The server can serve a saved snapshot while warming.
There is no durable browser state to repair.

<!-- machine: connection; files: lib/hub-assets/hub-alive.js lib/hub_server.py; start: loading; final: dead; derived: loading slow failed warming -->

| From | Event | To | Code |
|---|---|---|---|
| loading | Saved export available at restart | warming | `load_saved` |
| loading | Valid project snapshot | live | `paint` |
| loading | Pending for at least ten seconds | slow | `paint` |
| live | Pending for at least ten seconds | slow | `paint` |
| slow | Response arrives | live | `paint` |
| slow | Request aborted or timed out | failed | `paint` |
| warming | First good export | live | `paint` |
| warming | Export failure | failed | `paint` |
| loading | No usable snapshot and request fails | failed | `paint` |
| live | Network or export failure | failed | `paint` |
| failed | Retry succeeds | live | `paint` |
| live | Project read returns HTTP 401 or 403 | dead | `paint` |
| dead | Reopen the page | loading | `reopen` |

## Limit refresh button

This state lasts only in the open page. A second click is ignored. Closing the page cancels
future polls and reopening recreates the control. There is no state file or separate button timeout.

<!-- machine: refresh; files: lib/hub-assets/hub-plans.js; start: idle; final: idle -->

| From | Event | To | Code |
|---|---|---|---|
| idle | Initial check, click or five-minute timer | checking | `startChecks` |
| checking | Already checking, skip duplicate | checking | `check` |
| checking | Success, rejection or request timeout, allow retry | idle | `check` |

## Project reports

A report may set any of the four statuses, in any order. The table shows common paths.
No timeout changes the saved value. Concurrent whole-card writes can replace one another.
The viewer override is separate.

<!-- machine: project_report; files: lib/hub-report.sh; start: absent; final: shipped; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | First report or replacement for damaged card | building | `cmd_hub_report` |
| building | Send for review | review | `cmd_hub_report` |
| building | Ask for help | waiting | `cmd_hub_report` |
| review | Review needs a decision | waiting | `cmd_hub_report` |
| waiting | Resume or retry | building | `cmd_hub_report` |
| review | Changes requested | building | `cmd_hub_report` |
| review | Report shipment | shipped | `cmd_hub_report` |
| building | Finish directly | shipped | `cmd_hub_report` |
| shipped | Reopen | building | `cmd_hub_report` |
| building | Invalid update, cancel, failed write or crash before rename | building | `_osrc_hub_write_json` |

## One-use disk code

A launch refused for low disk space offers a code that admits one command. `lib/disk_policy.sh` owns it.

<!-- machine: diskcode; files: lib/disk_policy.sh; start: none; final: used expired; derived: none expired -->

| From | Event | To | Code |
|---|---|---|---|
| none | A launch is refused | offered | `_osrc_disk_override_offer` |
| offered | Another launch is refused, same code shown | offered | `_osrc_disk_code_live` |
| offered | A command claims it first | used | `_osrc_disk_override_take` |
| offered | 15 minutes pass | expired | `_osrc_disk_override_take` |
| used | The same command checks again, admitted | used | `_osrc_disk_override_take` |
| used | Any other command brings it, even one that read it before it was used, refused | used | `_osrc_disk_override_take` |
| used | The next refusal, new code; the old claim is kept for 30 minutes | offered | `_osrc_disk_override_offer` |
| expired | The next refusal, new code | offered | `_osrc_disk_override_offer` |

## Viewer shipping override

The page shows the click immediately. The server reapplies the saved choice over warm exports.
A restore remembers the card's status and shipping stamp until a new shipment. Concurrent clicks
use the last saved override. A client timeout calls for reading back the project before retrying.

The export keeps the saved shipment. A separate `reopened` reason brings live work or a
new owner question back into view. Newer stuck work also reopens a session shipment.
Mark done closes older stall alerts in the view and takes precedence over later stalls.

<!-- machine: shipping; files: lib/hub_server.py lib/hub-assets/hub-home.js; start: card; final: restored; derived: card restored -->

| From | Event | To | Code |
|---|---|---|---|
| card | Mark an existing project shipped | shipped | `write_status` |
| card | Failed save, invalid action or unknown project | card | `write_status` |
| shipped | Repeat click retains prior status | shipped | `write_status` |
| shipped | Cancel shipment with Move back or Undo | restored | `write_status` |
| restored | Ship again | shipped | `write_status` |
| restored | New card changes shipping evidence | card | `_with_status` |
| shipped | Override missing or damaged on resume | card | `_read_project_file` |
| shipped | Restart after successful save | shipped | `_with_status` |
| card | Rejected request, restore prior view | card | `setShipped` |

## Mission Control audience

Each export derives the audience again from the current question or held prompt.
Answer delivery and the saved shipping override have independent lifecycles.

<!-- machine: hub_audience; files: lib/hub_facts.py; start: lead; final: lead -->

| From | Event | To | Code |
|---|---|---|---|
| lead | Session posts an answerable question | owner | `decisions` |
| lead | A readable approval is held with an action | owner | `track` |
| owner | A prompt clears or the run ends | lead | `track` |
| lead | A background run stops with a question | lead | `track` |

## Card life

<!-- machine: card_life; files: lib/hub_life.py; start: live; final: left -->

| From | Event | To | Code |
|---|---|---|---|
| live | A day without a report hides the old plan and uses the current name | live | `settle` |
| live | All sessions ended and no jobs run, including behind boards | closed | `life` |
| closed | Session resumes or a job starts | live | `life` |
| closed | A day passes since the last sign of life | left | `life` |
| left | A human approval still waits on a track or hidden job | closed | `settle` |
| left | Session resumes | live | `life` |
| left | A week since activity, shipping or Move back hides the saved card | left | `settle` |

After shipment, new sessions get separate cards with their own workers (`split`). Shipping settles earlier prompts even during new work. Move back cancels that cutoff (`shipped_at`).

## Question life

The queue keeps the waiting copy when sessions repeat a question (`fold` in `lib/hub_cards.py`).

<!-- machine: question_life; files: lib/hub_life.py; start: current; final: ended -->

| From | Event | To | Code |
|---|---|---|---|
| current | An hour since the first typed reply after asking, confirming or waking | talked | `question_left` |
| talked | Later messages leave that hour unchanged | talked | `question_left` |
| current | Missing session history alone | current | `question_left` |
| current | Session gone, last known activity at least a day ago | ended | `question_left` |
| talked | The session asks or confirms it again | current | `question_left` |
| talked | Session gone, last known activity at least a day ago | ended | `question_left` |
| ended | The session resumes | current | `question_left` |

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

<!-- machine: job; files: outsourcerer.sh lib/watchdog.sh lib/cashcap.sh lib/cap-resume.sh lib/tokencap.py lib/job_state.sh; start: launching; final: done done? blocked permission-blocked failed wedged timeout interrupted canceled -->

| From | Event | To | Code |
|---|---|---|---|
| launching | a machine-wide slot is free and the delegate is about to start | running | `_supervise` |
| launching | refused launch, or no process within the launch grace | failed | `_reconcile_status` |
| launching | the parked checkout cannot be restored | failed | `_cap_restore_job` |
| launching | `cancel` | canceled | `_osrc_job_mark_canceled` |
| running | Each poll claims choices. Retry failures on the next poll and exit. After overflow, stop polling the inbox until repaired. Exit still checks it | running | `_supervise` |
| running | quiet past the warning time | stalled? | `_supervise` |
| running | an edit job reads for long without a write | exploring? | `_supervise` |
| running | many actions, no file changed | no-progress-writes | `_supervise` |
| stalled? | output again | running | `_supervise` |
| exploring? | a write | running | `_supervise` |
| no-progress-writes | a write | running | `_supervise` |
| running | clean exit, last trusted terminal marker is DONE | done | `_supervise` |
| running | clean exit without the marker | done? | `_supervise` |
| running | trusted BLOCKED or NEED_INPUT (signed for this job, anchored for older unsigned jobs), or parked at its cash or token cap | blocked | `_supervise` |
| running | cannot arm the requested token meter before dispatch | failed | `_supervise` |
| running | the code that stops a job did not load (`lib/strays.sh`), so its worker never starts | failed | `_supervise` |
| running | an approval nobody can answer | permission-blocked | `_supervise` |
| running | nonzero exit or empty output | failed | `_supervise` |
| stalled? | silent past the kill floor | wedged | `_supervise` |
| running | hard time limit | timeout | `_supervise` |
| running | signal, or its processes are gone with no ending | interrupted | `_reconcile_status` |
| running | `cancel` | canceled | `_osrc_job_mark_canceled` |

An ended job never changes. Trying again is a new job.

At 80% of the job or plan token cap the supervisor warns. At 100% it
writes `WRAPUP_NOW`. A note, exit, grace expiry or overshoot ends the wait.
The job parks with exit 3 and `token-cap-parked`. A measured park permits
one new job via `resume JOB --token-cap N`, carrying forward prior usage.
If the meter fails, read the wrap-up note and recover usage before resuming.
The supervisor reserves capped work under the task lock. Ordinary uncapped
jobs skip that reservation. Factory resumes always attach under the lock.
The launcher records the detached process and the supervisor acknowledges
startup. A live supervisor waiting for a slot keeps the claim. A confirmed
exit before arming releases it on the launch check or the next resume.
Collection and claim creation share a guard. Before binding, a retry can
reclaim a dead launcher's claim. Under the plan lock the supervisor saves
the prior task and checks cancellation before and after transferring it.
Cancellation before dispatch or recovery of a dead supervisor restores the
unchanged transfer and releases the reservation. A conflicting edit stops
recovery for inspection. Unpriced calls block cash resume. A first reading
at or above the overshoot threshold ends the wrap-up wait immediately.
Once armed, only the new job can resume. Cleanup follows the original
worktree owner and waits for the last continuation to stop.

A job canceled or refused before its worker starts leaves `never-started` in its
folder and counts as zero tokens. A missing reading after that point is unknown.

Cancellation and watchdog stops need a final reading too. A surviving
process makes usage unknown even after a total was cached. Unknown usage
holds new claims until the receipt is repaired.

A job waiting for a slot stays `launching`. When none of our jobs runs and only outside load is in the way, the
first in line starts after ten minutes (`lib/job_slots.sh`). `cancel` ends the wait.

Before `launching` a job has no record, so `status` and `supervise` cannot see it. A launch still there after a
minute prints a warning, and again every five minutes, until the record exists or the launcher ends
(`lib/launch_watch.sh`). It never stops or retries a launch.

## Processes a job left running

The supervisor records a job's processes in `children` while they can still be traced. This is separate
from the job's own state, which never changes because of it. A process counts only when its number and its
start time both match the record. If `ps` cannot be read, the record and the processes stay as they are.
Only the supervisor writes the record while the job runs. After that readers only add to it. Once nothing
in it runs and that supervisor is gone, they save a copy of the lines they checked as `children.none`. The record
is finished while the two are equal, so a line added later opens it again.

<!-- machine: strays; files: lib/strays.sh lib/job_state.sh; start: traced; final: none; derived: left -->

| From | Event | To | Code |
|---|---|---|---|
| traced | Supervisor check, process alive | traced | `_osrc_strays_note` |
| traced | Supervisor check, process gone | none | `_osrc_strays_note` |
| traced | Job ends first, in any way | left | `_osrc_strays_left` |
| left | Process ends by itself | none | `_osrc_strays_left` |
| left | `result`, `cancel` or `cleanup` names it | left | `_osrc_strays_report` |
| left | `cancel --strays` | none | `_osrc_strays_stop` |
| left | `cancel --strays`, the supervisor died before it stopped the main process: that one is stopped first | none | `cmd_cancel` |
| left | `cancel --strays`, a process survives (exit 1) | left | `_osrc_strays_stop` |
| left | `cancel --strays` from under one of them: that one stays (exit 1) | left | `_osrc_strays_stop` |
| left | `cancel --strays`, `ps` unreadable (exit 2) | left | `_osrc_strays_stop` |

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

## Supervise stop

One ticket records the outer waiter's start time when available across batches. Rename wins
the request against retirement or a stray signal. The stopper counts only
acknowledgments sent after the worker exits and coverage markers are gone.
Stop skips new arrivals during the scan. For an older waiter without a ticket,
arm supervise again for the same session to replace it.

<!-- machine: supervise_stop; files: lib/supervise.sh lib/supervise_dedupe.sh; start: starting; final: stopped finished failed -->

| From | Event | To | Code |
|---|---|---|---|
| starting | Setup fails or a signal arrives before arming | failed | `cmd_supervise` |
| starting | Install handler, create fresh ticket, publish loop or worker marker | waiting | `cmd_supervise` |
| waiting | Loop resumes after a batch, keep ticket | waiting | `cmd_supervise` |
| waiting | Signal between loop check and fork, child checks inherited flag after installing its trap and exits before arming | failed | `_sv_main` |
| waiting | Blank, malformed or unavailable UTC start time at arm or stop. Report the PID and leave the waiter running | waiting | `_sv_stop_waiters` |
| waiting | Cancel wins rename | requested | `_sv_stop_waiters` |
| requested | Concurrent or repeated stop sees the claimed ticket, reports the unconfirmed PID | requested | `_sv_stop_waiters` |
| waiting | Rename fails while ticket remains, retry stop | waiting | `_sv_stop_waiters` |
| waiting | Completion, supersession or timeout wins unlink | finished | `cmd_supervise` |
| waiting | Worker failure or stray signal, re-arm with fresh ticket | failed | `cmd_supervise` |
| requested | No acknowledgment after 100 polls of 0.1 seconds, report unconfirmed and leave request active | requested | `_sv_stop_waiters` |
| requested | Worker interrupts refresh or sleep, or finishes delivery already underway. Parent reaps, ignores later signals and confirms stop | stopped | `cmd_supervise` |

`supervise --stop` exits 1 while any waiter it found is still running, unconfirmed
or too old to hold a ticket. Run it again until it exits 0.

The [model](models/supervise_stop.tla) assumes filesystem operations succeed,
fresh ticket names, eventual worker progress and no uncatchable death.
After a crash the next waiter clears old files for its PID before publishing.
Stop sweeps dead or mismatched tickets. A stray signal withdraws the ticket
and prints one failure with re-arm instructions before waiting for cleanup.
The [regression](../plugins/outsourcerer/skills/outsourcerer/scripts/tests/supervise_stop_race.sh)
holds the old stopper after writing the request. The worker removes its armed
file and exits. The parent resets TERM. Releasing the stopper then kills the
parent with exit 143. The new stopper sends no signal.

## Finished results

Each waiter keeps its own pending revisions. The event id distinguishes separate hand-ins
even in the same second. Only replaceable progress can share a line. A successful batch
records its receipts before the cursor moves. A write failure keeps the cursor in place.
On re-arm, show up to three summaries from the last 24 hours, with one line for overflow
and older results. An unread result is reminded for a week, a read one for two hours; the job
keeps its own output either way. Whether a reader is owed a result comes from the job and that
reader's receipts, never from the age or owner of a log row.

<!-- machine: result; files: lib/pending_results.py lib/supervise_dedupe.sh; start: unseen; final: handled; derived: unseen -->

| From | Event | To | Code |
|---|---|---|---|
| unseen | Output fails or waiter dies before saving, replay the log | unseen | `_sv_deliver` |
| unseen | Finished but not printed yet, the waiter keeps owning the lane | unseen | `_sv_drop_owned` |
| unseen | After printing, save the finished revision before its receipt | pending | `remember` |
| pending | Receipt fails, retry the batch | pending | `_sv_deliver` |
| pending | Interrupted or re-armed, show a short reminder | pending | `reminders` |
| pending | Another session adopts the lanes | pending | `adopt` |
| pending | Reviewed or landed, for a lane with no result to open | handled | `change` |
| pending | Result read succeeds | read | `change` |
| pending | Acknowledge one revision | handled | `change` |
| pending | Nobody read it for a week | handled | `live` |
| read | Re-armed or follow-on action fails | read | `reminders` |
| read | Acknowledge or successfully review, retry, land or cancel | handled | `change` |
| read | Two hours pass | handled | `live` |

## Task wait times

Each plan stores the last progress time and reason per task in `task-clocks.json`.
The warning uses that task's ready time and `OSRC_PLAN_STUCK_SECS` (default 300 seconds
with a driver). A ready task is reported immediately in check mode or without a driver,
unless the plan is waiting for cash to become available.

<!-- machine: task_clock; files: lib/plan_clocks.py; start: inactive; final: inactive -->

| From | Event | To | Code |
|---|---|---|---|
| inactive | Dependencies met and ready for work | waiting | `observe` |
| waiting | Sibling changes or a launch fails without a worker | waiting | `observe` |
| waiting | Cash reserved or held, defer the ready warning | waiting | `evaluate` |
| waiting | Warning due for this task | waiting | `evaluate` |
| waiting | Worker recorded or task no longer eligible | inactive | `observe` |

## Shared findings

The plan stores its choice before launch. Each job gets its own binding. A change
applies to future launches and turning sharing off also stops new posts.

<!-- machine: sharing; files: lib/finding-policy.sh lib/finding-plan.sh factory-tasks.sh; start: auto; final: refused closed; derived: closed -->

| From | Event | To | Code |
|---|---|---|---|
| auto | eligible concurrent work or explicit request | on | `_finding_decide` |
| auto | explicit opt-out, independent work or failed check | off | `_finding_decide` |
| on | independence overrides a request | refused | `_finding_decide` |
| on | mailbox missing or unwritable during setup | off | `_finding_prepare` |
| on | switch off while running, reject new posts | off | `cmd_plan_share` |
| off | switch on for future jobs | on | `cmd_plan_share` |
| off | return to automatic selection | auto | `cmd_plan_share` |
| on | return to automatic selection | auto | `cmd_plan_share` |
| auto | resume or crash before launch, evaluate again | auto | `_finding_plan_launch` |
| on | resume or crash before launch, keep choice | on | `_finding_plan_launch` |
| off | resume or crash before launch, keep choice | off | `_finding_plan_launch` |
| on | task finished or canceled, keep records | closed | `_finding_authorize` |
| off | task finished or canceled | closed | `_finding_authorize` |

## Shared finding records

A read computes the view again. Only delivered claims add to the read count.

<!-- machine: finding; files: lib/findings.py lib/findings.sh; start: proposed; final: dropped refused; derived: proposed shown dropped refused -->

| From | Event | To | Code |
|---|---|---|---|
| proposed | independent work, invalid text, secret or write failure | refused | `_finding_lane` |
| proposed | append a checked lane message | posted | `_finding_lane` |
| posted | another worker selects the claim | shown | `view` |
| shown | record the delivery count | read | `mailbox` |
| read | repeated read recomputes the view | shown | `view` |
| posted | mailbox missing or unwritable | refused | `mailbox` |
| posted | duplicate or past either view limit | dropped | `view` |
| shown | newer claims displace this one | dropped | `view` |
| posted | crash, timeout or cancel, retry reads the saved log | posted | `view` |
| shown | resume or repeated read | shown | `view` |

## Sharing experiment

<!-- machine: bench_sharing; files: lib/bench_sharing.py; start: planned; final: finished stopped; derived: planned -->

| From | Event | To | Code |
|---|---|---|---|
| planned | explicit run with a budget | running | `execute` |
| running | next group would exceed the stated ceiling | paused_at_budget | `execute` |
| paused_at_budget | resume with enough budget | running | `execute` |
| running | resume after a crash, keep the reservation | running | `execute` |
| running | all groups scored | finished | `execute` |
| running | cancel or interrupt | stopped | `execute` |
| paused_at_budget | cancel | stopped | `execute` |
| running | gate refusal, timeout or worker failure | failed | `execute` |
| failed | explicit retry, skip scored groups, retain previous charges | running | `execute` |
| failed | cancel | stopped | `execute` |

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
| waiting | first wait, suggest an eligible agent destination once and keep the local ticket | waiting | `_osrc_admit` |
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
| waiting | compare places once in the background, say nothing if the command started meanwhile | waiting | `_osrc_place_hint` |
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

## Protected Claude account

The reserve changes automatic subscription order after billing and caps. A missing
account cannot compete. Explicit selection still goes through the usual checks.

<!-- machine: account_reserve; files: lib/budget_store.py; start: off; final: off -->

| From | Event | To | Code |
|---|---|---|---|
| off | Select a known account | protected | `reserve` |
| protected | Replace the selected name | protected | `reserve` |
| protected | Disable protection or remove that name | off | `reserve` |
| protected | Invalid name or failed replacement keeps the previous file | protected | `cmd_accounts` |
| protected | Prefer the sole eligible subscription, or the reserve with over 15% left in both windows when every alternative has at most 10% left in one | protected | `_osrc_account_rank` |

## Plan allowance

Each sample uses the freshest available windows. An account reports the same thresholds.
This is a reading, so a failed probe, crash, canceled refresh or two readers cannot reserve capacity.

<!-- machine: allowance; files: lib/limits.sh lib/accounts.sh; start: unknown; final: unknown -->

| From | Event | To | Code |
|---|---|---|---|
| unknown | Fresh usage below thresholds | ok | `_osrc_lane_summary_base` |
| unknown | Only stale data survives | wait | `_osrc_lane_summary_base` |
| wait | Timeout or missing meter, retry later | unknown | `_osrc_lane_summary_base` |
| wait | Fresh sample on resume | ok | `_osrc_lane_summary_base` |
| ok | Conservation threshold reached | low | `_osrc_lane_summary_base` |
| low | Limit reached | out | `_osrc_lane_summary_base` |
| ok | Cap tripped | out | `_osrc_lane_summary_base` |
| out | New window | ok | `_osrc_lane_summary_base` |
| low | Lower usage | ok | `_osrc_lane_summary_base` |
| ok | No usable reading | unknown | `_osrc_lane_summary_base` |

## Meter probe cache

Missing readings refresh synchronously. Stale readings refresh in the background unless forced.
A failed Codex or agy refresh keeps the old successful value and its original timestamp.
There is no separate cancellation record.

<!-- machine: probe; files: lib/plan-probe.sh; start: missing; final: fresh; derived: missing -->

| From | Event | To | Code |
|---|---|---|---|
| missing | First usable result | fresh | `_osrc_probe_store` |
| missing | Failure, timeout or malformed response | failed | `_osrc_probe_fetch` |
| failed | Retry when due | fresh | `_osrc_probe_kick` |
| fresh | Cache ages out | stale | `_osrc_probe_kick` |
| stale | Concurrent refresh waits, retry after crash or cancellation once lock exceeds 120 seconds | stale | `_osrc_probe_refresh_bg` |
| stale | Retain previous good reading and record failure | refresh_failed | `_osrc_probe_store` |
| refresh_failed | Resume with successful probe | fresh | `_osrc_probe_store` |
| stale | Replace stale cache | fresh | `_osrc_probe_store` |

## Parking at a limit

The lane's down marker blocks routing until reset plus 60 seconds, or a short window if the
banner gives no reset. A separate claim chooses who may resume this session. The same banner
does not revoke the claim even after expiry. Canceling the job does not reset provider usage.

<!-- machine: park; files: lib/limit-park.sh outsourcerer.sh; start: available; final: available; derived: available -->

| From | Event | To | Code |
|---|---|---|---|
| available | Verified limit or transport failure | down | `_lane_down_mark` |
| down | Retry same banner within window, keep deadline | down | `_osrc_limit_park` |
| down | Expired, missing or nonnumeric deadline | available | `_lane_down_active` |
| down | Clear marker | available | `_lane_down_clear` |
| down | Crash after deadline write, use generic reason without evidence | down | `_lane_down_mark` |

## Resuming a parked session

One claim gates the watcher, automatic launch and the offered move command. The claim
holds the deciding process and both session identities independently of registry history.
No timer or cancellation proves a replacement has left the checkout.
Run `outsourcerer session recover ID` to see both sessions. It releases the claim
only after proving both gone. Missing or unreadable identity keeps the claim closed until a
person has checked the replacement and adds `--checked`, which a running one still refuses.

<!-- machine: limit_claim; files: lib/limit-park.sh lib/limit-claim.sh lib/watchsvc.sh; start: free; final: watcher; derived: free -->

| From | Event | To | Code |
|---|---|---|---|
| free | Automatic or manual move claims the stop | hop | `_osrc_limit_claim` |
| free | Watcher reserves continuation at reset | pending | `_osrc_limit_claim` |
| free | No automatic move or short reset, retry later | free | `_osrc_limit_session` |
| hop | Before intent, retry after proving owner gone twice, or refuse while live or uncertain | hop | `_osrc_limit_take` |
| hop | Watcher proves owner gone before intent | pending | `_osrc_limit_take` |
| pending | Owner dies before send, move wins retry | hop | `_osrc_limit_take` |
| pending | Retry checks or take over from a dead watcher | pending | `_osrc_limit_take` |
| pending | Commit to watcher before sending keys | watcher | `_osrc_limit_continue` |
| watcher | Same watcher may retry, move refused | watcher | `_osrc_limit_claim` |
| hop | Save replacement name before launch | starting | `_osrc_limit_intent` |
| starting | Crash or launch failure without identity, report recovery command once and refuse retry | starting | `_osrc_limit_report` |
| starting | Record replacement process at session startup | started | `_osrc_limit_record` |
| started | Retry, cancellation or timeout, keep claim until checked | started | `_osrc_limit_release` |
| started | Person verifies both sessions gone under lock | free | `_osrc_limit_release` |
| starting | Person checked that the replacement is not running | free | `_osrc_limit_release` |
| started | Different banner and the replacement is proven gone | free | `_osrc_limit_renew` |
| watcher | Different banner on the session it continued | free | `_osrc_limit_renew` |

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

## Model evidence

Job metadata keeps the dispatch target separate from the CLI observation.
Reopening a completed job retains its saved evidence until another dispatch.

<!-- machine: model_evidence; files: lib/model-proof.sh; start: unknown; final: match mismatch mixed -->

| From | Event | To | Code |
|---|---|---|---|
| unknown | new dispatch or fallback clears prior evidence | unknown | `_swarm_record_route` |
| unknown | agy reports output tokens and the requested ID or exact ID-effort pair, or Claude bills the requested model | match | `_model_proof` |
| unknown | evidence identifies a different model | mismatch | `_model_proof` |
| unknown | Claude bills multiple models, retain family only when all agree | mixed | `_cc_verify_model` |
| unknown | unreadable usage key, warn and list readable IDs | unknown | `_cc_unknown_usage` |
| unknown | missing evidence or old CLI | unknown | `_agy_attempt` |
| unknown | stream error or timeout, fail even on CLI exit zero and clear catalog for retired IDs | unknown | `delegate_gmnative` |
| unknown | cancellation removes diagnostics and proof | unknown | `_agy_delegate_abort` |
| unknown | effort rejected before execution, retry once without effort | unknown | `delegate_gmnative` |
| match | another attempt starts on resume | unknown | `_swarm_record_route` |
| mismatch | another attempt starts on resume | unknown | `_swarm_record_route` |
| mixed | another attempt starts on resume | unknown | `_swarm_record_route` |

## Verdict

What a check says about the lane and model that did the work. Rows: `$OSRC_HOME/outcomes-YYYYMM.jsonl`,
last one per job in `$OSRC_JOBS/<id>/verdict`. `advise` reads the newest verdict per run.

<!-- machine: verdict; files: lib/verdict.sh; start: none; final: ; derived: none -->

| From | Event | To | Code |
|---|---|---|---|
| none | the check passes | passed | `_verdict_job` |
| none | the check fails | failed | `_verdict_job` |
| none | timeout, killed check, missing tool, or tool or disk error in the last 40 lines | blocked | `_verdict_outcome` |
| none | INT or TERM before append releases the lock for retry | none | `_verdict_job` |
| none | resume after append finds the latest pass even if a legacy ending row reads last | passed | `_verdict_job` |
| none | ending row or receipt missing, keep the latest checked head and result | none | `_verdict_job` |
| none | cancel before checking, forced done, scout or checkless hand-in | none | `_verdict_gate` |
| none | harness saves parent and commit in `harness-commit`, then checking stops before a verdict | none | `_osrc_harness_commit` |
| none | resume with a pending pass and confirmed worker identity | passed | `_record_job_outcome` |
| none | resume with a pending test failure | failed | `_record_job_outcome` |
| none | job bills multiple models | none | `_verdict_job` |
| none | loop bills multiple models | none | `_verdict_ran` |
| failed | same head, now passes | passed | `_verdict_job` |
| blocked | same head, now passes | passed | `_verdict_job` |
| blocked | same head, now fails | failed | `_verdict_job` |
| passed | same head, now fails | failed | `_verdict_job` |
| none | cancelled or abandoned before a check | none | `_history_fold` |
| failed | retry or resume without a new graded result, including a timeout | failed | `_history_fold` |
| passed | retry or resume without a new graded result, including a timeout | passed | `_history_fold` |

- A match keeps the route name for advice. Only a mismatch substitutes the observed ID. Rechecking the same head uses the saved evidence.
- `blocked` never counts for or against a worker.
- Only the job ending row supplies lane, model, task class and repo. Check the worker
  receipt again on flush. Discard a pending result for an unrelated commit.
- The job lock serializes finish and check. A retry with a new job ID gets its own verdict.
- After interruption, retry or resume can grade the harness commit only when its saved parent
  matches the worker receipt and its saved commit matches the checked head. Later commits get no credit.
- On each advice request, count the latest graded result per run in the last 90 days.
  Use model history at 3 results, otherwise lane history at 3, otherwise leave quality unchanged.
  Quality stays with the scored lane. Availability counts provider errors in the last
  24 hours on the recommended lane after cost routing.
- No row at all for: a different head (later commits are not this worker's), a pass the gate refused, a dry
  run, or a run whose real lane and model are unknown.

## Advice source cache

Each source has fetch metadata and a parser result. Parsing can use an older raw copy after
fetch failure. The next refresh retries. A crash or cancellation can leave old rows alongside newer
metadata. Concurrent refreshes share temporary names.

<!-- machine: advice; files: lib/advise-fetch.sh lib/advise_parse.py; start: missing; final: ok; derived: missing -->

| From | Event | To | Code |
|---|---|---|---|
| missing | Fetch succeeds | fetched | `_advise_fetch_cursorbench` |
| missing | Failure or timeout | fetch-failed | `_advise_fetch_tbench` |
| missing | Fall back to mirror | mirrored-stale | `_advise_fetch_orbench` |
| missing | No access configured | no-key | `_advise_fetch_endpoints` |
| missing | No models configured | no-pool | `_advise_fetch_endpoints` |
| no-key | Retry with access | fetched | `_advise_fetch_endpoints` |
| no-pool | Retry with models | fetched | `_advise_fetch_endpoints` |
| fetch-failed | Raw file missing | missing | `cmd_parse` |
| fetch-failed | Resume with usable cache | ok | `cmd_parse` |
| mirrored-stale | Mirror parses | ok | `cmd_parse` |
| fetched | No rows | parse-empty | `cmd_parse` |
| fetched | Damaged input, save reason | parse-failed | `cmd_parse` |
| fetched | Usable rows | ok | `cmd_parse` |
| parse-failed | Retry download | fetched | `_advise_refresh_worker` |
| parse-empty | Retry download | fetched | `_advise_refresh_worker` |
| ok | Raw file lost | missing | `cmd_parse` |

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
| moving | A worker has the remaining budget or its receipt is due within 60 seconds | moving | `_pa_eval` |
| moving | Hold, failure, blocked dependency or stall timeout | need | `_pa_item` |
| need | Answer, retry, land, confirmed cost or higher cap resolves the problem | moving | `_pa_eval` |
| moving | Nothing left to advance | finished | `_pa_eval` |
| finished | More tasks | moving | `_pa_sweep` |
| moving | Cancel advancing | off | `cmd_plan_auto` |
| moving | Plan disappears | gone | `_pa_eval` |

## Plan merge warnings

Status and supervise share results in `plans/<plan>/clashes`. The base and both
build commits identify a cached result. Dispatch and previews resolve the same saved
local branch, remote branch, tag or commit. Delivery is keyed by task IDs and build
commits alone. Warnings leave task and plan states unchanged.

<!-- machine: plan_clash; files: lib/plan_clashes.py lib/plan-clashes.sh; start: unseen; final: clean sent; derived: unseen -->

| From | Event | To | Code |
|---|---|---|---|
| unseen | Separate files, missing commits or unavailable merge preview | unseen | `clashes` |
| unseen | Overlapping builds merge cleanly | clean | `combine` |
| unseen | Git identifies unmerged paths | clash | `combine` |
| clash | Status reads the warning or event append fails | clash | `_plan_clash_events` |
| clash | Supervise appends the warning and records delivery | sent | `_plan_clash_events` |
| sent | The base moves and the same builds still clash | sent | `_plan_clash_events` |

## Plan task

State: `$OSRC_HOME/plans/<plan>/tasks/<tid>.json`. Every change goes through `_task_update` under the plan lock.

An invalid item list stops before plan creation. Started tasks cannot take new
items. `plan start --cash-cap` reserves the cash balance for one worker under
the claim lock. `OSRC_CASH_CAP` applies to individual workers.

`plan start --token-cap` shares a token limit across workers. Unknown usage
holds new claims until a reading or receipt arrives. At the limit, claims
stay on hold and every running supervisor requests a wrap-up. Raise the
limit with the same task list and a higher total to allow new claims.

After a job ends, allow 60 seconds for a missing receipt. The driver keeps
checking. A blank price counts as zero only with confirmed free or subscription
billing for that job. Unknown prices and totals at or above the cap stop new
claims without spending a try. The scheduler returns 3 once only the hold
prevents launch. Record an unknown cost with `plan cost <plan> <job> <dollars>`
or raise an exhausted cap with the same list. A measured price takes precedence.

<!-- machine: task; files: factory-tasks.sh lib/declared-files.sh lib/declared_files.py lib/factory-start.sh factory-flow.sh factory-land.sh lib/factory-parallel.sh lib/factory-dispatch.sh lib/task-retry.sh lib/review-revisions.sh lib/rules.sh lib/plan-records.sh lib/cap-resume.sh; start: todo; final: done -->

| From | Event | To | Code |
|---|---|---|---|
| todo | claimed for launch | running | `_task_claim_locked` |
| running | Brief reads dependency names by scope in batches. Unreadable commits leave a warning. Size cuts and the 15-second timeout include a Git command for the pinned change. Retry and resume rebuild the brief on launch. Cancellation still stops launch at the claim check. | running | `_task_brief` |
| todo | still waiting after a resource refusal | todo | `_task_launch_due` |
| todo | plan cash reserved, unknown or exhausted | todo | `_plan_can_claim` |
| todo | Waiting for a finished job's receipt | todo | `_plan_can_claim` |
| done | Refuse an added assignment | done | `_plan_assignments_ok` |
| todo | a review input has no matching commit | held | `_review_hold_claim` |
| todo | needs a person first, or `task hold` | held | `_task_claim_locked` |
| todo | Plan start validates risk and default before creating the hold. A rerun keeps the original | held | `cmd_plan_start` |
| todo | a question answered by its default | done | `_ff_dispatch` |
| held | Deadline default on an ordinary hold with setup complete | todo | `_ff_apply_defaults` |
| held | Terminal answer, registered orchestrator relaying a person, or agent on ordinary holds | todo | `_task_cli_release` |
| held | Managed worker or delegate claiming a personal terminal. Retry from a separate terminal | held | `_task_cli_release` |
| held | Invalid relay, agent or deadline on a risky or unclassified hold | held | `_rules_transition` |
| held | Refuse question, answer, risk or setup edits outside confirmed release. Hub replies are separate | held | `_rules_transition` |
| held | Confirmed answer completes a protected task | done | `_task_cli_release` |
| held | Cancel with unanswered risk intact | canceled | `_task_cli_cancel` |
| todo | approved rule answers a new hold | todo | `_rules_transition` |
| todo | undo receipt before dispatch | held | `_rules_undo` |
| held | the answer is the result | done | `_task_cli_release` |
| held | A cap resume arms in the original checkout and takes over the same attempt | running | `_cap_attach` |
| running | the job finished | verifying | `_ff_reconcile` |
| running | the job asks something, or two jobs match one attempt | held | `_ff_hold` |
| running | the launch failed, or no retries left | failed | `_ff_fail_or_retry` |
| running | Invalid task rights, missing saved base ref or missing executable | failed | `_task_dispatch_fail` |
| running | disk gate refused before launch, restore the try | todo | `_task_disk_unclaim` |
| running | proven resource refusal before launch, restore the try and wait 30 seconds, then 60 | todo | `_task_refund_launch` |
| running | third consecutive resource refusal, restore the try and ask for help | held | `_task_refund_launch` |
| running | fixed input too large, retry on an approved larger fallback within budget | todo | `_ff_fail_or_retry` |
| running | fixed input too large, no eligible larger model or no tries left | failed | `_ff_fail_or_retry` |
| running | failed with retries left, or its launcher died | todo | `_ff_fail_or_retry` |
| verifying | Save the note with its evidence. Show it once in status and dependent briefs. Early failure replaces it, retry and forced completion clear it. Resume with a fresh check after cancellation or timeout | verifying | `_factory_done_record` |
| verifying | the check passes | done | `_ff_verify` |
| verifying | PASS or FAIL refers to missing or changed work | todo | `_review_current_locked` |
| verifying | manual verdict refers to missing or changed work | todo | `_review_manual_current` |
| done | a reviewed commit changed or was never recorded | todo | `_review_reconcile_locked` |
| done | completed review still matches the saved build after branch and worktree cleanup | done | `_review_revisions` |
| failed | force completion records the available build commit | done | `_review_force_done` |
| verifying | Check against the recorded base ref. Only a scope refusal from the gate keeps all paths and owners in the result and retry brief. Clean control characters even on a refusal | todo | `_ff_verify` |
| verifying | No retries left. Keep blocked paths and owners in the result, hold reason and wake. Status shows the full block once | failed | `_ff_fail_or_retry` |
| done | Failed review sends the build back. Omit findings that fail the secret scan from rules and retry prompts. On resume, `_ff_pair_recover` compares the task after clearing stale notes from records without evidence. Preserve later edits | todo | `_ff_review_failed` |
| verifying | the check needs a person | held | `_ff_hold` |
| failed | `task retry` clears the failure class and optionally sets a model with `-m` | todo | `_task_cli_retry` |
| failed | `task done` runs the check again | verifying | `_task_cli_done` |
| running | `task cancel` (any state but done) | canceled | `_task_cli_cancel` |
| canceled | `task retry` clears the failure class and optionally sets a model with `-m` | todo | `_task_cli_retry` |
| canceled | Retry with unanswered risk or interrupted setup intact | held | `_task_cli_retry` |
| failed | Retry with unanswered risk or interrupted setup intact | held | `_task_cli_retry` |
| canceled | Reject changes or dispatch while a protected question is pending | canceled | `_rules_transition` |
| failed | Reject changes or dispatch while a protected question is pending | failed | `_rules_transition` |

- A dead checker: `verifying` keeps its owner's pid and start time; `_ff_reconcile` takes it over once that
  process is gone or the claim is stale.
- Reviewers record `reviewed_heads` by direct ship task when claimed. A stale verdict reopens only
  the reviewer and spends no redo round. A legacy `reviewed_head` covers one ship input only.
  An older review with no recorded commit stays done once its build has landed.

## Review escalation

The latest round can be approved once. Each new failure gets a separate file.
The record is an audit trail with no expiry. Task cancellation leaves the request pending.

<!-- machine: escalation; files: lib/factory-parallel.sh; start: absent; final: approved pending; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Review fails at the cap | pending | `_osrc_fp_escalation_write` |
| absent | Save fails or crash before rename, retry on next escalation | absent | `_osrc_fp_escalation_write` |
| pending | Captain releases for another attempt | approved | `_osrc_fp_escalation_approve` |
| pending | Missing or damaged latest file cannot record approval | pending | `_osrc_fp_escalation_approve` |
| approved | Repeat release sees decision, concurrent saves can race | approved | `_osrc_fp_escalation_approve` |

## Landing evidence

Each attempt checks the worker head and current reviews before merging under the repository lock.
Landing checks every commit in each applicable review again after the queue wait and before
publication. Force skips only reviews with no claim, including held and canceled reviews.
A missing approval or changed commit blocks even a forced land once a review starts.
A dry run leaves the target untouched. Retry with the original task or job. Check the target
and PR list first if publication succeeded but the receipt is missing.

Crew uses the same branch and checkout checks for promotion. A failed squash
with unmerged files records `conflict`. Other Git failures record `blocked` and
keep the worker for inspection. Cleanup keeps a switched worker checkout and
only removes a branch after confirming no checkout uses it.

<!-- machine: landing; files: factory-land.sh lib/declared-files.sh lib/declared_files.py lib/land-guards.sh lib/merge-gate.sh lib/git_target.py; start: pending; final: landed pr_opened branch; derived: pending -->

| From | Event | To | Code |
|---|---|---|---|
| pending | Bad task, stale review, failed gate, lock timeout or concurrent change | pending | `_land_run` |
| pending | Unreviewed or flagged irreversible or uncertain choice, or missing history. Review or restore and retry before recovery or publication | pending | `_choice_gate` |
| pending | Job has not finished successfully. Wait or retry the job before final choice import | pending | `_factory_job_ok` |
| pending | Resolve a linked job to its current task. Compare the head to the merge base with the target under the plan lock. Git warnings leave successful checks intact. Failed commands still block | pending | `_factory_declared_files` |
| pending | Branch delivery checks choices again after verification. Hold the plan lock through the scope scan, attempt and branch checks and delivery record. A new conflict, cancellation or timeout requires a fresh attempt | pending | `_land_run` |
| pending | Recheck after setup under the landing lock before publishing. Strict violations, unfinished owners, damaged records and 60s Git timeouts block. Retry or resume after cancellation with a fresh check against the current target | pending | `_factory_declared_files` |
| pending | Cancel, or retry after crash and stale lock cleanup | pending | `_land_cleanup` |
| pending | Checkout or common directory lookup fails | pending | `_land_run` |
| pending | Scratch merge leaves unmerged files | conflict | `_land_merge_failure` |
| pending | Merge fails without confirmed unmerged paths | merge_failed | `_land_merge_failure` |
| merge_failed | Fix the reported Git error and retry | pending | `_land_run` |
| pending | Setup or check edits the tracked tree | tree_changed | `_land_run` |
| pending | Setup fails or times out | setup_failed | `_land_run` |
| pending | Merged check fails or times out | check_failed | `_land_run` |
| conflict | Resolve and retry | pending | `_land_run` |
| tree_changed | Fix command and retry | pending | `_land_run` |
| setup_failed | Fix setup and retry | pending | `_land_run` |
| check_failed | Fix result and retry | pending | `_land_run` |
| pending | Preview passes | dry_run_ok | `_land_run` |
| dry_run_ok | Rerun for real | pending | `_land_run` |
| pending | Deliver just the branch | branch | `_land_run` |
| pending | Publish review request | pr_opened | `_land_run` |
| pending | Persist verified head and target before changing the branch | land_intent | `_land_run` |
| land_intent | Fast-forward or prove containment after a crash | landed | `_land_run` |
| land_intent | Files synced but branch still at the old tip, undo the exact saved merge and repeat the gate | pending | `recover_sync` |
| land_intent | An untracked or ignored file stands where the undo restores one, refuse and name it | land_intent | `refuse_untracked` |
| land_intent | Target or attempt changed, refuse and recheck on retry | pending | `_land_assert_current` |
| land_intent | Named ref, checkout or expected tip cannot be verified during the transaction | pending | `advance` |
| landed | Resume after crash by verifying receipt ancestry | landed | `_land_run` |

## Completion check cache

A poll starts at most one check and may use the last verdict while it runs.
The default cache lifetime is 60 seconds. A missing or damaged cache supplies no pass.

<!-- machine: done_cache; files: lib/done.sh; start: absent; final: done absent; derived: absent checking -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Start or resume after cache loss | checking | `_osrc_done_check` |
| checking | Competing poll uses cached result while lock is fresh | checking | `_osrc_done_check` |
| checking | Lock older than timeout plus 60 seconds no longer consumes capacity | absent | `_osrc_done_check_stale` |
| checking | Nonzero exit or timeout | not-done | `_osrc_done_check_run` |
| checking | Exit zero for unchanged command and directory | done | `_osrc_done_check_run` |
| checking | Cancel contract, late result ignored | absent | `osrc_done_clear` |
| not-done | Retry stale result | checking | `_osrc_done_check` |
| done | Refresh after expiry or runner crash | checking | `_osrc_done_check` |

## Review item

State: `$OSRC_HOME/review/items/<lane>-<sha7>.json`. One in flight, ever.

The lane, full head and registration identify the review. An item without a
registration counts only for a lane or branch without one. A new registration
ignores older items even if removal stopped after deleting the lane record.
Publication replaces an obsolete item or empty reservation atomically. The
reviewer writes `<item>.<registration>.VERDICT` for registered lanes and
`<item>.VERDICT` otherwise, so late verdicts stay with the original review.

<!-- machine: review; files: lib/review.sh; start: queued; final: closed dropped -->

| From | Event | To | Code |
|---|---|---|---|
| queued | `review next`, the reviewer is idle | inflight | `cmd_review` |
| queued | the lane pushed a newer head | superseded | `_osrc_review_supersede` |
| queued | the head already merged | closed | `_osrc_review_item_merged` |
| queued | `review drop` | dropped | `cmd_review` |
| inflight | a readable verdict on the whole change | verdict | `_osrc_review_ingest_locked` |
| inflight | MERGE on part of the change: a full round is due | queued | `_osrc_review_ingest_locked` |
| inflight | MERGE on part of a commit the branch has left | superseded | `_osrc_review_ingest_locked` |
| inflight | two unreadable verdicts | needs-you | `_osrc_review_ingest_locked` |
| inflight | the reviewer is gone: `review rotate`, then `review requeue --force` | queued | `cmd_review` |
| needs-you | `review requeue` | queued | `cmd_review` |
| needs-you | the head already merged | closed | `_osrc_review_sweep_merged` |
| needs-you | the lane pushed a newer head | superseded | `_osrc_review_supersede` |
| superseded | the branch moved back to this commit and passed its check again | queued | `_osrc_review_publish` |
| verdict | `review requeue`, or a MERGE that covered only part | queued | `_osrc_review_ingest` |

- A push while `inflight` or `verdict` marks the item `stale`, so an old MERGE never counts for a new head. If the branch
  moves back to that commit, the mark is cleared once the commit passes its check again, and its review counts again.
  Asking again by hand never revives an old verdict. A replaced review that owed a full round still owes it.
- A head that no check runs for records `review_due`: the READY tip of a lane without a check, or a returning tip that
  already had a review. Every poll retries until that head has a review, so a busy queue cannot lose it.

## Cloud start

The launcher owns the attempt through registration. A log alone cannot prove the provider started
or stopped. Check the dashboard before clearing a warning from `outsourcerer status`.
Once registered, resume by polling the remote lane. A provider-side cancel belongs there.
One start holds an id at a time: `cloud/<id>.starting` names the process that holds it.

<!-- machine: cloud_start; files: lib/cloudrun.sh lib/cloud-claim.sh; start: absent; final: registered orphan; derived: absent registered -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Id is free, or its last starter is proven gone and launched nothing | reserved | `_cloudrun_claim_take` |
| reserved | A second start of the same id is refused | reserved | `_cloudrun_claim_take` |
| reserved | Missing brief, failed gate or consent canceled before launch | absent | `_cloudrun_claim_end` |
| reserved | Starter dies, then a retry takes the id over | reserved | `_cloudrun_claim_take` |
| reserved | Pass gates and open launch log while the reservation is still ours | launching | `_cloudrun_claim_mark` |
| launching | Starter dies before recording a result, warn and refuse a retry | launching | `_cloudrun_claims_lost` |
| launching | Person checks dashboard and clears the reservation | absent | `_cloudrun_claim_say` |
| launching | Link obtained and lane recorded | registered | `_cloudrun_register` |
| launching | Timeout, vehicle failure or registration fails after launch | orphan | `_cloudrun_orphan_note` |
| orphan | Retry refused even if the warning is damaged | orphan | `_cloudrun_start` |
| orphan | Person checks dashboard and clears note before retry | absent | `_cloudrun_orphans` |
| registered | Same id exists, including damaged lane file, refuse duplicate | registered | `_cloudrun_start` |

## GitHub allowance reading

A host and sign-in share one file. Under its lock, a reader refreshes the numbers
and books its call before releasing the lock. A crash can lose a booked call.

<!-- machine: github_reading; files: lib/github_budget.py; start: missing; final: ; derived: missing -->

| From | Event | To | Code |
|---|---|---|---|
| missing | First probe succeeds | fresh | `refresh` |
| missing | Probe fails, permit one diagnostic turn | retry | `refresh` |
| fresh | Reset or five minutes elapsed, new reading succeeds | fresh | `refresh` |
| fresh | Record is corrupt | missing | `load` |
| fresh | Refresh fails | retry | `refresh` |
| fresh | GitHub rate limits a read | retry | `main` |
| retry | New reading after a minute or reset, whichever comes first | fresh | `refresh` |
| retry | Probe still fails, permit one diagnostic turn per interval unless the reserve is reached | retry | `take` |
| missing | Server has no limits, let every lane poll | retry | `refresh` |
| retry | GitHub just refused a read, wait out the minute | retry | `take` |

## GitHub poll order

The queue survives a refresh. A deferred commit read leaves the last poll and
error count alone. A deferred follow-up leaves the new head pending for retry.

<!-- machine: github_turn; files: lib/github_budget.py; start: idle; final: idle expired -->

| From | Event | To | Code |
|---|---|---|---|
| idle | Background poll becomes due | queued | `take` |
| queued | Earlier waiter, pacing delay or reserved calls only | queued | `take` |
| queued | First in line with room or a manual poll | idle | `take` |
| queued | Lane removed or no longer polling | expired | `admit` |
| expired | Lane polls again | queued | `take` |

## Remote lane

Work Outsourcerer cannot attach to. Record: `$OSRC_HOME/remote/<id>.json`. The state is always worked out from
that record, without the network.

<!-- machine: lane; files: lib/remote.sh; start: live; final: done gone -->

| From | Event | To | Code |
|---|---|---|---|
| live | the tip is READY and its check passed | ready | `_osrc_remote_state_rec` |
| live | tree or RESULT read failed, keep the previous head for the next poll | live | `_osrc_lane_evidence_error` |
| live | branch deleted without a merge (an approval alone is not one), failing check, or a failing result | failed | `_osrc_remote_state_rec` |
| ready | a push that is not READY, CHANGES, or sent back for proof | live | `_osrc_remote_state_rec` |
| ready | MERGE or BLOCK, or the head already landed | done | `_osrc_remote_state_rec` |
| failed | a new push | live | `_osrc_remote_state_rec` |
| live | no push and no review verdict for a day: listed as stale, shown as parked, not counted as working | live | `_osrc_lane_moving` |
| live | deleted head is in the configured base, even without a review item | done | `_osrc_remote_state_rec` |
| failed | deleted head has a landed record, merged review, base ancestry, or approval and a merged PR matching repo, branch, full head and base | done | `_osrc_remote_state_rec` |
| live | `lane rm` under the poll lock, after any collection and enqueue | gone | `osrc_remote_state` |
| failed | `lane rm` | gone | `osrc_remote_state` |
| ready | `lane rm` | gone | `osrc_remote_state` |

## Remote check

Registration, removal and polling through review enqueue all hold the lane lock.
When the recorded owner is provably dead, the mutex reaper retires the empty
lock directory immediately under its guard. Only an ownerless directory uses
the age limit (over 300 seconds by default). A linked parent or target blocks
check removal or proof reset before the lane is retired.
A new lane has `check: null` until its first check. Each check has its own checkout,
log and result under `remote/checks/<id>/`.
The run name includes the registration. Only pre-existing lanes without a registration
read the old head-based result, until their next check starts. A recorded pid
must match its saved UTC start time. If no pid was saved, allow a late
result for the check timeout (default 900 seconds) twice, since a run can hold two checks, plus 60 seconds. Expiry records a failure
without signaling or relaunching an unidentified process. Only a current passing head queues review.

<!-- machine: remote_check; files: lib/remote.sh; start: absent; final: done -->

| From | Event | To | Code |
|---|---|---|---|
| absent | READY needs a check | running | `_osrc_lane_check_start` |
| absent | Cannot fetch branch, record 125 | done | `_osrc_lane_check_start` |
| running | Resume polling without result, runner live or within grace | running | `_osrc_lane_check_collect` |
| running | Another run can only publish to its own result path | running | `_osrc_lane_check_result` |
| running | A new READY push starts a separate check, retiring the previous run | running | `_osrc_lane_check_start` |
| running | Pass, failure, timeout, canceled runner or invalid result | done | `_osrc_lane_check_collect` |
| running | No result and the recorded pid is gone or reused, record 125 | done | `_osrc_lane_check_collect` |
| running | No result and no start time to compare: wait for twice the time limit plus a minute, then record 125 | done | `_osrc_lane_check_collect` |
| running | Crash before pid saved, missing result past grace or damaged timestamp without pid | done | `_osrc_lane_check_collect` |
| running | Removed before setup or proof publication, ownership check fails | absent | `_osrc_lane_owns_check` |
| running | Removed during execution, the runner sees its lane or folder gone and stops its own group | absent | `_osrc_lane_check_run` |
| done | `lane rm` | absent | `_osrc_lane_rm` |
| done | Poll repairs a missing review after a current pass, even while network polling is throttled. Only an existing item earns a queued event | done | `_osrc_lane_review_pass` |
| done | Retry on a new READY head | running | `_osrc_lane_check_start` |

## Sent job

A job this computer sent to another one. Record: `$OSRC_HOME/machines/jobs/<id>.json`. `known` keeps the last
state the other side confirmed; answers that arrive late never move it back. **Only `refused` or `canceled` means
the work may run somewhere else.** `bg --on` saves the destination before sending. A finished job
stays unknown here until its branch arrives and Git verifies its head and base.

<!-- machine: sent; files: lib/machine.sh lib/load-places.sh lib/machine-cli.sh; start: choosing; final: local refused done failed blocked canceled; derived: choosing -->

| From | Event | To | Code |
|---|---|---|---|
| choosing | auto fits here, checkout cannot move or no worker qualifies before timeout | local | `_machine_route` |
| choosing | named worker or best eligible worker, save destination before sending | offered | `_machine_offer` |
| offered | the other computer saved the job | accepted | `_machine_apply` |
| offered | confirmed loss of room, auto can fall back locally under a new id | refused | `_machine_apply` |
| unknown | same id retried, host confirms it refused the offer | refused | `_machine_sync` |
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

<!-- machine: hosted; files: lib/machine-host.sh lib/machine-worker.sh; start: absent; final: refused done failed blocked canceled; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | offer | accepted | `_mhost_offer` |
| absent | fresh check finds no room, save the reason and reserve this id against retries | refused | `_mhost_offer` |
| absent | withdrawal: reserves the id | refused | `_mhost_withdraw` |
| absent | cancel: reserves the id | canceled | `_mhost_cancel` |
| accepted | one worker takes it | running | `_mhost_start` |
| accepted | Still unclaimed after 300 seconds | failed | `_mhost_expire` |
| accepted | cancel | canceled | `_mhost_cancel` |
| running | finished | done | `_mhost_end` |
| running | failed | failed | `_mhost_end` |
| running | launcher died, resume tracking the linked background job | running | `_mhost_reconcile` |
| running | Missing job or no link 300 seconds after start | failed | `_mhost_reconcile` |
| running | needs a person | blocked | `_mhost_end` |
| running | cancel | canceling | `_mhost_cancel` |
| canceling | the worker stopped | canceled | `_mhost_end` |
| canceling | the worker finished first | done | `_mhost_end` |
| canceling | linked job failed before cancellation | failed | `_mhost_end` |
| canceling | linked job blocked before cancellation | blocked | `_mhost_end` |

## Managed session registry

The last event for a session in `sessions/registry.jsonl` carries its process identity.
Writes use the ledger lock. Reaping rechecks identity and generation under that lock.
Advisory effort records do not prove a new engine started.

<!-- machine: registry; files: outsourcerer.sh lib/leanlaunch.sh; start: absent; final: ended; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Launch or resume records a start | started | `_session_registry_append` |
| absent | Registry failure or launch timeout, tear down and retry | absent | `_session_launch_cleanup` |
| started | Recorded engine has ended while the pane runs a program, record that program | started | `_session_endpoint_settle` |
| started | Recorded engine has ended within ten minutes of the start and the pane runs the provider's own CLI, record that CLI under the registry lock | started | `_session_engine_renew` |
| started | Pane runs nothing after the retries, tear down | ended | `_session_launch_cleanup` |
| started | Effort recorded without relaunch | advisory | `_session_registry_append` |
| started | Effort relaunch | running | `_session_registry_append` |
| started | Original account unavailable, leave the pane running | started | `_osrc_session_relaunch_gated` |
| running | Original account unavailable, leave the pane running | running | `_osrc_session_relaunch_gated` |
| advisory | Original account unavailable, leave the pane running | advisory | `_osrc_session_relaunch_gated` |
| advisory | Relaunch takes effect | running | `_session_registry_append` |
| running | Advisory effort update | advisory | `_session_registry_append` |
| started | Cancel or close | ended | `_session_registry_end` |
| advisory | Close after advisory change | ended | `_session_registry_end` |
| running | Close after relaunch | ended | `_session_registry_end` |
| started | Crash, still the same dead process | ended | `_session_registry_reap_one_if_current` |
| running | Crash after relaunch | ended | `_session_registry_reap_one_if_current` |
| advisory | Crash after advisory change | ended | `_session_registry_reap_one_if_current` |
| ended | Reuse name with fresh start | started | `_session_registry_append` |
| ended | Archive before dropping an ordinary end or expired main under lock | absent | `_session_registry_compact` |
| started | Ignore torn last line, abort compaction on invalid complete record | started | `_session_registry_compact` |

## Ownership and handover

An empty `owners/<session>/<target>` file is enough. Its contents have no meaning. Adoption
moves targets individually. A crash can split the list, so inspect `adopt --list` and retry.
The session's reminder count and warning stay behind.

<!-- machine: owner; files: lib/handover.sh lib/stopguard.sh lib/plan-auto.sh lib/supervise_dedupe.sh; start: absent; final: absent; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Register work or restore a plan marker | owned | `_owner_record` |
| absent | Missing session, failed write or missing old marker | absent | `_owner_record` |
| owned | Adopt into another session or collapse duplicate | owned | `cmd_adopt` |
| owned | Another adopter moved it first, check destination before retry | owned | `cmd_adopt` |
| absent | Adopt a session that owns nothing but left unread results | owned | `cmd_adopt` |
| owned | Completion logging fails or lock busy, retry later | owned | `cmd_stop_guard` |
| owned | Terminal result including timeout or cancel logged, or target gone | absent | `cmd_stop_guard` |
| owned | Its result was printed and saved, or was already delivered | absent | `_sv_drop_owned` |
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

## Reminder cooldowns

Card freshness and underused capacity have separate clocks. The card marker defaults to 30 minutes
and underuse to 1,800 seconds per key. Neither is a pending job to cancel. Two readers can both remind
before either saves. A crash or lost timestamp can repeat a reminder.

<!-- machine: reminder; files: lib/card_fresh.sh lib/underused.sh; start: due; final: due; derived: due -->

| From | Event | To | Code |
|---|---|---|---|
| due | Stale card or decision, touch session marker | card-nag | `_sg_card_nag` |
| due | Spare capacity, save key and time | seen | `_sv_uu_once` |
| due | Plan cash limit prevents another worker, skip advice | due | `_sv_underused` |
| due | Marker write failed, skip and retry | due | `_sg_card_nag` |
| card-nag | Interval passes or no usable marker on resume | due | `_sg_card_nag` |
| seen | Interval passes or timestamp missing or damaged | due | `_sv_uu_once` |

## Session screen

Each observation starts from unknown. These readings carry no lock or file.
Concurrent reads, retry or resume after a crash simply sample the pane again. Cancel and
timeout belong to the command reading it.

<!-- machine: screen; files: lib/screen.sh; start: unknown; final: dead -->

| From | Event | To | Code |
|---|---|---|---|
| unknown | Empty, unreadable or unrecognized pane | unknown | `_osrc_screen_analyze_text` |
| unknown | Busy indicator | working | `_osrc_scr_set` |
| unknown | Finished turn | idle | `_osrc_scr_set` |
| unknown | First turn or unsent text | composer | `_osrc_scr_set` |
| unknown | Permission or trust prompt | approval | `_osrc_scr_set` |
| unknown | Picker or prose question | question | `_osrc_scr_set` |
| unknown | Text blocks menu input | menu-unsent | `_osrc_scr_set` |
| unknown | Confirmed quota banner | limit | `_osrc_screen_analyze_text` |
| unknown | Pane exited | dead | `osrc_screen_report` |
| working | Next sample | unknown | `_osrc_scr_reset` |
| idle | Next sample | unknown | `_osrc_scr_reset` |
| composer | Next sample | unknown | `_osrc_scr_reset` |
| approval | Next sample | unknown | `_osrc_scr_reset` |
| question | Next sample | unknown | `_osrc_scr_reset` |
| menu-unsent | Next sample | unknown | `_osrc_scr_reset` |
| limit | Next sample | unknown | `_osrc_scr_reset` |

## Session menu queue

Each file in `sendq/<session>` holds one message. Its claim name records the phase, pid,
UTC start time and a checksum. A flush checks claims even when no other messages are
waiting. There is no age timeout or per-message cancel. A stopped flusher is recovered
on the next flush only when its death or pid reuse is proven.

An uncertain submission needs a person. Check the saved message and pane history first.
Use the exact `outsourcerer session queue <session> <ticket> resend` or
`outsourcerer session queue <session> <ticket> drop` from the wake notice. Resend queues
one new attempt. Drop archives the bytes. Damaged claims stay available for inspection.

<!-- machine: send_queue; files: lib/composer_menu.sh lib/send_queue.sh lib/send.sh; start: absent; final: submitted dropped damaged; derived: absent submitted -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Publish fails or crash before link, no visible message | absent | `osrc_sendq_put` |
| absent | Open menu, queue or retry | msg | `osrc_sendq_put` |
| msg | Lock timeout or busy flusher, wait | msg | `_sendq_locked` |
| msg | Rename and sync before any key | claimed | `_sendq_take` |
| claimed | Live or unreadable owner, wait | claimed | `_sendq_recover` |
| claimed | Answer a menu over the saved draft without queueing a second copy | claimed | `_osrc_composer_unblock_locked` |
| claimed | Before Enter, failure, menu, or dead owner after crash or cancel | msg | `_sendq_return` |
| claimed | Retry sees a different draft or cannot read the composer, leave it untouched | msg | `_managed_session_send` |
| claimed | Type into an empty composer or resume an exact draft, save phase before Enter | submitting | `_sendq_submitting` |
| submitting | Verified or text left composer, retire intact claim | submitted | `_sendq_finish` |
| submitting | Live or unreadable owner, wait | submitting | `_sendq_recover` |
| submitting | Crash, cancel, timeout or failed verification, retain for a decision | uncertain | `_sendq_review` |
| claimed | Dead legacy owner without an Enter boundary | uncertain | `_sendq_recover` |
| claimed | Invalid metadata or checksum, set aside | damaged | `_sendq_review` |
| submitting | Invalid metadata or checksum, set aside | damaged | `_sendq_review` |
| damaged | Publish one wake, retry failed notification on resume | damaged | `_sendq_notice` |
| uncertain | Publish one wake, retry failed notification on resume | uncertain | `_sendq_notice` |
| uncertain | Explicit resend | msg | `_sendq_decide` |
| uncertain | Explicit drop | dropped | `_sendq_decide` |

## Delivery obligations

A locked admission reserves one id. An external reply reuses its id for identical text,
while a managed send gets a fresh id. Missing ledger means no history. The reader skips
bad lines. A settled id has no automatic replay, even on cancel or retry.
The sender records its own pid and UTC start time before taking any action in the pane.
A sender whose start time cannot be read still sends, and its reservation is never taken over.
There is no expiry. Retry checks the last row under the ledger lock and replaces a dead
owner in one append. A missing, invalid or unreadable identity never authorizes replay.

<!-- machine: obligation; files: lib/send.sh outsourcerer.sh; start: absent; final: submitted delivery_unknown pending; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Lock timeout or write failure before admission | absent | `_obligation_lock` |
| absent | Reply or model restore cannot lock or confirm endpoint, safe to retry | absent | `_endpoint_mutation_lock` |
| absent | Admit once after endpoint check for reusable ids | pending | `_obligation_admit` |
| pending | Live or unproven owner, lock timeout or failed intent write, refuse keys | pending | `_obligation_admit` |
| pending | Retry after crash or cancel, prove death or pid reuse and recheck before replacing owner | pending | `_obligation_admit` |
| pending | Save intent under endpoint lock before even a reset key | typing_started | `_obligation_append` |
| typing_started | Receipt or screen confirms submission | submitted | `_managed_session_send` |
| typing_started | Failed verification, timeout, signal or uncertain submit | delivery_unknown | `_obligation_delivery_unknown` |
| typing_started | Heartbeat resumes after interrupted typing | delivery_unknown | `_obligation_recover_stranded` |
| delivery_unknown | Refuse replay | delivery_unknown | `_obligation_admit` |
| submitted | Refuse replay | submitted | `_obligation_admit` |

## Wake queue

One event id joins the queue and acknowledgment logs. A missing log starts empty.
Delivery can repeat after a crash or a competing drain. The heartbeat logs first, then
acknowledges after attached output succeeds. External notification is best effort.
Canceling the source job does not retract a queued event.

<!-- machine: wake; files: lib/wake_log.sh; start: absent; final: acked; derived: absent -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Append event under queue lock | queued | `_wake_append` |
| absent | Invalid id or lock timeout, retry | absent | `_wake_append` |
| queued | Failed log, attached output failure or crash before acknowledgment | queued | `_wake_consume` |
| queued | Delivery complete. Preserve all blocked paths and owners through verification, automatic landing and land stage holds | acked | `_wake_ack` |
| queued | Preserve pending entries, set damaged lines aside, abort when a log cannot be read | queued | `_wake_queue_compact` |
| acked | Remove consumed rows, racing append waits | absent | `_wake_queue_compact` |
| acked | Retire old acknowledgment before reusing id | absent | `_wake_rearm_id` |
| queued | Resume after restart, skip damaged lines | queued | `_wake_drain` |

## Lane inbox

Each reader has a cursor per mailbox. Appenders lock the box and drains lock the reader.
An absent or nonnumeric cursor starts at zero. Damaged message lines are skipped.

Direct sends check the engine before taking either tracking lock. They lock
reply tracking in byte order. Under both locks they check each inbox cursor
for direct mail from the recipient. A send to the shared orchestrator box
takes the sender's tracking lock before the mailbox lock so it cannot slip
between an owner's check and reply.
Broadcast copies carry `broadcast: true`. Unmarked older copies count as direct.
They recheck session and engine identities and lock the destination mailbox
before releasing either tracking lock. They never lock a reader cursor.
Failed delivery returns nonzero.
`msgs/<sender>.await/p-<recipient>.pending` records one outstanding question per pair.
The inbox derives notices from current evidence. It acknowledges them after printing.
An interrupted send between mailbox append and tracking can leave stale or missing
tracking. Send again to renew it. Jobs publish a complete identity token once
per directory. A token failure leaves mail delivered with a tracking warning.
The inbox retires questions from previous sender jobs. Before replacing the
registry, compaction saves session endings in `msgs/session-ends.json`, keyed by
session, harness pid and start time. Only a matching pending generation can use
a receipt. This covers sends still in progress and names already reused.
The engine identity takes priority over the pane shell. Compaction keeps the
original launch time for the 600-second renewal window. A failed renewal check
keeps the question open for another poll.

<!-- machine: inbox; files: lib/lanemsg.sh lib/lane_replies.sh lib/worker_mail.sh lib/worker_mail.py; start: absent; final: read; derived: absent unread awaiting paused notice -->

| From | Event | To | Code |
|---|---|---|---|
| absent | Append message | unread | `_ol_msg_write` |
| absent | Failed append or lock timeout, retry | absent | `_ol_msg_write` |
| unread | Peer mail in personal or shared inbox, exit 3 until read | unread | `_ol_check_unread_peer` |
| awaiting | Peer tries to reply before reading, question stays open | awaiting | `_ol_check_unread_peer` |
| unread | Peek, cancel wait, failed output or crash before marking, may repeat | unread | `_ol_inbox_drain` |
| unread | Preview once per message per worker every 600 seconds, inspect after exit or quote in a retry or resume | unread | `_ol_mail_render` |
| unread | Team worker, detached helper, nested job, or a hidden process list outside the job's own folder. Show nothing | unread | `_ol_worker_preview` |
| unread | Read-only mailbox keeps the shown record in temp. Without either, or with a record owned by someone else, the preview repeats | unread | `shown_record` |
| unread | Another command from the same worker holds the record. Show nothing, the next command tries again | unread | `preview_lock` |
| unread | Save high water mark after printing | read | `_ol_read_set` |
| read | Resume with missing or damaged cursor | unread | `_ol_read_get` |
| read | Second reader sees saved cursor | read | `_ol_inbox_drain` |
| absent | Direct message to another lane | awaiting | `_ol_direct_locked` |
| awaiting | Live, missing or uncertain evidence, busy registry, timeout or cancelled wait | awaiting | `_ol_reply_state` |
| awaiting | Matching session ending after compaction or name reuse | notice | `_ol_session_ending` |
| awaiting | Direct reply clears the question | read | `_ol_direct_locked` |
| awaiting | Recipient stops, pauses, fails, finishes or is replaced | notice | `_ol_notices` |
| awaiting | Sender job replaced, retire old tracking | read | `_ol_notices` |
| paused | Sender job replaced, retire old tracking | read | `_ol_notices` |
| notice | Peek, failed output or crash before acknowledgment, check evidence again | awaiting | `_ol_notices` |
| notice | Print a resumable wait once and keep watching | paused | `_ol_ack_notices` |
| paused | Recipient ends after a pause | notice | `_ol_notices` |
| paused | Direct reply clears the question | read | `_ol_direct_locked` |
| paused | Send another direct message | awaiting | `_ol_direct_locked` |
| notice | Print and acknowledge the ending | read | `_ol_ack_notices` |
| read | Send another direct message, including after resume | awaiting | `_ol_direct_locked` |

## File leases

`leases.json` holds one array. Membership and the expiry time determine ownership. The ledger
lock covers the conflict check and replacement. A missing or empty file means no leases.

<!-- machine: lease; files: lib/lease.sh; start: free; final: free; derived: free -->

| From | Event | To | Code |
|---|---|---|---|
| free | Claim a path or glob | held | `_osrc_lease_claim` |
| free | Lock timeout, damaged ledger or crash before rename, repair and retry | free | `_osrc_lease_live` |
| held | Another holder races for overlapping path, refuse even on retry | held | `_osrc_lease_claim` |
| held | Holder resumes in time, renew from now | held | `_osrc_lease_extend` |
| held | Cancel with release or release --all | free | `_osrc_lease_release` |
| held | Expiry, including after holder crash | free | `_osrc_lease_live` |
| held | Damaged entry or failed replacement, keep ledger intact | held | `_osrc_lease_write` |

## Folder claim

Manual claims and requested build folders start with a pending condition. An already
ended owner, existing tag, elapsed deadline or already idle tree is refused
without replacing a claim. After a background or plan job ends, a detached
worker can record its marked output in a verified manifest worktree. This
claim starts with a terminal job receipt and cannot replace another claim.
All transitions leave the folder in place.

A merge requires the branch tip in the base. The claim remembers the latest
tip seen outside the base, at registration or during a check. Later tips must
descend from it. Without that observation, only a new tip off the base's
first-parent chain proves a merge. A fast-forward between checks looks like
an update from the base. Use `disk release` for that case or a squash merge.

Checks read live records first. Before job gc or registry compaction drops
an end, it archives the result. A failed archive write stops that removal.
An unreadable journal skips trimming for the pass. Unknown session ends stay
in the registry. Only manual release persists across changes to the evidence.

<!-- machine: folder; files: lib/disk_sweep.py lib/disk_own.py; start: claimed; final: ended -->

| From | Event | To | Code |
|---|---|---|---|
| claimed | Record the first claim or renew it | claimed | `register` |
| claimed | Allocate a build folder on request | claimed | `build_dir` |
| claimed | Job-end worker records marked output, first check confirms terminal job | ended | `claim_output` |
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

The sweep starts **off**. A missing claims directory or switch keeps it off,
including after upgrades. Existing valid `own` and `on` settings survive.
Only `configure` writes the switch. Type `disk sweep own` to enable only
Outsourcerer's output or narrow a previously broad scope. Both `own` and
`on` require the matching phrase in a foreground terminal outside a lane,
agent or plan. Preview never advances the cursor or resumes an intent.
Off stops admission immediately. A crash before intent leaves nothing to recover.
After intent, the next enabled pass checks both names under the claim lock.
The detached worker budgets 25 seconds and 3 slots. It stops after the
first large folder. Hard links share data across names. Symlinks are
checked and unlinked by their own identity. Neither blocks recovery.

After 24 hours of busy skips, a worker with idle CPU and disk priority may
check one build folder. Unknown load always stops removal. At normal free
space a manifest worktree also needs a terminal lane record at least seven
days old and the pressure policy's merged and clean proof. This path keeps
the branch and uses Git's existing worktree removal and log. Without a job
or loop record, preview points to `cleanup` for manual review.

<!-- machine: sweep; files: lib/disk_pass.py lib/disk_sweep.py lib/disk_lanes.py; start: off; final: removed kept interrupted -->

| From | Event | To | Code |
|---|---|---|---|
| off | Missing claims directory or first claim | off | `switch` |
| own | Hand claim, adopted or watched output, keep for review | kept | `run_pass` |
| own | Check automatic job output or allocated build directory | checking | `inspect_one` |
| own | Resume only an intent inside the current scope | interrupted | `recover` |
| own | Explicit off, damaged or missing switch | off | `switch` |
| own | Person confirms all claims | on | `configure` |
| own | Busy or unknown load, wait for a later pass | own | `admit` |
| own | Seven-day worktree passes the same merged-lane proof | removed | `reclaim` |
| on | Seven-day worktree passes the same merged-lane proof | removed | `reclaim` |
| off | Missing or damaged switch, off, renewal, crash or busy machine | off | `switch` |
| off | Person confirms `disk sweep own` | own | `configure` |
| off | Person confirms `disk sweep on` for all claims | on | `configure` |
| on | Person confirms `disk sweep own` to narrow cleanup | own | `configure` |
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
| interrupted | Original intact in own scope, retry later | own | `recover` |
| interrupted | Renewal or ambiguous identity, keep and report | kept | `recover` |
| interrupted | Verified private directory and unchanged claim, resume | removing | `finish` |
| interrupted | Removal complete, reconcile receipt once | removed | `receipt` |
| kept | Off or damaged switch | off | `switch` |
| kept | Next own pass rechecks ownership | own | `switch` |
| removed | Next own pass starts fresh | own | `switch` |
| kept | Renewal, crash, busy or next pass, recheck from scratch | on | `run_pass` |
| removed | Off or damaged switch | off | `switch` |
| removed | Renewal, crash, busy or next pass, never reuse a verdict | on | `run_pass` |

## Disk pause records

Before STOP, publish and flush two independent receipts with each pid, UTC start time
and process group. Jobs use `disk-paused` and `disk-paused.identity` in the job folder.
Registered lanes use `disk-policy/paused/` and `disk-policy/identities/`. A checksum
covers the entire list so a truncated copy cannot hide a child. A pid gets a signal only while
its start time matches. A job's own group is signaled with its verified leader, so a child
started after the list was read is frozen too. A reused leader number never gets a signal.

`outsourcerer disk status` lists stopped processes with fewer than two agreeing copies.
Zero means investigate manually. A job tree helps find stopped work but cannot authorize
a signal. `outsourcerer disk resume` uses either intact copy and banks the interval once.
The listing has an eight-second limit. The heartbeat can restart a needed
monitor independently, even when the listing times out. The [disk sweep](#disk-sweep)
has its own switch.

<!-- machine: disk_pause; files: lib/disk_policy.sh lib/disk_claims.sh lib/disk_bank.sh lib/disk_identity.sh lib/disk_stopped.py; start: running; final: running; derived: running uncertain -->

| From | Event | To | Code |
|---|---|---|---|
| running | Record write or readback fails, retry next tick | running | `_osrc_disk_rec_write` |
| running | Below floor, publish both receipts under lock for job or registered lane | recorded | `_osrc_disk_publish` |
| running | Write, sync or lock fails before STOP | running | `_osrc_disk_publish` |
| recorded | Check identity again and stop each process | paused | `_osrc_disk_stop_rec` |
| recorded | Monitor dies before or during STOP, resume verified processes | resuming | `_osrc_disk_resume_rec` |
| paused | One receipt missing or damaged, list with one matching copy | paused | `_osrc_disk_audit_one` |
| paused | Neither copy agrees with a stopped process, display only | uncertain | `_osrc_disk_audit` |
| uncertain | Identity missing or conflicting, refuse signal on retry | uncertain | `_osrc_disk_choose` |
| uncertain | Intact identity available again | resuming | `_osrc_disk_reserve_resume` |
| paused | Between floors, hold without a timer | paused | `_osrc_disk_monitor_tick` |
| paused | Manual resume, recovered space or unreadable disk sample | resuming | `_osrc_disk_resume_rec` |
| paused | Cancel, terminal job or recorded work gone | resuming | `_osrc_disk_record_sweep` |
| resuming | Resumer crashes, recover abandoned claim | paused | `_osrc_disk_rec_taken` |
| resuming | Continue failed, restore record for retry | paused | `_osrc_disk_resume_rec` |
| resuming | Resume completes | running | `_osrc_disk_resume_rec` |
| paused | Concurrent resume won, undo racing stops | running | `_osrc_disk_stop_rec` |

## Cleanup decisions

Every scan derives a verdict per manifest entry. Apply checks again at deletion time.
Acknowledging the ASK set only affects the launch gate. No timeout or acknowledgment makes an item safe.

<!-- machine: cleanup; files: lib/cleanup.sh lib/cleanup_guard.py; start: recorded; final: GONE; derived: recorded -->

| From | Event | To | Code |
|---|---|---|---|
| recorded | Damaged manifest entry or uncertain ownership | ASK | `_osrc_cleanup_items` |
| recorded | Finished, collected and eligible | SAFE | `_osrc_cleanup_verdict` |
| recorded | No path or branch | GONE | `_osrc_cleanup_verdict` |
| ASK | Review and acknowledge, no deletion | ASK | `_osrc_cleanup_ack` |
| ASK | Conditions change before retry | SAFE | `_osrc_cleanup_verdict` |
| SAFE | Owner returns or item becomes busy | ASK | `_osrc_cleanup_apply` |
| SAFE | Unimported choices stop removal. Retry after import succeeds | SAFE | `checked` |
| SAFE | Cancel, failed removal or crash before removal, rescan | SAFE | `_osrc_cleanup_apply` |
| SAFE | Fresh verdict allows removal | GONE | `_osrc_cleanup_apply` |
| ASK | Resume after concurrent removal | GONE | `_osrc_cleanup_verdict` |

## Cleanup acknowledgment

The launch gate compares the current ASK list hash with the last acknowledgment.
It has no timer or cancellation command. The critical disk floor still applies.

<!-- machine: cleanup_ack; files: lib/cleanup.sh; start: unreviewed; final: unreviewed; derived: unreviewed -->

| From | Event | To | Code |
|---|---|---|---|
| unreviewed | Acknowledge current path and kind list | ask-ack | `_osrc_cleanup_ack` |
| unreviewed | No items, no acknowledgment needed | unreviewed | `_osrc_cleanup_ack` |
| unreviewed | Invalid destination or failed save, report failure and retry scan | unreviewed | `_osrc_cleanup_ack` |
| ask-ack | Crash before rename leaves previous list hash | ask-ack | `_osrc_cleanup_ack` |
| ask-ack | Same list on resume, including concurrent identical acknowledgments | ask-ack | `_osrc_disk_gate` |
| ask-ack | Changed list, missing or damaged hash | unreviewed | `_osrc_disk_gate` |

## Proof for the current head

The check record and failure counter have different lifetimes. A valid stamp requires the same
checkout and head. Review-only methods leave the counter alone and still require review.
A canceled run returns 125 without emitting a previous stamp. The old record can remain on disk.
Remote proof requires the current registration. A background writer checks run ownership
under the lane lock before pinning the base or saving proof and rounds.

<!-- machine: proof_stamp; files: lib/proof.sh; start: missing; final: passed; derived: stale -->

| From | Event | To | Code |
|---|---|---|---|
| missing | Failed command, timeout, dirty tree or guard refusal | failed | `_osrc_proof_exec` |
| missing | Run accepted and stamp saved | passed | `_osrc_proof_exec` |
| failed | Retry succeeds | passed | `_osrc_proof_exec` |
| passed | Changed checkout or head | stale | `osrc_proof_gate` |
| passed | Registration ended, even at the same head | stale | `_osrc_proof_current` |
| stale | Registration starts with a fresh pin and proof history | missing | `osrc_proof_remote_register` |
| passed | Retry canceled before saving, previous record unchanged | passed | `_osrc_proof_run` |
| passed | Later check fails | failed | `_osrc_proof_exec` |
| stale | Resume with a new run | passed | `_osrc_proof_exec` |
| passed | Missing or damaged proof cannot establish a pass | missing | `osrc_proof_gate` |

## Proof rounds

`proof/<lane>/rounds.json` counts failures across heads. The default cap is three. Only a
verified pass clears failures automatically. The gate also requires successful proof for this
checkout and head. One run at a time saves its count and proof, under a lock per lane that a dead
holder gives up. A failed proof is saved before its count, so a crash between them can lose that
count but cannot leave an older pass standing.

<!-- machine: proof_round; files: lib/proof.sh; start: clear; final: stopped; derived: clear retry -->

| From | Event | To | Code |
|---|---|---|---|
| clear | No rounds yet, or cancel before saving | clear | `_osrc_proof_rounds` |
| clear | Failed check, timeout counted as failure or stale hand-in | retry | `_osrc_proof_note_fail` |
| retry | Still under cap, duplicate key or unverified method | retry | `_osrc_proof_exec` |
| retry | Verified pass | clear | `_osrc_proof_note_pass` |
| retry | New remote registration starts a separate round count | clear | `osrc_proof_remote_register` |
| stopped | Another run that was already going passes | stopped | `_osrc_proof_settle` |
| retry | Failure reaches cap or damaged rounds on resume | stopped | `_osrc_proof_rounds` |
| clear | Cap of one reached or damaged record after crash | stopped | `_osrc_proof_rounds` |
| stopped | Retry refused even with an earlier good stamp | stopped | `osrc_proof_gate` |
| stopped | Person reviews and runs proof reset | clear | `cmd_proof` |
| stopped | A separate remote registration starts with no failed rounds | clear | `osrc_proof_remote_register` |

## Default proof observations

Each hand-in records what enforcement would have done for that head. Observations
never spend proof rounds. A retry keeps the earlier evidence for the report.

<!-- machine: observation; files: lib/proof_observe.py; start: pending; final: passed flagged; derived: pending -->

| From | Event | To | Function |
|---|---|---|---|
| pending | checks pass on the exact head | passed | `osrc_proof_observe` |
| pending | missing evidence, failure, timeout or cancelled check | flagged | `osrc_proof_observe` |
| pending | interrupted before recording, resume or retry | pending | `osrc_proof_observe` |
| pending | No misses after 30 distinct hand-in heads and 30 days, skip that check until a base rule edit or an in-flight miss | pending | `osrc_proof_observe` |
| pending | A miss found before retirement still counts when saved afterward | flagged | `osrc_proof_observe` |

## Settled answers and review guards

An explicit `paid`, `money`, `irreversible`, `delete`, `access`, `publish` or `public` risk
requires a person. So does an interrupted plan with `pending_risk` still set.
Risk words and nonlocal delivery only exclude learning and matching.
For all personal rule changes, a registered orchestrator can relay the person's words.
Refused relays leave the rule unchanged. A successful relay records the session and quote.

<!-- machine: rules; files: lib/rules.py; start: learning; final:  -->

| From | Event | To | Function |
|---|---|---|---|
| learning | Two matching personal answers | draft | `_rules` |
| learning | First open review finding or failed factory review passes secret scan | observe | `_rules` |
| learning | Secret or scan failure. Warn, omit the finding and retry with clean evidence | learning | `review` |
| draft | Different personal answer, start over | learning | `_rules` |
| draft | Person accepts in terminal or through registered orchestrator | active | `cmd_rules` |
| draft | Invalid relay, managed terminal or canceled confirmation. Retry with the same ID outside jobs, delegates and lanes | draft | `cmd_rules` |
| draft | Cancel by deleting | deleted | `cmd_rules` |
| active | Matching safe hold, save receipt | active | `_rules` |
| active | Different personal answer, start over | learning | `_rules` |
| active | Forget an example or record a conflicting decision | learning | `cmd_rules` |
| draft | Forget an example or record a conflicting decision | learning | `cmd_rules` |
| active | Pause or undo, restore hold on undo before work starts | draft | `cmd_rules` |
| active | Delete | deleted | `cmd_rules` |
| observe | Person refines the literal | observe | `cmd_rules` |
| observe | Person enables enforcement | enforce | `cmd_rules` |
| observe | No hits after 30 scans and 30 days | retired | `_rules` |
| observe | Counter write fails or times out, report matches in observe mode without counts. Retry interrupted or canceled scans next run | observe | `_rules` |
| enforce | No hits, suggest retirement only. Retry interrupted scans on next run | enforce | `_rules` |
| retired | Person resumes observation with fresh counters | observe | `cmd_rules` |
| retired | Replay of any recorded verdict leaves counters and finding unchanged | retired | `_rules` |
| retired | A finding from an unseen review head restores the check with fresh counters | observe | `_rules` |
| retired | A scan already underway found a match, keep counts and record the hit | observe | `_rules` |
| retired | Person confirms enforcement of the unchanged guard shown just before retirement | enforce | `cmd_rules` |
| observe | Ignore scans from before a reset. Counter updates alone preserve pending edits | observe | `_rules` |
| retired | Delete | deleted | `cmd_rules` |
| enforce | Person pauses enforcement | observe | `cmd_rules` |
| observe | Delete | deleted | `cmd_rules` |
| enforce | Delete | deleted | `cmd_rules` |
| deleted | Ignore matches for 30 days | deleted | `_rules` |
| deleted | Resume learning on fresh evidence after 30 days | learning | `_rules` |
| learning | Failure or lock timeout, retry on next answer or review | learning | `_rules` |

## Mistakes on review guards

Guard mode and mistake status are independent. Older guards start open. Deleting the
guard removes its mistake and proof history with it.

<!-- machine: mistakes; files: lib/rules.py; start: open; final:  -->

| From | Event | To | Function |
|---|---|---|---|
| open | Person confirms a project commit other than a finding or its ancestor, with a live guard or a regular test added or changed there | fixed | `cmd_rules` |
| open | Guard records HEAD without a history walk or uncertainty. If HEAD cannot be read, nothing is recorded. Missing proof, cancel, failure or timeout leaves the rule open. Retry with the same ID | open | `cmd_rules` |
| fixed | A new review finding on a descendant of the fix, or an unseen non-merge descendant in the checked range that owns a matching line at HEAD, with more copies than at the fix. Keep proof, save qualifying commits and queue one notice | returned | `_rules` |
| fixed | Ignore replays and the fix itself. List other unproven hits as cannot tell with the commit. Resume on the next review or scan after failure, timeout or cancel | fixed | `_rules` |
| returned | Count each new review head once. Apply the same ownership, ancestry and copy checks as for fixed. Proof clears the doubt left by an earlier failed scan of the same HEAD. Count one return per scan. Merges and replays add nothing. Plan or task view in any linked checkout consumes the pending notice | returned | `_rules_view` |
| returned | Invalid proof, cancel, failure or timeout. Show cannot tell if Git history is unavailable. Retry from last saved history | returned | `cmd_rules` |
| returned | Person confirms new commit and check, clear notice and retain count | fixed | `cmd_rules` |

Fixed and returned guards share five seconds per scan before the database write.
A missing base, Git error or timeout leaves the result at **cannot tell** for the rules it
affects. Retry on the next scan.

## Worker choices

Workers publish to their own choice-inbox. The trusted importer claims requests in
choice-pending, rescans them and derives identity from the owning job. Job and task
ID files detect lost database rows across retries. Landing checks before recovery
and publication. Review tokens cover the open IDs through a fixed database row.

<!-- machine: choices; files: lib/choices.py lib/choices.sh lib/choice_inbox.py lib/cleanup_guard.py; start: pending; final: reviewed resolved withdrawn; derived: pending queued -->

| From | Event | To | Function |
|---|---|---|---|
| pending | Use the nearest active root, including an isolation receipt on resume. Shared folders require a unique ancestor. Publish by atomic rename | queued | `publish` |
| pending | Ambiguous job or wrong owner. Correct the job before retrying | pending | `cmd_choice` |
| pending | The state folder is inside the checkout, /tmp or $TMPDIR, or the check itself fails. Warn, grant the inbox and start. A linked or misplaced inbox always refuses the start | pending | `_choice_codex_dir` |
| pending | Invalid input, secret, cancellation or timeout before publication. Retry from the job | pending | `cmd_choice` |
| pending | Leave unfinished writes with live workers. After exit or crash, move unpublished files from inbox or pending to choice-incomplete with a warning. Retry on the next import if moving fails | pending | `claim` |
| queued | Watchdog claims before parsing. Overflow stops repeated claims until repaired. Exit and landing still check | queued | `_choice_tick` |
| queued | Secret after cleaning, linked database or linked witness. Keep pending, repair and retry | queued | `ingest` |
| queued | Exit imports after the worktree receipt and last.txt. List, review and landing also import with trusted time | open | `ingest` |
| queued | Cleanup, including Windows remove and gc, keeps jobs with unreadable, linked or nonempty choice queues or an overflow marker. A task retry must import earlier choices before landing | queued | `checked` |
| queued | Failure, timeout or cancellation leaves pending work. Repair the named job and retry. Unknown project errors appear under every repo filter | queued | `collect` |
| queued | Restore broken resume or owner links for the job being landed. Earlier attempts use surviving requests and task IDs even after cleanup | queued | `_choice_gate` |
| open | Author queues withdrawal. Import verifies ownership and reversibility again. A prior review, flag or resolution wins and the request is discarded | withdrawn | `apply_withdrawal` |
| open | Person reviews the view or selects one to eight distinct IDs from it. A stale view or invalid selection leaves all choices open for retry | reviewed | `change` |
| open | Person flags shown ID | flagged | `change` |
| open | Managed terminal, cancel, stale snapshot, failure or timeout. Resume from a personal terminal with a fresh list | open | `change` |
| flagged | Person resolves | resolved | `change` |
| flagged | Cancel, failure or timeout. Retry resolution | flagged | `change` |

## Files behind a choice

<!-- machine: choice_files; files: lib/choice_history.py; start: unknown; final: recorded; derived: unknown -->

| From | Event | To | Function |
|---|---|---|---|
| unknown | Final import records up to 200 paths changed since the worker base, including uncommitted files | recorded | `save_files` |
| unknown | No worktree or base. Look up paths in touches | unknown | `matches` |
| recorded | Later imports keep the original paths | recorded | `save_files` |
| unknown | Landing starts while the exit import is still asking Git. The first one saved wins, the other keeps it | recorded | `save_files` |

Lookup and listing never change which repository a choice is filed under.
A listing with `--repo` notes its repository, so its review token survives a deleted checkout. Withdrawn choices stay hidden. Flags come first.
An unreadable history adds a note to the brief and the worker can start.
After the last gate, merge, PR and crew use the same approved snapshot.
They omit withdrawn and flagged choices and warn when skipping possible secrets.
Retries rebuild the same text for unchanged choices. Recovery writes no commit.

## Personal decision history

Each answer has its own ID in the rules database. Looking it up never releases a hold.

<!-- machine: decision_memory; files: lib/decision_memory.py; start: pending; final: forgotten; derived: pending unavailable -->

| From | Event | To | Function |
|---|---|---|---|
| pending | Person answers a safe question | current | `record_decision` |
| pending | Risk, uncertainty or one-time approval | not_reusable | `record_decision` |
| pending | Cancel, managed terminal, invalid relay or secret | pending | `cmd_rules` |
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

<!-- machine: room_notice; files: lib/room/claude.mjs lib/room/agent.mjs; start: available; final: mentioned -->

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

## Main session wait

One wait per main session. Only an explicit request for input starts the clock.
An ordinary idle notification after a completed turn never opens a question.
A session status counts as activity only when it changed after the prompt appeared.

<!-- machine: main_wait; files: lib/watch_main.py; start: quiet; final: gone; derived: quiet -->

| From | Event | To | Function |
|---|---|---|---|
| quiet | Permission or question hook | waiting | `signal_wait` |
| waiting | Repeat of same prompt | waiting | `signal_wait` |
| waiting | Grace still running or publish failed, retry next tick | waiting | `publish` |
| waiting | Grace elapsed and read-only question saved | alerted | `publish` |
| alerted | Same prompt repeats | alerted | `signal_wait` |
| waiting | Activity, answer, cancel or stop | cleared | `clear_wait` |
| alerted | Activity, answer, cancel or stop removes the question | cleared | `clear_wait` |
| cleared | A new prompt arrives | waiting | `signal_wait` |
| waiting | Session ends or process disappears | gone | `clear_wait` |
| alerted | Session ends or process disappears | gone | `clear_wait` |
| cleared | Session ends | gone | `clear_wait` |

## Watcher service

Status is derived from installation, process ownership and the last successful tick.

<!-- machine: watcher; files: lib/watch_health.sh lib/watchsvc.sh; start: absent; final: uninstalled -->

| From | Event | To | Function |
|---|---|---|---|
| absent | Explicit install or foreground start, first tick pending | stale | `_ws_run` |
| absent | Cannot write service state | broken | `_ws_install` |
| stale | First or resumed tick succeeds | running | `_ws_run` |
| stale | Restart or retry still pending | stale | `_ws_cycle` |
| running | Loop dies, tick times out, clock jumps or plugin changes | stale | `_ws_health` |
| running | Launcher or state inaccessible | broken | `_ws_health` |
| stale | Launcher or state inaccessible | broken | `_ws_health` |
| broken | Repair and restart | stale | `_ws_install` |
| broken | Uninstall | uninstalled | `_ws_uninstall` |
| stale | Uninstall | uninstalled | `_ws_uninstall` |
| running | Uninstall cancels the tick | uninstalled | `_ws_uninstall` |
| uninstalled | Explicit reinstall | stale | `_ws_install` |

## Mission Control choice review

Only the choice command changes stored choices. Delivery adds an owner to a waiting reply.
On a load failure or lost connection, check choices before retrying. A damaged reply
can be set aside under a unique name before starting again.

| From | Event | To | Function |
|---|---|---|---|
| Closed | Open or resume, fetch the current list | Loading | `load` |
| Loading | Failure or timeout, offer retry | Closed or retry | `load` |
| Loading | Restore notes only for still open IDs unless cleared in this tab for this reply | Reading | `render` |
| Reading | Close or cancel before sending | Closed | `render` |
| Reading | Show up to eight, irreversible first, then questions, then other choices. Clamp to the last page if questions close | Reading | `render` |
| Reading | Tap Fine or Change it on one card. Tap again to clear. Untouched choices stay open | Reading | `tap` |
| Reading | Import failures block landing for the named job. Show notices without buttons and reject their IDs. Repair and reload | Reading | `render` |
| Reading | Send one question through its existing session answer route. Reload on success, check Home on failure or timeout before retry | Reading | `question` |
| Reading | Send one to eight explicit IDs from this page and flags only for those IDs. Missing selection or duplicate ID refused | Sending or Reading | `_review` |
| Sending | Invalid note, correct and retry | Reading | `_review` |
| Sending | Stale tab, refusal, lost connection or timeout, reload before retry | Check choices | `load` |
| Sending | Close after send, request continues | Closed | `choices` |

<!-- machine: choice_reply; files: lib/hub_choices.py lib/hub_cards.py lib/hub_answers.py; start: absent; final: recorded; derived: absent -->

| From | Event | To | Function |
|---|---|---|---|
| absent | Invalid flags or stale view, refresh and retry | absent | `choices` |
| absent | Save the answer under lock | waiting | `write_answer` |
| waiting | First registered waiter receives it, resume with hub answers in that session | waiting | `deliver_choices` |
| waiting | Reply lock fails after a question answer was printed and stamped. Wake that session and retry choice delivery on the next wait | waiting | `deliver` |
| waiting | Restart, identical retry or conflicting tab, keep the original | waiting | `choices` |
| waiting | Saved file is damaged. Every session gets one warning. Only the session that can relay it stays waiting, the page can set it aside | waiting | `deliver` |
| waiting | Wrong owner, failure or timeout. Resume in the owner session. Skip delivered replies on idle polls and report damage | waiting | `relay_choices` |
| waiting | Retry fails after a delayed commit. Verify all receipts under the commit lock before reporting success | recorded | `relay_choices` |
| waiting | Cancel wins the commit lock before review. A late child after the 45 second timeout must reject a cancelled or replaced ID | cancelled | `choices` |
| waiting | Review wins the lock, checks the waiting ID and contents inside its transaction and commits. Cancel sees the receipts and fails | recorded | `_reconcile` |
| waiting | Owner confirms. CLI checks up to eight tapped IDs in the original view in the same home. Untapped choices stay open | recorded | `relay_choices` |
| waiting | Review command refuses the reply | refused | `relay_choices` |
| waiting | After interruption every receipt matches | recorded | `_reconcile` |
| waiting | Choices changed without matching receipts | refused | `_reconcile` |
| cancelled | Edit restored notes and send again | waiting | `choices` |
| refused | Refresh and resend for still open choices | waiting | `choices` |
| recorded | Send a new reply for later arrivals | waiting | `choices` |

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
| answered | Owner gone, waiter canceled, timeout or crash before stamping, retry on resume | answered | `deliver` |
| answered | Saved file is damaged: skipped with a warning, the watch goes on | answered | `items` |
| answered | File cannot be replaced, leave unprinted for the next wait. Print, stamp or process fails after that, print again on the next wait | answered | `emit` |
| answered | Owner's waiter prints then stamps the answer | delivered | `deliver` |
| delivered | A later answer or saved choice delivery fails. Wake the waiter anyway | delivered | `deliver` |
| answered | Question changes before delivery | superseded | `answer_state` |
| answered | Owner closes before delivery | handled | `answer_state` |
| delivered | Retry is harmless, different answer refused | delivered | `save_answer` |
| delivered | Owner closes the question | handled | `answer_state` |
| delivered | Question changes | superseded | `answer_state` |

A program that is not a session, such as a chat assistant, can relay answers only through an open
door: `hub/doors/NAME` exists. A person outside managed jobs, lanes and delegates opens it (`_osrc_door`) and anyone at the
shell can close it. A missing, closed or linked door, a worker, a job or CI is refused and the question stays asked.

## Team leads

The launcher owns one budget across attempts. Only time with a running broker counts.
Closing admission comes before stopping workers.

<!-- machine: team; files: lib/team.py lib/team_guard.py; start: active; final: closed expired -->

| From | Event | To | Function |
|---|---|---|---|
| active | Broker starts after queueing, set deadline from seconds left | active | `serve` |
| active | Worker starts or finishes, retry within budget | active | `reserve` |
| active | Worker asks, clear any previous lead read when replacing the question | active | `message` |
| active | Refuse unseen question, lead reads team inbox and retries under team lock | active | `message` |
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

## Landed change survival

Only the latest due checkpoint runs. The day 14 check includes the revert check.
An interrupted read leaves the previous checkpoint intact for the next heartbeat.

<!-- machine: survival; files: lib/survival.py; start: waiting; final: kept partly_rewritten mostly_rewritten followed_up reverted unknown cancelled -->

| From | Event | To | Code |
|---|---|---|---|
| waiting | Day 1, including a failed read. Retry at day 7 | day_one | `check` |
| waiting | Day 7, including a failed read. Retry at day 14 | day_seven | `check` |
| day_one | Day 7, including a failed read. Retry at day 14 | day_seven | `check` |
| waiting | Day 14, history readable and no named revert | day_fourteen | `check` |
| waiting | Day 14 could not read history | unknown | `check` |
| waiting | Named revert at a due check | reverted | `check` |
| waiting | Crash, clock rollback or resume before due, keep checkpoint | waiting | `tick` |
| waiting | Cancel future checks | cancelled | `cancel` |
| day_one | Day 14, history readable and no named revert | day_fourteen | `check` |
| day_one | Day 14 could not read history | unknown | `check` |
| day_one | Named revert at a due check | reverted | `check` |
| day_one | Crash, clock rollback or resume before due, keep checkpoint | day_one | `tick` |
| day_one | Cancel future checks | cancelled | `cancel` |
| day_seven | Day 14, history readable and no named revert | day_fourteen | `check` |
| day_seven | Day 14 could not read history | unknown | `check` |
| day_seven | Named revert at a due check | reverted | `check` |
| day_seven | Crash, clock rollback or resume before due, keep checkpoint | day_seven | `tick` |
| day_seven | Cancel future checks | cancelled | `cancel` |
| day_fourteen | All additions remain, including formatting changes | kept | `measure` |
| day_fourteen | Up to half replaced | partly_rewritten | `measure` |
| day_fourteen | More than half replaced | mostly_rewritten | `measure` |
| day_fourteen | Later work in this plan replaced additions | followed_up | `measure` |
| day_fourteen | Timeout, repo moved, missing or rewritten history, or no measurable lines | unknown | `check` |

## When its session ends

Everything Mission Control or `supervise` shows as waiting or working, and what takes it away when the session
behind it ends or never comes back. The checker requires a row for each.

| Machine | What takes it away | Code |
|---|---|---|
| choice_reply | Waits for the receiving session. If it ends, cancel on the page and resend for another registered waiter | `choices` |
| project_report | The card is closed, then listed as ended, then leaves the page | `life` |
| card | The question is marked ended and stops counting | `question_left` |
| hub_audience | Unfinished rows of an ended session are parked; loose runs leave after a day | `parked` |
| card_life | Ends in `left` | `life` |
| question_life | Ends in `ended` | `question_left` |
| orch_view | No process and no sign of life | `_osrc_hub_orch_state` |
| main_wait | The question is removed | `clear_wait` |
| fleet_main | The opening is closed | `_main_reconcile` |
| registry | The row is closed | `_session_registry_append` |
| job | Processes gone with no ending | `_reconcile_status` |
| result | The owner handles it, a week passes unread, or two hours pass after reading | `live` |
| task | A dead checker or launcher is taken over | `_ff_reconcile` |
| review | A merged or replaced head closes the item | `_osrc_review_sweep_merged` |
| lane | A deleted branch settles it; after a day without a push it shows as parked and no longer counts as working | `_osrc_remote_state_rec` |
| remote_check | The runner dies or its lane is removed; a result is recorded or none is left | `_osrc_lane_check_collect` |
| t3 | It goes to `unknown`, `supervise` says so, and `cancel --let-go` ends it | `monitor` |
| connection | The page says it is not live and how old its data is | `paint` |
| hub_answer | Superseded or withdrawn | `answer_state` |

## Readers and displays

The checker accepts these lines only with a reason. A passing mention of a filename does not count.

- `lib/plan_search.py` reports the saved state alongside each masked task excerpt.
- `lib/plan_records.py` reads tasks, finding memberships and receipts to report item completion and decide whether cash remains.
- `lib/crew.sh` reports the job result before integrating a worker.
- `lib/machine-cli.sh` displays the sent job record.
- `lib/land-guards.sh` reads task and review heads before landing.
- `lib/t3.sh` reads the T3 phase and overlays a pending stop request.
- `lib/notify.sh` reports changes to job and lane results.
- `lib/hub.sh` displays project reports, overrides, lanes and reviews together.
- `lib/attention.sh` displays job and screen results alongside proof and review outcomes.
- `lib/hub-answers.sh` displays saved hub answers alongside orchestrator presence.
- `lib/hub-history.sh` displays completed jobs and sessions.
- `lib/hub-lanemeta.sh` displays approved reviews as merged when branch evidence agrees.
- `lib/hub-perf.sh` copies lane readings and timing into cached exports.
- `lib/hub-also.sh` displays presence for sessions outside the owned fleet.
- `lib/hub_board.sh` displays task statuses and the corresponding question or answer.
- `lib/hub-assets/hub-work.js` displays grouped lane labels using temporary status objects.
- `lib/room/transport.mjs` reports HTTP response codes on room errors.
- `lib/guards/honesty_lib/common.py` reports file changes from a diff.
- `lib/guards/slop.py` reads source lines using a temporary comment parser state.

## Drive a product map

<!-- machine: drive; files: lib/drive.py lib/drive_map.py lib/drive_cdp.py; start: starting; final: stopped -->

| From | Event | To | Code |
|---|---|---|---|
| starting | Start a separate worker for seeded jobs. Local server and browser respond | ready | `run` |
| ready | Begin selected jobs | driving | `run` |
| driving | Every check and screenshot completed | passed | `run` |
| driving | Interaction failed or expected page never appeared, even if time then ran out | failed | `run` |
| starting | Missing browser, unsafe map, startup crash, timeout or cancel | could_not_check | `run` |
| ready | Cancel or lost connection | could_not_check | `run` |
| driving | Browser or server crash, hung transport, overloaded computer, deadline or cancel, with no failure seen | could_not_check | `run` |
| passed | Close browser, server and seeded worker, keep evidence | stopped | `run` |
| failed | Same cleanup after a product failure | stopped | `run` |
| could_not_check | Stop owned processes even after partial startup | stopped | `run` |
| stopped | Retry or resume by running selected ids again with fresh state | starting | `run` |

## Reproduce a bug report

<!-- machine: repro; files: lib/repro.py; start: reading; final: recorded -->

| From | Event | To | Code |
|---|---|---|---|
| reading | Pin the base and read a file or issue once, with a separate id even for identical reports | selecting | `run` |
| reading | Source, pin or admission failed, timeout or cancel | incomplete | `run` |
| selecting | One mapped check matches | replaying | `run` |
| selecting | No unique match and an explicit model | drafting | `run` |
| selecting | Missing details or no model for an unmatched report | questions | `run` |
| selecting | Setup failed, timeout or cancel | incomplete | `run` |
| drafting | Valid steps and final expectation tied to report | replaying | `run` |
| drafting | Report does not name the expected text or symptom, or the product never mentions that text | questions | `run` |
| drafting | Gate refused, worker failed, invalid draft, timeout or cancel | incomplete | `run` |
| replaying | Mapped failure at least once or drafted final expectation fails twice on clean base runs | reproduced | `run` |
| replaying | Both base attempts pass and reported version fails the same check | fixed | `run` |
| replaying | All applicable attempts pass | unseen | `run` |
| replaying | Earlier step failed, intermittent draft, unrelated failure, broken setup, timeout or cancel | incomplete | `run` |
| reproduced | Save attempts and pinned check | recorded | `run` |
| fixed | Save comparison and release evidence | recorded | `run` |
| unseen | Save attempts and system | recorded | `run` |
| questions | Save up to three drafts locally | recorded | `run` |
| reproduced | Base moved before publication | incomplete | `run` |
| fixed | Base moved before publication | incomplete | `run` |
| unseen | Base moved before publication | incomplete | `run` |
| questions | Base moved before publication | incomplete | `run` |
| incomplete | Save could not check | recorded | `run` |
| reading | Crash then resume with fresh inputs and id | reading | `run` |
| selecting | Crash then resume from source | reading | `run` |
| drafting | Crash then resume from source, draft only with a fresh model request | reading | `run` |
| replaying | Crash then resume from source without reusing partial proof | reading | `run` |
| recorded | Retry or resume with fresh id and current base | reading | `run` |

## Open gaps

| Gap | Effect | Status |
|---|---|---|
| Both pause receipts and the link to the job or registration are lost | An orphan cannot be attributed to this job. | No automatic signal without matching identity. |
| A killed worker guard can leave its group alive | The slot stays occupied and shutdown reports the survivor | Confirm ownership before manual cleanup. A stale record cannot authorize a signal. |
| On Windows nothing can leave a loop step's group, so a shared helper started inside one would stop with it | Mission Control, the plan driver, the disk pass and the watcher do not start inside a step there; the next command outside the loop starts them | accepted limit |
| A background job started by a loop attempt shares its group | it stops with the attempt, by design; workers cannot start jobs, and a lead's workers run in the broker's own group | accepted limit |
| Someone deletes the job record on the other computer | stays `unknown`, nothing there deletes it by itself; `cancel` closes it but cannot prove nothing still runs | accepted limit |

## Background checks

Use the last run to distinguish an empty pass from a stopped check. Existing files still
control scheduling and delivery.

| Starter | Default cadence while active | Evidence before run tracking |
|---|---|---|
| Session or job starts the beacon | 300 s | heartbeat.log, render and wake cursors, leader ownership |
| Beacon housekeeping | each beacon | registry reap and compaction, wake compaction, log rotation, fleet queue and stranded obligation changes |
| Beacon survival check | each beacon with a queue | survival.sqlite outcomes |
| Beacon cleanup | hourly detached scan | .tick, cleanup state and alert hash |
| Installed watcher or watcher run | 30 s, 300 s timeout | alive, run.lock/ok, service.log, owner delivery cursors |
| Beacon and watcher observation | each pass | lane events, plan auto.json, owner state |
| Plan keeper | 60 s per driven plan | keeper.lock, auto.pass, auto.log and auto.json |
| Supervise waiter | poll 10 s, refresh 600 s, timeout 120 s | events, tick.time, hub export and optional phone sync |
| Beacon, keeper and refresh | sweep opportunity and interrupted loop recovery | sweep-last.json cursor and reports, delegate files |
| Disk monitor during fleet demand | up to 30 s | monitor log, demand and pressure state |
| Hub command and stop hook | event driven | seen session .beat and remembered targets, no scheduled deadline |
| Job watchdog | 10 s while the delegate lives | job status, progress, cap decisions and exit reason |
| Mission Control server | refresh 30 s, plan limits 15 s | serve.json, export.json, cached rows and export errors |

The watcher pass includes main prompts, lane observations, automatic limit resumes and owner
delivery. Observation includes plan recovery, remote events and notification retries.
The supervise refresh includes card freshness and phone sync (5 minute gate, daily setup reminder).
These steps share their caller's schedule. Interactive waits and stop hooks have no independent
deadline. The hub skips exports after 300 idle seconds and while resting between slow exports.

<!-- machine: background; files: lib/quiet_jobs.py; start: started; final: finished -->

| From | Event | To | Function |
|---|---|---|---|
| started | Heartbeat checks delegates once and reports failure alongside other checks. Failure, timeout, skip with reason, findings or empty pass | finished | `record` |
| started | Kill or cancel leaves finish empty. Retry replaces the token and fences late results | started | `record` |
| finished | Next pass or resume increments the count up to 999999. Hub refresh and limits keep a failure visible through retries and skips until success or server replacement | started | `record` |

Heartbeat reports delegate recovery, survival, fleet queue, obligations, housekeeping
and observation failures together. Detached cleanup, watcher, disk, plan keepers,
hub refresh (including startup) and hub limits each report separately. Busy exports
and fleet locks wait for another pass. Plan exits 2, 3, 4 and 124 complete a pass.
Waiters, watchdogs and opportunistic sweeps retain their own evidence above.

Brief and the projects API show up to five problems. A run is overdue after one
interval plus its time limit since the last finish, owner start or boot, whichever
is latest. Starting a retry preserves the deadline. The awake clock excludes sleep.
Heartbeat allows one cadence for work. Plans use the verification stale limit.
Disk allows two open-file probes per manifest row plus one spare row for growth.
Detached cleanup also allows one beacon cadence for its hourly gate.
Every detached block closes the saved copies of its caller's output first, so a
caller inside `$(...)` never waits for it (`tests/detached_output.py` checks this).

Disabled, stopped and unknown owners are silent. A reboot invalidates the previous
owner's results. Unknown boot is silent. Mission Control holds an exclusive lock on
serve.json while serving. Startup retries a busy lock 20 times at 10 ms intervals,
then closes the file and continues without monitoring if still blocked.
Clean exit, Ctrl-C, SIGTERM and crashes release the lock.
A crash indistinguishable from a deliberate stop may go unreported.
