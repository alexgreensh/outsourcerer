# Factory: `plan run` and `flow` (scheduler + flows)

Source: `scripts/factory-flow.sh`. Tests: `scripts/tests/test_factory_flow.sh` and `test_factory_flow_l5.sh`.

## `plan start <plan> <tasks-file|-> [--goal "..."] [--max-parallel N] [--cash-cap N] [--token-cap N] [--run] [--share-findings|--no-share-findings] [--differ[=KIND]] [--dry-run]`

The one entry from a list of tasks to a running plan. One task per line; blank lines and `#` lines are skipped:

```
<key> | <what to do> [| after=k1,k2] [| files=a/b.sh,docs/] [| strict=true] [| shape=ship|scout] [| verb=...] [| model=...]
      [| provider=...] [| judge=true|false] [| independent=true|false] [| share=on|off] [| check="cmd"] [| retries=N] [| hold=question [| default=answer | until=+2h] [| risk=paid]]
```

To check a split, put an optional item list before the tasks.

```
items: main page, "cart, mobile", checkout
home | Check navigation | covers=main page
buy | Test payment flows | covers="cart, mobile", checkout
```

`items: @scope.csv` reads one or more comma-separated items per line relative
to the task list, or the working directory for stdin. Quote names containing
commas. Surrounding spaces are trimmed. Missing and unknown items stop even
a dry run. Repeated assignments name both workers and allow the plan to run.
`plan status` counts each item once and marks it finished when any assigned
task is done. Workers see their assignments in their briefs.

`plan start shop tasks.txt --token-cap 2m` shares 2,000,000 tokens across
all jobs and retries. Only local Codex (`cx`) workers have a verified live
meter. Input including cached input counts once, plus output. Each job
needs a reading before another can start. Missing usage holds launches.
Resumes share this reservation. When the supervisor arms, the task follows
the new job in the original checkout. A canceled or timed-out worker needs
a verified final count before the remaining budget can be used.
At the limit, new claims stop and running jobs wrap up and park. Parallel
calls can overshoot before readings arrive. Check `plan status shop` and
raise the total with the same task list and a larger `--token-cap`.
Set the cap before workers start. Older receipts without both counts
cannot establish a balance. See [job token caps](jobs-and-safety.md).

`plan start shop tasks.txt --cash-cap 5` saves a $5 total launch limit.
The plan reserves the remaining cash for one worker at a time, even when
`--max-parallel` is higher. A running worker can spend past the limit and
will finish normally. All launches, including manual starts and retries,
use the same balance. Rerunning without a cap keeps the saved limit.
An exported `OSRC_CASH_CAP` still applies to each worker independently.
Add new items on new rows once a task has started.

At or above the limit the scheduler holds ready work and returns 3 once
running work settles. Raise the total with `plan start shop tasks.txt --cash-cap 8`.
The driver waits up to 60 seconds after a job ends for its receipt. Missing
or estimated prices then hold the plan. For example, if job123 cost $0.25,
use `plan cost shop job123 0.25` and resume with `plan run shop`.

