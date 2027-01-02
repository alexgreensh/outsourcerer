# Factory: plans and tasks (CLI reference)

A plan is a durable task graph that lives outside the orchestrator's head, under
`$OSRC_HOME/plans/<plan>/`. Each task is a JSON file; workers get everything they need from a
generated brief, so the orchestrator never relays context by hand. Needs `jq`.

## Contents

- Plans
- Tasks (`task add` options)
- States
- What `task start` does
- The brief (context handoff)
- Files
- Example

## Plans

| Command | What it does |
|---|---|
| `plan new <name> [--goal "..."] [--repo <path> \| --no-repo] [--base <branch>] [--no-use] [--share-findings \| --no-share-findings]` | Create a plan. Repo defaults to the git repo you are in (absolute toplevel); base defaults to its current branch. Becomes the current plan unless `--no-use`. Without a repo, ship tasks can be recorded but are refused at dispatch. |
| `plan ls` | All plans, `*` on the current one, task counts by state. |
| `plan cost <plan> <job> <dollars>` | Record the actual cost of one finished job with a missing or estimated price. |
| `plan share <name> on\|off\|auto` | Set [sharing](parallel-and-fanout.md#share-findings-across-different-tasks) for future launches. Off also stops new posts. |
| `plan status [name] [--json]` or `plan show [name] [--json]` | Finding counts and four buckets. **Captain's Call** (held + failed, with the release/retry command), **Done** (done, landed, canceled), **Underway** (running, verifying, with job id), **Next** (ready, and blocked with the blocking task and its state named). Then a `Dependencies` list (`t3 <- t1, t2`). |
| `plan use <name>` | Set the current plan (`$OSRC_HOME/plans/current`; for an orchestrator session, its own pointer, see below). |
| `plan rm <name> [--force]` | Delete a plan's records. Refuses while a task is running or verifying unless `--force`. Never touches git worktrees or branches. |
| `plan run ...` | The scheduler, provided by `factory-flow.sh`. If that script is missing, it stops with "plan run needs factory-flow.sh next to outsourcerer.sh". |
| `plan auto [status \| on \| off] [name]` | Whether a started plan advances by itself after `plan run` returns, and what it needs from you. See `factory-flow-cli.md`. |

Plan names: letters, digits, `.`, `-`, `_`, up to 64 characters, not `current`, and no leading dot.

For `--base`, a local branch wins over a tag of the same name. A saved branch
must still exist at launch. Remote branches such as `origin/main` and commit
IDs also work for both launching and previewing merge clashes.

## Find past work

Run `outsourcerer task search "connection refused"` in the project's Git tree.
The query is a literal phrase, ignoring case. Use `--all` to include other
local projects and plans without a repository. Outside Git, only `--all` returns hits.

Each retained task appears once, with its plan, ID, status, strongest matching
excerpt and evidence path. Reports rank first, then closing notes, task and plan
goals, then titles. Search masks credentials before cutting excerpts and skips
raw job logs. Without saved evidence it points to the report or task record.
`--json` returns an array with `plan`, `id`, `status`, `part`, `excerpt` and `evidence`.

Search returns up to 50 hits. It scans up to 512 plan directory entries and
2,000 task records, with at most 4,096 entries per task directory. It reads
up to 256 KiB per file, starting at the end for plan events. Damaged or
oversized JSON records can be skipped.

## Read plan usage

`plan status` counts distinct jobs, including earlier attempts. It totals their
recorded cash and weekly limit percentages. A blank price counts as zero only
when the job confirms free or subscription billing. Otherwise, missing or estimated
prices make cash unknown. Missing weekly readings and overlapping account measurements
make weekly usage unknown. JSON uses null for missing measurements.

For example, run `outsourcerer plan cost shop job123 0.25` after confirming
the price. Enter a nonnegative decimal in dollars, including zero for a free job.
Repeat to correct an entry. Status lists these amounts under `usage.recorded_costs`
and lists job IDs in `usage.waiting_jobs` and `usage.unpriced_jobs`. A measured
receipt supersedes an entry. Recording a cost leaves the shared ledger unchanged.

At completion, status and the scheduler name workers enrolled in the plan's
sharing group who posted no valid finding. Independent workers and workers
with sharing disabled are excluded.

## Tasks

Every task command takes `--plan <name>`; without it the current plan is used.

The current plan is kept per owner. The owner is `OSRC_PLAN_OWNER`, else `CLAUDE_CODE_SESSION_ID`.
A session with an owner reads its own pointer (`plans/.current.d/<owner>`) first, so `plan new` or
`plan use` in another session never moves its plain `task ...` commands. `plan new` changes the
machine-wide `plans/current` only when nobody else set it; otherwise it leaves it, prints which plan
stayed current, and (with an owner) makes the new plan current for that session only. A terminal
with no owner gets the same protection on `plan new`; its explicit `plan use` still switches.
`plan rm` drops every pointer to the removed plan.

A ship task's worker must be able to run its own tests. On the Devin lane, a ship task's headless
`edit` launches with `--permission-mode smart` (the `--perm safe` rung in `lib/perm.sh`: read, test
and build commands run; installs, mutating git, deletes and secrets still need a person, which a
headless run refuses) instead of `accept-edits`, which rejects every command that needs
confirmation. If the installed devin refuses that mode, the run says so and goes once more on
accept-edits. `OSRC_TASK_CHECK_PERM=off` keeps accept-edits. `task add` warns, naming the fix, when
a ship task's lane cannot run a command at all (tokenrouter, local without `OSRC_LOCAL_AGENTIC=1`,
warp without `OSRC_WARP_PROFILE`, or Devin with `OSRC_TASK_CHECK_PERM=off`).
`--provider <lane>` on `task add` is stored on the task, as its canonical provider name (see
"Lane names as --provider" in `lanes-and-models.md`). A leading `--provider` (before `task`)
works too and is stored when the task names no lane itself. `--cloud-ack` and `--provider` are
accepted before or after the `plan`, `task`, `land` and `flow` subcommands.