- Eligible workers can [share checked facts](parallel-and-fanout.md#share-findings-across-different-tasks).
  Use `plan share <plan> on|off|auto` to change the saved choice. `share=off` excludes one task.
  `independent=true` and review roles stay excluded even with an explicit request.
- For independent opinions, `plan start opinions questions.txt --differ=plan --dry-run` previews
  [difference cards](parallel-and-fanout.md#different-angles-on-one-question). Give 2 to 8 rows
  distinct keys and the same question. Only `shape=scout`, `model` and `provider` are optional
  on those rows. Drop `--dry-run` to start. Leave off `--differ` when dividing work.
- `after` names keys of earlier lines only, so a list cannot form a cycle. A bad list creates nothing.
- `files` declares the paths a task changes; a task with `files` defaults to `shape=ship`. Files never order tasks:
  each build branches from the plan base, so a wait would not give the later task the earlier work. `plan start`
  prints `note: b and a both touch x -> y` for each overlap instead; expect a conflict at land, or split the work.
- `hold=` creates the task held. With `default=` and `until=` it goes ahead with the default at the deadline;
  `risk=irreversible|paid|publish` never auto-applies (`task hold` rules).
- A rerun of the same list on an existing plan keeps the tasks whose title is already a key and adds the rest.
  This is how to add several tasks at once: append the new lines to the file and rerun `plan start <plan> <file>`.
  A line edited since its task was added (its prompt, `after`, `files` or any option) is refused by key, and the
  message names the rerun and the one-task `task add` command that work instead.
- The default `check` is the repo profile's `check` (or `OSRC_FACTORY_CHECK`) when one is declared.
- It prints, per task, `starts now` or `after X (declared)`, creates the plan in the
  current repo, adds every task through `task add`, then runs one `plan run --once` pass so the first wave starts in
  parallel. `--run` drives the plan to the end instead; `--dry-run` prints the order and creates nothing.

## Give the reviewer a different model family

```text
build | Implement the parser and check its output | files=src/parser.sh
review | Inspect the parser changes and report defects | after=build
```

Run `outsourcerer plan start parser tasks.txt --run` with those rows in `tasks.txt`.
Plain scout tasks named exactly `review`, `reviewer` or `judge` with dependencies get this
preference automatically. Use `judge=true` for another key, or `judge=false` to opt that
row out. The equivalent flag on `task add` is `--judge true`. This adds no verdict requirement.

At launch the reviewer takes the first eligible model in the existing `advise` ranking
outside **every** input family. The lane needs an installed, signed-in engine, quota and
cap headroom, and proven subscription or free billing. Exclusions apply even with spend
consent. The model must meet or exceed the reviewer's tier. With no model or tier yet,
the first recommendation sets the minimum. If evidence is missing or no candidate
qualifies, the current choice stands and the scheduler says why.

An explicit `model=sol` or `task add -m sol` stays pinned. Normal launch restrictions still
apply. A flow with a primary **and alternatives** authorizes the existing ordered selection
within that list. A single flow model stays pinned. Set `OSRC_REVIEW_OTHER_FAMILY=0` to
disable automatic selection and queue suggestions. Explicit lists and reporting still work.

`outsourcerer task show t2 --plan parser` reports **independent**, **same family** or **unknown**.
The JSON view exposes `builder_family` (space-separated for multiple inputs), `reviewer_family`
and `review_family`. The comparison uses the model dispatched on each job's latest attempt,
including hops. A legacy request alone cannot establish independence. A single known
overlap establishes the same family even if another input is unknown.

## Repo profile (optional): `<repo>/.outsourcerer.toml`

```toml
[factory]
check = "make lint"          # the free local check; default --check for plan start
gate = "scripts/can-run.sh"  # optional resource gate, run as `<gate> can-run`
parallel = 4                 # launch cap when no flag or OSRC_FACTORY_PARALLEL
[factory.heavy]
"npm run e2e" = "a cloud lane"   # heavy command -> where it runs; told to every worker
[factory.bench]
"bench/" = true              # paths where a benchmark with numbers is justified
```

The file is read line by line and never executed. `plan run` reads the profile of the plan's repo
(`OSRC_FACTORY_PROFILE` points at another file). Without it, every default above applies.

## `plan run [plan | --plan name] [--max-parallel N] [--once] [--interval S] [--auto-land] [--max-minutes M] [--setup CMD]`

Drives a plan until it is finished or needs you. Each pass ("tick") does two things:

1. **Check running work.** For each running task, read its job the same way `wait` does.
   - Claimed but no job recorded yet: a launch is in flight, so it is left alone (never started twice) for
     `OSRC_FACTORY_LAUNCH_GRACE` seconds (default 300). After that, a job whose `task_ref` names the task is adopted
     (its launcher stopped before recording it); with none, it counts as a failed attempt ("never launched").
   - A job that never got a worker (no status, or launching/running with no process) for `OSRC_FACTORY_JOB_STALE_SECS`
     (default 900) counts as failed, so nothing waits forever.
   - Job finished well: the pass that moves the task running -> verifying runs the done check (`land`'s done
     contract); a task someone else is checking (a `task done`, another driver) is left to them unless that checker
     is provably dead (including a process-identity mismatch) OR its `verifying_at` timestamp (epoch seconds) is older
     than `OSRC_FACTORY_VERIFY_STALE_SECS` (default 900). Ownership is recorded as `verifying_pid`,
     `verifying_start` and `verifying_at`, and cleared when verification ends. Pass = done. Fail = counts as a failed attempt.
   - Job failed (or its worker died): if attempts remain (`retries`, default 1), the task is reset the way
     `task retry` does it and `.result` becomes "previous attempt failed because ...", which the next brief shows
     under "Earlier attempt". Otherwise the task is failed with the reason (the task store wakes the heartbeat).
   - How it retries depends on why it failed (`.last_fail_class`):
     - **work** (the done check said no, or nothing more specific): next model, with the reason. "Next model" here
       and below means the next one in the task's `fallback` list; a task without one keeps its model.
     - **transient** (a claimed worker that never appeared, network, rate limit, 429/5xx): same model, told it was not the work. A second
       transient failure in a row moves to the next model.
     - **model** (unknown model, empty answer, quota, auth, a launch the lane refused): next model.
     - **fixed_input** (the initial input exceeds the context window) retries only within budget
       on an allowed fallback with spend approval and a larger known context window. If the
       requested token count is known, the window must fit it. The task fails when there
       is no eligible model or no retry left.
     - **too_big** (timeout, wedged, stalled, growing conversation or output limit): same model, told to finish and verify the
       smallest piece it can and list the rest under OPEN ITEMS.
     - **too_big** twice in a row is held for you to re-plan (split the task, or answer to try once more), even on the
       last attempt. **model** twice in a row is held the same way while retries remain; out of retries it fails.
   - Held decisions with a default (`task hold --default ... --until ...`) whose deadline has passed are released
     with that default at the start of each pass, exactly as if you had answered. A hold marked
     `--risk irreversible|paid|publish` (or any label other than `reversible`) never auto-applies its default. While such a deadline is still
     ahead and nothing else can move, `plan run` waits for it instead of stopping (within `--max-minutes`); `--once` stops (exit 3) and
     names when the default applies.
   - Job blocked (worker needs input): the task is held for you, with a wake event and the exact command
     (`task release tX --answer "..." --plan p`; a new worker starts with your answer).
   - A captain's decision or a land step found running a worker (someone ran `task start` on it) is held: a
     worker's output never completes a decision or a land.
2. **Start ready work** together, up to the launch cap, counting what is already running. The cap is
   `--max-parallel`, else `OSRC_FACTORY_PARALLEL`, else the repo profile's `parallel`, else derived (lib/fanout.sh):
   the smallest of 2 x idle cores (cores minus 1-minute load), free memory / `OSRC_FACTORY_LANE_MB` (768), the
   plan's task count and `OSRC_FACTORY_PARALLEL_MAX` (16, at most 32), never below 2 while two tasks exist (the
   gate below pauses a busy machine; the cap never serialises). Explicit values: 1-32. `plan start` prints the cap
   with its readings, how many tasks start together now, and the critical path (the longest `after=` chain).
   - Resource gate, checked once per pass: a repo gate script (profile `gate` or `OSRC_FACTORY_GATE`: one path, no
     arguments, run as `<gate> can-run`; exit 0 goes, exit 1 pauses with its first output line as the reason, any
     other exit or no answer within `OSRC_FACTORY_GATE_TIMEOUT` (30s) also pauses the pass, naming the rc; a path that
     is not a file holds launches until it is there), then the launch disk gate (free disk under the launch floor,
     max(10GB, 5% of the disk) unless `OSRC_DISK_MIN_GB` sets it, pauses until free disk is back over the floor, exactly as at launch: free space, `cleanup --apply`, or `cleanup --ack` for an ASK list; a factory pass never takes or mints the one-use override code; `OSRC_DISK_MIN_GB=0` turns it off), then
     1-minute load per core over `OSRC_FACTORY_LOAD_MAX` (2), then on macOS swap use over
     `OSRC_FACTORY_SWAP_MAX_PCT` (off by default: a healthy Mac sits at 90%+ because macOS grows swap on demand; set a percent to turn it on). The reason names
     the reading and the setting; 0 turns a check off. A paused pass starts nothing and fails nothing, and the
     reason prints when it changes. Missing readings never pause. `OSRC_FACTORY_GATE=off` turns the gate off.
     (Heavy commands and background jobs use `OSRC_MAC_LOAD_MAX_PC`, 2, and `OSRC_MAC_SWAP_MAX_PCT`, off unless set; loop checks default it to 80.)
   - Review cap: `review_rounds` counts review rounds that failed and were sent back. A further round past
     `OSRC_FACTORY_REVIEW_ROUNDS` (default 3) holds the reviewer for the captain and writes a pending record at
     `$OSRC_HOME/plans/<plan>/escalations/<reviewer-tid>-r<round>.json`, one per round. `task release <reviewer> --answer "..."` runs the
     round and stamps the newest record `"approved": true` with the answer. "pending" means not released for a redo.
   - A disk refusal before launch returns the task to todo with its attempt restored.
     Other confirmed resource refusals with no linked job restore the attempt and delay
     the next launch by 30 seconds, then 60 seconds. A third consecutive refusal holds the task.
     A missing program fails without automatic retry. Other launch failures use the retry budget.
   - A brief too thin to act on is held before any worker starts, without using an attempt: a task with no prompt
     or title, or a hand-added ship task (not a flow stage) with no spec, no check, no dependency and no captain's
     answer. Release it with the missing detail as the answer.
   - Model: a flow task keeps its stage's model list (`fallback`). At dispatch a model now on the exclude list is
     skipped for the next allowed one. The failure class determines whether a retry changes models.
   - A decision or land that finishes in a pass frees its dependents in the same pass.
   - Past `--max-minutes`, no new check, land or launch starts.

After each pass it prints one line with the four buckets:
`[plan tick 3] Captain's Call: 1 (t4) | Landed/Done: 2 | Underway: 1 (t3) | Next: 1 ready (t5), 2 waiting`

It stops with one plain line saying why:

| exit | meaning |
|---|---|
| 0 | all tasks are done or canceled, with no unresolved landing error; also an empty plan |
| 3 | nothing else can move: held or failed tasks, blocked dependencies, or landing errors need attention |
| 2 | time cap (`--max-minutes`, default 240) reached; running jobs keep going. With `--max-minutes` given, nothing more moves until you run `plan run` again; at the default cap the plan goes on in the background |
| 124 | `--once` finished its single pass with work remaining, including ready tasks even if no job is running |
| 4 | another `plan run` is already driving this plan (nothing was done). The background driver is not "another": a hand-run `plan run` waits for its current pass, up to `OSRC_PLAN_PASS_WAIT` seconds (120) |
| 1 | error |

- `--once`: one pass, for an orchestrator turn. The plan keeps advancing after it (next section).
- `--interval`: seconds between passes, default 30. `--max-parallel`, `--interval` and
  `--max-minutes` require positive whole numbers.
- `--auto-land`: land each plain build (ship) task through the merge gate as soon as it is done. Builds made by a
  flow are never auto-landed: the flow's own land stage lands them after their review (council-build), or the
  captain lands the winner after the pick (best-of-n). A failed or conflicted auto-land preserves
  the build's state: a done build stays done. The reason goes in `land_error` with `land_error_at`,
  a wake is sent, and the stop line lists `land tX --plan p`. Cancellation or a separate hold still wins.
- `--setup CMD`: the default command `land` runs in the clean merged checkout before the check (for example
  `npm ci`). A land stage's own `setup`, then the build task's `setup`, win over it. Passed only to a `land` that
  supports `--setup`. A failed land records a separate landing error; a flow's land stage may be held
  while the build stays done.
- Only one `plan run` can drive a plan at a time (lock at `plans/<plan>/run.lock`). A lock left by a crashed run is
  taken over automatically, under a second guard lock and only if its owner record is unchanged, so a slow taker
  never removes a fresh lock. A run that cannot record itself as the owner (disk full) refuses to start.
- Ctrl-C / SIGTERM stop at once (the wait between passes is interruptible; Ctrl-C also switches automatic advancing off for the plan), release the lock and put back the
  caller's own INT/TERM traps. Running jobs keep going.
- Wake events: task held and task failed come from the task store on the state change (one each, never doubled);
  `plan run` adds "plan finished" (once per finished state, not every pass).

## A started plan advances by itself: `plan auto [status | on | off] [plan]`

After `plan run` (or `plan start`) returns with work left, one small background process per plan runs a `--once` pass
every `OSRC_PLAN_ADVANCE_SECS` seconds (60), with the same `--max-parallel`, `--auto-land`, `--setup` and provider. A
finished job is checked, landed if you asked for `--auto-land`, retried or held, and ready tasks start. Nobody has to call
`plan run` again. The task commands, `land`, the heartbeat and every `supervise` poll restart the process if it died.

What it cannot settle is a `supervise` event for the target `plan.<name>`, for the session that started the plan. The event
has the exact `NEXT` command and repeats on the usual reminder clock until it is settled:

| kind | when | NEXT |
|---|---|---|
| `question` | a task is held for your decision, or waits on a task that will never finish | `task release ... --answer`, or `task retry` |
| `failed` | a task failed for good, or a finished build did not land | `task retry`, or `land` (after a conflict: `git -C <worktree> rebase <branch>` first) |
| `stalled` | a job ended or a task is ready, and nothing moved for `OSRC_PLAN_STUCK_SECS` (300) | `plan run <plan> --once` |
| `idle` | you started a task by hand with `task start` and other tasks are ready | `plan run <plan> --once` |
| `done` | the plan finished; the text names finished builds that are not landed | `land`, or `plan show` |

- A task started by hand with `task start` is only checked. Its plan starts nothing else until you use `plan run`.
- A build whose commits are already in the target branch, merged some other way, is not reported.
- Consent to spend is never carried over. A launch that needs it is refused in the background and raises an event.
- `plan auto off` stops both the passes and the events; `plan run` or `plan auto on` resumes them. `OSRC_PLAN_AUTO=0` turns the
  process off everywhere, as do `OSRC_HEARTBEAT_DISABLED=1`, `OSRC_FLEET_SUPERVISION=0` and Windows. `supervise` then still
  reports a finished job nobody checked. The passes log to `plans/<plan>/auto.log`.
- The process ends with the plan, or once the plan cannot move and nothing changed for `OSRC_PLAN_KEEP_HOURS` (24).

## `flow ls | show <name> | run <name> [--plan p] [--var k=v ...] [--repo path] [--dry-run] [--same]`

A flow is a reusable recipe of tasks. `flow run` turns it into tasks in a plan, then you run `plan run <plan>`.

- `--plan`: plan to add to; created if missing. Default: a new plan named `<flow>-<date>-<time>`
  (it becomes the current plan if there is none).
- With no `--plan`, the generated name is always a new plan (`-2`, `-3`... if two runs share a second).
- `--repo`: git repo for build tasks (default: the repo you are in). A flow that builds code refuses to run without one.
  Adding to an existing plan with a different `--repo` is refused.
- All or nothing: the flow is validated and expanded in full first; if adding a task fails part way, the tasks this
  run added are removed. A plan the run created stays, empty; remove it with `plan rm` if unwanted.
- `--var k=v`: fill a flow variable. Missing required vars and unknown names (typos) are refused before anything is written.
  Values are inserted as plain text: quotes, `$( )` and backticks are never run. (The `check` var IS a shell
  command by design: the done check runs it in the task's worktree.)
- `--dry-run` shows the tasks and their cards before creating the plan.
- `best-of-n` gives independent candidates different build methods and the same check.
  `council-build` gives the two advisors different planning constraints. `--same` skips cards
  and keeps sibling isolation. The judge, shared build and later stages keep their usual briefs.
  Each task keeps its first card through retries, even if the model changes.

Built-in flows (`references/flows/`); your own in `$OSRC_HOME/flows/<name>.json` override them by name:

| flow | stages |
|---|---|
| `council-build` (`--var setup=...` for land) | two advisors on different frontier families (sol, opus) -> synthesize (opus) -> build (`devin-free`, then sonnet, terra) with `check` -> fidelity review (sol, must say VERDICT: PASS) -> land |
| `spec-build` | spec (opus) -> plan (sol) -> build (`devin-free`, then sonnet, terra) -> verify against the spec (sol, VERDICT) |
| `best-of-n` | `--var n=3` candidates built in parallel on different models -> compare (sol) -> captain picks |

`devin-free` as a model name means the model the live Devin catalog marks Free today (the one a bare
Devin run picks), looked up when the flow is expanded.

Models respect the exclude list: a stage tries its model, then its fallbacks, skipping excluded ones. If all are
excluded the task gets no model and the router picks (which also respects the list).

## Flow file schema

```json
{"name": "x", "description": "...",
 "vars": {"goal": "required", "check": "optional", "n": {"default": "3"}},
 "stages": [
   {"id": "build", "title": "Build {{goal}}", "shape": "ship", "verb": "edit", "deps": ["plan"],
    "model": "devin-free", "fallback": ["sonnet"], "check": "{{check}}", "setup": "npm ci", "prompt": "...", "retries": 1},
   {"id": "cand", "repeat": "{{n}}", "models": ["devin-free", "sonnet"], "prompt": "candidate {{i}} of {{n}}", "shape": "ship", "verb": "edit"},
   {"id": "review", "deps": ["build"], "verdict": true, "model": "sol", "prompt": "... end with VERDICT: PASS or VERDICT: FAIL - why"},
   {"id": "decide", "deps": ["review"], "hold": true, "title": "Captain decides"},
   {"id": "land", "land": "build", "deps": ["review"]}
 ]}
```

- `deps` name earlier stages only (no cycles). A dep on a repeated stage means every copy.
- `repeat` (1-10) makes copies `<id>-1..N`; `{{i}}` is the copy number, `{{n}}` the count; `models` rotates per copy.
- `hold: true`: a decision for the captain. Created as todo with `hold_after_deps: true`; once its deps are done the
  scheduler holds it and wakes you. Answer with `task release <tid> --plan p --answer "<decision>"`. With no prompt it is a pure gate
  (stored as `gate: true`): it completes with your answer as its result (`task release <tid> --plan p --answer "<decision>" --done` closes it at once). With a prompt, a worker runs with your answer in its brief.
- `verdict: true`: a reviewer. Trailing blank lines and `OSRC::DONE`, `OSRC::BLOCKED` or
  `OSRC::PROGRESS` marker lines are stripped from its job's `last.txt`. The last remaining line
  must match `^VERDICT: (PASS|FAIL)( - .*)?$`: bare PASS or FAIL, each optionally followed by
  ` - <reason>`. Put it outside code fences and before the required completion marker.
  `out.log` is never read. Missing, quoted, fenced (including an unclosed fence), or contradictory
  verdicts are ambiguous and hold the reviewer for you. A line containing both PASS and FAIL is ambiguous.
  - FAIL: the build it reviewed (its one ship dependency) goes back in line with the reviewer's reason in its brief
    (and its previous branch to start from), counted against that build's `retries`; then the review runs again.
  - On claim, the reviewer saves each direct ship dependency's commit in `reviewed_heads`,
    keyed by task id. A single build also gets `review_target` and `reviewed_head`.
    A changed commit returns the reviewer to todo without spending a review round.
    Cleaning up a merged branch and worktree leaves the completed review in place.
  - Budget used up (or no single build to redo): the reviewer is held with the commands:
    accept anyway `task done tV --force --plan p`, one more redo `task release tV --answer "<what to fix>" --plan p`
    (your answer goes into the build's brief), or stop `task cancel tV --plan p`.
- `independent: true`: candidates meant to stay apart (best-of-n `candidate`, council `advise-a`/`advise-b` ship with it).
  Copies from one flow run cannot `lane msg` each other (a direct message is refused, a broadcast skips them) until a
  stage that depends on them starts, and their brief says not to read each other's branches or worktrees. Every lane
  runs as the same OS user, so the worktree rule is an instruction, not a lock. Orchestrator messages always go through.
- `judge: true` and every `verdict: true` reviewer use the [review family preference](#give-the-reviewer-a-different-model-family).
  A flow with alternatives keeps its pick if already outside the input families, or moves to the first
  allowed outsider in its list. `judge_family_note` records the choice.
- `land: "<stage>"`: no worker runs; when its deps are done the scheduler lands that stage's task through `land`.
  The target must be one non-repeated build (ship) stage, landed by only this stage. Each try is counted
  (`land_attempts`); a failed land holds the stage. Resolve the build's landing error first, then
  `task release tL --plan p --answer "land again"`, or land by hand with `land tB --plan p` and
  `task done tL --plan p --force`. If the build itself is held, resolve and release it before the land
  stage. A land interrupted mid-way is tried again up to `retries + 1` times, then held.

Validation fails closed: a stage that is not an object, deps that are not a list, a non-text prompt/model/check, a
bad `retries` (0-10), a land stage that also holds/reviews/repeats, a hold+verdict stage with no prompt, or a flow
file the checker cannot read are all refused before anything is written.

## Fleet view

`bearings` and `rundown` add one line per active plan:
`plan p: 1 need you · 2 done · 1 underway · 3 next (1 ready)`. Finished plans are not shown (one jq pass over
all active plans; a plan whose finished marker is newer than its tasks is not even read).

## Extra task fields (written by flows, kept by the task store)

`hold_after_deps`, `gate`, `land_target`, `require_verdict`, `fallback`, `independent`, `judge`, `judge_family_note`, plus the scheduler's own bookkeeping
(`verdict_failed`, `reviewed_heads`, `review_target`, `reviewed_head`, `prompt_orig`, `attempt_base`, `land_attempts`, `land_started_at`,
`land_error`, `land_error_at`, `verifying_at`, `verifying_pid`, `verifying_start`); it reads the task store's
`claimed_at`, `attempt_token` and `launch_failed` when present. Tasks are created through the task store's
`_task_new`, in stage order (deps always exist first). See the header of `factory-flow.sh`.