| Command | What it does |
|---|---|
| `task add "<title>" [options]` | Add a task; prints its id (`t1`, `t2`, ... allocated under the plan lock). |
| `task ls [--state s] [--json]` | Table: ID, STATE (derived: `ready`/`blocked` for waiting tasks), SHAPE, AFTER, JOB, TITLE. `--state` matches stored or derived state. |
| `task show <tid> [--json]` | Every field, the task's file folder, the last events. `--json` prints the raw task. |
| `task ready` | Prints `tid<TAB>title<TAB>reason` for ready tasks whose launch delay has expired. Tasks created at least 30 minutes ago come first, oldest first. The rest sort by how many distinct downstream tasks they unblock, highest first, then oldest first. Numeric task id breaks ties. |
| `task start <tid>` | Claim and launch one ready task as a background job; prints the job id. Refuses if the task is held, blocked (names the blocker), or already underway. A brief too thin to act on (no prompt or title; a hand-added ship task with no spec, check, dependency or captain's answer) is held instead, without using an attempt. |
| `task brief <tid>` | Build and print the brief a worker would get (also saved to `tasks/<tid>/brief.md`). |
| `task hold <tid> --reason "question" [--until "when"] [--default "answer"] [--risk label]` | Park a todo, failed, verifying or held task for a decision. A matching accepted rule answers immediately. Otherwise the heartbeat wakes you. A default needs a deadline such as `+30m`, `+2h`, `+1d` or `2026-10-24T09:00Z`. Only safe holds can use it. See [Answer rules](#answer-rules). |
| `task release <tid> --answer "decision" [--by person\|agent] [--said "exact words"] [--done]` | Answer a held task. It returns to todo and the answer goes into its own brief and its dependents' briefs. `--done` closes it instead, with the answer as its result. Only a registered orchestrator can use `--by person --said`. |
| `task done <tid> [--result "..."] [--force]` | Run the done check (the done contract in `factory-land-cli.md` when `factory-land.sh` is present; otherwise a basic check: the job ended `done`/`done?` with a non-empty result). Passes through `verifying`; on failure the previous state is restored and the reason printed. On success a scout's output is copied to `report.md` and an empty result is filled with a short summary. `--force` marks done by hand without a check (also for tasks with no job). |
| `task fail <tid> [--reason "..."]` | Mark failed (stops a live job). Dependents stay blocked. Raises a wake event. |
| `task cancel <tid>` | Mark canceled (stops a live job). Dependents stay blocked. |
| `task retry <tid> [-m model]` | Return a failed or canceled task to todo and clear the previous failure class, job, worktree, branch, base/head and evidence. Keeps history (`jobs`, `attempts`, last `result`). Choose a larger model with `-m` if the input exceeded the previous model's limit. |

For a flow reviewer with `require_verdict: true`, ordinary `task done` also requires a PASS
under the verdict rules in `factory-flow-cli.md`. FAIL or ambiguous output requires a new review
or an explicit `--force` override.

### Answer rules

**Look up an earlier answer.** Select the plan with `outsourcerer plan use notes`.
Plans in the same repository share decisions. A plan without a repository keeps its own.

```sh
outsourcerer rules find "Which format for notes?"
outsourcerer rules find "Notes format?" --json
outsourcerer rules decide "Which format for notes?" --said "Use Markdown."
outsourcerer rules forget ID
```

`find` lists exact matches first. A similar question must keep the same terms
in order after common wording changes, with at least two words or numbers.
For example, “Preferred notes format?” matches “Which format for notes?”
and skips “Preferred notes font?” and “Which meeting notes format?”
Similar matches are hints only. The lookup works locally,
without a model or network. Each result includes the original question, words, date,
source and ID. JSON also includes the scope, known options and relay session. No matches
prints `Nothing found.` or `[]`. A new answer to the same question says which ID it
replaces. Older answers remain marked superseded.

**Save a decision.** A personal task release saves the first **500 characters** of the
person's words, using the quote from `--said` for a relay. Agent answers and deadline
defaults stay out. For a decision without a task, use `rules decide` and type `decide`
to confirm in a terminal. A registered orchestrator can relay the exact words instead.
This command cannot create or accept a rule. A conflicting answer retires the old rule.

**Read a reminder.** The question in `task hold`, `task show`, the Captain's Call in
`plan show` and the lead held question in a local `supervise` event show up to **two**
current matches, or only the exact one when there is one. “You decided before” gives context only. It never supplies a default,
releases a task or goes in a worker brief. Only an accepted exact rule can answer on
its own. Tentative choices such as “maybe” or “for now”, one-time approvals and
risky answers say “asks every time” with a reason. They cannot train a rule.

**Forget an answer.** Use its decision ID from `find`. Confirm the ID in a terminal
or relay the request with `rules forget ID --said "exact words"`. This clears that
entry's words and any rule trained from it in `rules.sqlite`. It never restores an
older answer. Original task records, event receipts and past work remain unchanged.
The secret scan refuses suspected secrets before saving an answer. If the database is
busy or damaged, the task can still be held or released. A missed answer can be
recorded later with `rules decide`.

**Answer in chat.** A registered orchestrator can pass along the user's reply without a separate
terminal. Pass only words the user really wrote about this question. Silence, or an earlier answer
to something else, is not an answer.

```sh
outsourcerer task release t1 --plan notes --answer markdown --by person --said "Use Markdown for these notes."
outsourcerer rules accept ID --said "Yes, use Markdown for this question every time."
```

Append `--said "exact words"` to `rules accept`, `enforce`, `literal`, `pause`, `observe`, `delete` or
`undo` after the usual arguments. An empty quote is refused. Workers, jobs, lanes and CI cannot
relay. Registration identifies the session. The orchestrator must check the quote.

`task show` and the plan event log label relayed answers. `task show --json` records
`hold.answered_by` as `person`, `hold.relayed_by` as the session and `hold.said` as the first
**500 characters**. Rule receipts retain the relay too. A later automatic answer still counts
as `agent`, with the approval in `hold.rule_receipt`.

**Answer in a terminal.** Run `outsourcerer task release t1 --plan notes --answer markdown`.
Check the question and answer, then type the task ID. This records a direct `person` answer.
Other noninteractive answers count as `agent`. Only a deadline can record `default`.

**Always label risky holds.** Use `--risk paid` or `money` for spending, `delete` or `irreversible`
for destructive changes, `access` for permissions and `publish` or `public` for anything public.
These need a person every time. Rules never learn them, agents cannot release them and deadlines
cannot answer. Set the risk with `task hold` or `risk=` alongside `hold=` in a task list.
Only those explicit labels require a person. Words like `remove`, `token` and `merge`, and
`--deliver pr` or `branch`, exclude the hold from learning and automatic rule answers.
Agents can still release it and its deadline default still applies.

Two different tasks with the same personal answer to the same question produce a **draft**.
Matching ignores case, extra whitespace and trailing question marks. The scope is the plan's
repository path, or that plan alone when it has no repository. Explicit holds and flow decisions
use the question and flow title respectively. Worker errors and recovery instructions cannot
train rules. Questions and answers are limited to 500 characters for learning, with single-line answers.

- `outsourcerer rules list` shows the scope, question, answer and two examples.
- `outsourcerer rules ls --json` returns an array of display lines. With no visible rules it prints `[]` and a hint on stderr.
- `outsourcerer rules accept ID` shows the rule again. Confirm its ID to apply it to future matching holds.
- `outsourcerer task show t3 --plan notes` also shows the automatic answer and receipt. It counts as an agent answer.
- `outsourcerer rules undo notes t3 RECEIPT` pauses the rule and restores the hold without a timed default. Use the exact command on the receipt **before dispatch**. It cannot recall started work.
- `outsourcerer rules pause ID` returns the rule to draft. `outsourcerer rules delete ID` suppresses it for **30 days**. Only two fresh examples after that can bring it back.

Rules and [review guards](remote-and-review.md#repeated-findings) stay in `$OSRC_HOME/rules.sqlite`.
Terminal confirmation assumes you control the local account and files.

### `task add` options

| Option | Meaning | Default |
|---|---|---|
| `--prompt "..."` / `--prompt-file f` | What the worker should do. | the title |
| `--shape ship\|scout` | ship = changes code in its own git worktree and commits; scout = investigates and writes up, changes nothing. | ship if `--verb edit\|yolo`, else scout |
| `--deps t1,t2` (alias `--after`) | Must be done first. Only existing tasks, so the graph cannot loop. | none |
| `--spec <file>` | Spec handed to the worker (stored as an absolute path). | none |
| `--check "cmd"` | Optional command that must pass (exit 0) at the ship worktree root. Scouts skip shell checks even if this is set. | none |
| `--verb run\|research\|edit\|yolo` | How the worker is launched. | ship: edit, scout: run |
| `-m <model>` / `--provider <lane>` | Model and lane for the worker. | the normal routing |
| `--deliver local\|branch\|pr` | `land` merges locally, verifies and records the branch without merging, or pushes and opens a PR, respectively. | local |
| `--retries N` | Automatic retries the scheduler may spend. | 1 |
| `--hold "question"` | Create the task already held for a decision. | not held |
| `--files a/b.sh,docs/` (alias `--owns`) | Repo paths used for benchmark hints and checked before landing. A directory covers its descendants, so `docs` excludes `docs-old`. | none |
| `--strict` | Set `strict: true` on the task to block every change outside its declared paths. | off |
| `--flow <name> --stage <id>` | Provenance when a flow made the task. | empty |

## States

Stored: `todo`, `running`, `verifying`, `done`, `failed`, `held`, `canceled`.
Derived (never stored): **ready** = todo and every dependency done; **blocked** = todo with a
dependency not done. A failed or canceled dependency keeps its dependents blocked, and
`plan show` says it "needs the captain".

## What `task start` does

1. Atomically claims the task (todo to running, attempts + 1) under the plan lock. Two
   concurrent starts: exactly one wins.
2. Writes the brief.
3. Launches it through the normal `bg` path with the task's verb, model and provider, from the
   plan's repo. Ship tasks get `--worktree` pinned to the plan's base branch commit, so the task
   records `worktree = <repo>/.outsourcerer/worktrees/<job>`, `branch = outsourcerer/<job>`,
   `base_sha` before the job starts. A ship task in a plan without a repo is refused (fails
   closed rather than editing your checkout).
4. Records the job id on the task and writes `task_ref` (`plan/tid`) into the job folder.
   A disk refusal before launch restores the attempt. Other confirmed resource refusals with no job
   restore the attempt and delay launch by 30 seconds, then 60 seconds. The third holds the task.
   Other launch failures record the reason and details in `tasks/<tid>/launch.log`.

`task done --force` records a ship task's current worktree commit or, if the worktree is gone,
its branch tip. A review needs a recorded commit for each build before it can start.

## Declared files before landing

Use repo-relative paths. A single `.` claims the entire repo. Repeated slashes
and `/./` collapse. Absolute paths and `..` components are refused.
The ship gate compares the committed head with its merge base on the target
branch, so changes already on that branch stay out of the report. It checks both
names of a move, deletions, permission changes and symlinks. Extra tests and
docs are common, so outside paths normally trigger a warning. They block if
the task is strict or another unfinished task in this plan declares the path.
A file or symlink replacing a parent of a claimed path also conflicts.
Done and canceled tasks no longer claim paths. With no paths the gate reports
`not declared`, even in strict mode.

Read the short result in `plan status` or the next dependent's brief.
The full list and conflicting task IDs are in `tasks/<id>/evidence.json`
under `scope.outside` and `scope.conflicts`. Move unrelated changes out of the
branch or resolve the ownership conflict, then retry the gate.

## The brief (context handoff)

`tasks/<tid>/brief.md` is the generated task handoff. It is inlined into the launch prompt up to
16,384 bytes by default (`OSRC_BRIEF_INLINE_MAX`); larger briefs are referenced by path, which
the worker must be able to read. The lane also supplies its normal instructions.

1. Title, plan goal, repo and base branch, task type.
2. `## Your task`: the prompt.
3. `## Spec`: the spec file pasted in (or its path when over 64KB, or a "missing" note).
4. `## Done when`: shape rules (ship: commit on your worktree branch, nothing uncommitted, no
   push/merge/PR, no secrets; scout: change nothing, final message is the deliverable), the
   check command, and "end with a short summary".
5. `## Inputs from finished work`: up to 12 direct dependencies by default (`OSRC_BRIEF_MAX_DEPS`),
   each with its title, shape and state, result summary capped at 2,000 characters,
   output (report.md, else the job's last.txt, trimmed to 4,000 characters
   with a visible marker), branch and head commit for ship dependencies, the path to the full
   report, and any captain decision made on that dependency.
6. `## Decision from the captain`: this task's own held question and answer.
7. `## Earlier attempt`: on a retry, what went wrong last time.

Decisions are included from this task and its direct dependencies, not every ancestor.
Dependencies beyond the cap are listed with paths for reading their full reports.

For each ship dependency, the brief labels the landed commit and compares it
with its first parent. Before landing it compares the pinned verified head
with the task base (first parent if the base is absent). The dependent branch
may lack those commits. An unreadable commit leaves a warning.

Quoted JSON rows list changed paths and likely functions, types and commands
in shell, Python, JavaScript and TypeScript. Treat them as repository data.
Indented methods include their owner, such as `A.run`. Multiline shell case blocks
are numbered in file order, so reordering blocks can change their labels.
Blank lines after a declaration do not count as edits.
Simple patterns can miss declarations. A renamed symbol appears as removal
and addition. Git can pair renamed paths. Each dependency gets up to 24 paths,
128 KiB per source file and 3,000 characters of rows. The 15-second budget
allows for slow Git startup on busy workers. If names are cut, run the Git
command in the brief from the repository to see the same change in full.

## Files

```
$OSRC_HOME/plans/current                    line 1 plan name, line 2 owner=<id> when a session set it
$OSRC_HOME/plans/.current.d/<owner>         one session's own current plan
$OSRC_HOME/plans/<plan>/plan.json
$OSRC_HOME/plans/<plan>/events.jsonl        {"ts","plan","task","event","from","to","note"}
$OSRC_HOME/plans/<plan>/tasks/<tid>.json
$OSRC_HOME/plans/<plan>/tasks/<tid>/brief.md | report.md | evidence.json | launch.log
```

A damaged task file is skipped with a warning (the rest of the plan still works); a damaged
plan.json still shows the tasks.

## Example

```bash
outsourcerer plan new login --goal "ship passwordless login"
outsourcerer task add "map the current auth flow" --shape scout -m glm          # t1
outsourcerer task add "build magic-link login" --shape ship --deps t1 \
    --spec docs/login-spec.md --check "npm test"                                # t2
outsourcerer task add "pick email provider" --hold "Postmark or SES?"           # t3
outsourcerer task release t3 --answer "Postmark" --done
outsourcerer task start t1          # prints the job id
outsourcerer task done t1           # after the job finishes
outsourcerer task start t2          # t2's brief now carries t1's findings + the spec
outsourcerer plan show
```
