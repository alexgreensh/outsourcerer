# Changelog

All notable changes to the Outsourcerer plugin are documented here.

## 0.28.0

Outsourcerer tells you what a finished job left running, and stuck Devin jobs are stopped again.

**Nothing left running unseen**

- **When a job ends but something it started is still running, Outsourcerer says so.** `result`, `cancel` and `cleanup` name each process they could trace, with its age and CPU use. Before, a forgotten loop could use the computer for hours.
- **`cancel ID --strays` stops them.** It never happens by itself, since a worker may have been asked to leave a server up, and it never touches a process it cannot prove is the job's.
- **A stuck Devin job is stopped after 45 quiet minutes again.** Newer Devin versions keep writing to their log while stuck, which made those jobs look alive until the overall time limit.
- **`result` shows a Claude job's answer.** It could print the raw event log instead.

**Under the hood**

- **A half-finished update can still stop its jobs.** Each part that stops a job works even when the new code has not arrived yet.
- **Shell scripts are checked with ShellCheck** on pull requests and release branches. An error fails the check.

**Known limits**

- A process that separates from its job and loses its parent between two checks cannot be traced, so it is not named.
- Without `jq`, a stuck Devin job can still run to the overall time limit.

## 0.27.0

Workers now see what was decided before them and the messages waiting for them. Jobs that are just starting, or canceled early, report correctly.

**Decisions that reach the next worker**

- **A worker's brief lists earlier choices about the files it will touch.** Each shows what was picked, what was rejected and why, and whether a person reviewed it. Up to eight, flagged ones first.
- **`outsourcerer choice for PATH` shows the same on demand**, from any checkout of the repository.
- **`choice add --revisit "..."` notes when a decision is worth another look.**
- **The reasons are saved with the work.** Landing adds up to eight choices to the merge message, pull request or crew commit. Flagged and withdrawn ones stay out, and one that looks like it holds a secret is skipped with a warning. Set `OSRC_LAND_CHOICES=0` to leave them out.

**Messages that reach a working worker**

- **Any Outsourcerer command a running worker uses shows its unread messages** after the command's own output, up to three, each at most once every ten minutes. They stay unread until `lane inbox`.
- **Messages a job never read are not lost.** `result`, `supervise` and `land` give the count, and a retry or resume gets them in its brief.

**Also fixed**

- **A job that is still starting is no longer reported as interrupted.** This could happen when its status was read in the moment before its process was on record.
- **A job canceled during launch stays canceled.** Its worker could start anyway while spending, team or token limits were being set up.
- **A job stopped before its worker starts counts as zero tokens.** It used to read as "token usage unknown", which held every other task in a plan with a token cap.
- **`bg run - < brief.md` reads the task from the pipe.** The worker used to get a bare dash. An empty pipe, or a text too long to pass on, is refused with the reason and nothing starts.
- **A Gemini run that stops because a tool was refused says which tool.** It used to say only "empty output".
- **`choice list --repo` finds choices made in any checkout**, including one deleted since.
- **Recorded choices work on Windows.** Every one was refused as a possible secret when Windows had its own `bash`, which also held up landing.

**Known limits**

- A worker that never runs an Outsourcerer command sees no messages until it ends.
- A sandboxed worker cannot mark messages as read. A read-only one may see the same message on every command.

## 0.26.0

Model advice now learns from work that passed its checks, and the choices workers make on their own reach you as cards you can answer from a phone.

**Choices since you last looked**

- **Workers record the choices they make without asking.** Each one says what was picked, what was rejected, why, and whether it can be undone.
- **Mission Control shows them as cards, eight at a time.** Tap **Fine** or **Change it**, then **Send one reply**. Cards you leave alone stay open.
- **A choice that cannot be undone holds the work until a person answers.** So does one where nobody is sure. `--force` does not skip it.
- **Questions from your sessions appear on the same page**, with the reason and the recommendation.

**Advice from verified results**

- **Task, loop and landing checks record passed or failed.** A timeout or a missing tool counts for nobody.
- **`advise` moves only on verified results**, needs at least three in 90 days, and shows the counts and how far they moved the score.
- **Named reverts can count against a model**, if you set `OSRC_LEARN_REVERTS=1`. `outsourcerer outcomes` reports kept and rewritten work, which is never scored.
- **You can see which model ran.** When a CLI reports it, a mismatch is flagged. When it does not, you see the model that was requested, marked as requested. With nothing recorded, the label stays empty.

**Mistakes that stay fixed**

- **Each review finding becomes a check that starts by watching.** After 30 scans and 30 days without a hit it retires by itself.
- **A mistake that returns after its fix reopens and goes to the top of the list**, with the commit that brought it back. If the history cannot show that, it says so.

**Workers that stay out of each other's way**

- **Landing compares the files a worker changed with the files it declared.** Extra files give a warning. They block when the task is strict or another unfinished task claims the same file.
- **The next worker gets exact names** of the files, functions and commands that changed, read from the commit itself.
- **A reply is refused when the other worker wrote again since you last read.** Read the new message and retry.

**Also fixed**

- **`supervise --stop` no longer races with a watcher that is starting**, and it says so when one is still running.
- **Commands that printed nothing now explain themselves**, such as `machine ls` on an empty list and `fleet open --help`.
- **Background checks report when they are late or failing.** Healthy ones stay quiet.
- **A background job that is slow to start says so after a minute**, and names what it is waiting for when it can. Nothing is stopped. Set `OSRC_LAUNCH_WARN_SECS` to change the minute, or to 0 to turn it off.
- **A command whose output is captured returns without waiting for background work it started**, such as a model list refresh or your own check command.
- **A Gemini run that fails partway is reported as failed**, even when its CLI exits normally.
- **Personal approvals in tmux need someone attached to that session, and not from a job.** They are refused in `screen`, which cannot show who is attached. Use a plain terminal or tmux.

**Known limits**

- Read-only, text-only and remote workers cannot record choices yet.
- Only Gemini runs and runs inside Claude Code (`claudex` included) report the model that ran. The others show what was requested.
- One choices reply can wait at a time, across all projects.

## 0.25.0

A worker that asked a question now hears when no answer is coming, and a Codex job or plan can stop at a token budget.

**No more waiting on a worker that is gone**

- **`lane inbox` tells you when a worker you asked has ended, failed or stopped without replying.** It prints a `[tool notice]` line, and `lane inbox --wait` wakes on it instead of running out its 30 minutes.
- **A blocked or parked worker gets its own notice and stays tracked**, so a later reply still reaches you.
- **When the tool cannot tell, it keeps waiting.** It never reports an ending it cannot prove.
- **Sending to an ended worker still saves the message**, with a warning that it must resume to read it.
- **Questions sent before this version are not tracked for jobs.** Send them again to get a notice.

**Token budgets for Codex**

- **`bg --token-cap 500k` stops one job at a budget.** It warns at 80%, asks for a wrap-up at the limit and parks. `resume <job> --token-cap <more>` continues it once.
- **`plan start --token-cap 2m` shares one budget** across every job and retry in a plan. `lane token-cap cx 2m` sets a default.
- **A cap that cannot be measured is refused.** Only local Codex jobs have a verified live count. Other lanes, teams and remote jobs are turned away before launch.
- **A turn already in progress can run past the cap.** Lost or unreadable usage stops the job and counts as unknown.
- **A plan only spends against a live reading.** If a job's meter stops reporting, new launches wait.
- **Token caps need macOS or Linux.** On Windows a capped job is refused before it starts.

**Also fixed**

- **Resuming a capped job uses its original checkout**, and factory tasks follow the new job. This covers dollar caps too.
- **An interrupted resume can be retried**, cancelling wins over a resume that has not started, and cleanup leaves resumed jobs alone.
- **A dollar cap will not resume on an unknown total.** Unpriced OpenRouter calls hold it until the full spend is verified.
- **A question delivered just before a crash is still tracked.** A job whose identity cannot be read refuses direct messages.
- **A standing dollar or token cap holds when a job hops to another lane.** A hop that cannot be metered is refused.
- **A sandboxed worker's finished files are committed when the plan runs from a linked Git worktree.** The plan used to see no commits and run the whole task again.
- **That commit refuses more credential files** such as `.npmrc`, `.netrc` and client secret files, and the secret scan now knows npm and PyPI tokens.

**Known limits**

- A worker that ends and restarts between two checks can go unreported, and the wait then times out.
- Ending receipts are kept with session history and are not yet pruned.
- If committing a worker's files is refused because they look like secrets, the plan still retries the task.

## 0.24.0

Finished work reaches you and stays until you deal with it, an approval covers exactly the code that was read, and a plan can stop at a cash limit.

**Finished work reaches you**

- **Supervise shows every finished result, not only the newest per worker.** If printing fails, the batch waits for the next `supervise`.
- **A finished result stays on the list until you handle it.** A short reminder returns when you re-arm. Read it and then review, retry, land or cancel it, or use `supervise --ack <id>`. Reminders stop two hours after you read a result, or after a week if nobody does.
- **Results wait for you.** One that finished days ago, or before you took over a session, still arrives. Two sessions watching one folder each get it. A result from a session still open during the upgrade may show once more.
- **A worker that stops with a question shows the question**, as its own `question` event. The alert used to blame a permission wall.
- **A read-only worker that only announced itself has failed.** It used to count as finished. A failed job shows the refusal that stopped it.
- **`task search "words"` finds past work in this repository**, from any of its checkouts, with a masked excerpt and the path to the evidence. `--all` searches every local plan, `--json` is for scripts.

**Plans that notice what is missing**

- **Check that every item has a worker.** Declare `items:` and `covers=` in the task list. Missing and unknown items stop the start, repeated ones are named, and status counts covered and finished items.
- **`plan start --cash-cap N` holds new launches at the plan's limit.** A capped plan runs one worker at a time and waits for its price. A running worker can finish above the cap.
- **`plan cost <plan> <job> <dollars>` records a price no lane reported**, so a capped plan can go on. `plan start` names the lanes that may need it.
- **New items cannot be added to a task that already started.** Put them on a new task.
- **Plan status shows jobs, cash and weekly limit use together.** What was not measured reads as unknown.
- **The next free slot goes to the task that unblocks the most work.** Older tasks win ties and take priority after 30 minutes. `task ready` explains the order.
- **Finished builds that clash are reported before you land them**, once per clash, with both tasks, commits and files. Needs a recent Git.
- **A finished plan names workers who shared no findings**, among those enrolled in sharing.
- **Each ready task has its own waiting time.** Work on another task no longer delays the warning.
- **The "FAN OUT" suggestion counts jobs only.** Rules, checks, file lists and examples in a brief no longer count as separate work.

**Approvals and landing**

- **A review covers every build it checked.** If a commit changes or is missing, landing stops and names the build that needs a fresh review. A reviewer started by hand records its commits at once, so a late verdict cannot approve or reject a replacement build. Older reviews with a matching single commit still count, and a finished review stays finished after its branch is merged and removed.
- **A landing cut short by a crash is undone by the next one.** Your own edits are never touched, and a file of yours in its way stops it with the name.
- **Landing and crew only move the branch you meant.** A checkout that switches branches at the same commit stops the update. Landing also stops when Git cannot verify the worktrees.
- **Crew leaves a switched worker checkout alone**, and keeps the worker branch if another checkout uses it or Git cannot tell.
- **A conflict is only called a conflict when Git lists unmerged files.** Other failures show Git's own message with credentials removed.

**Workers start, or say why not**

- **A launch that fails for lack of process slots, memory or open files keeps its try.** It waits 30 seconds, then 60. The third refusal puts the task on hold.
- **A request too long for the model gets a larger approved fallback or a clear stop.** Paid models still need consent. A full conversation can restart on the same model. `task retry <task> -m <model>` picks another one yourself.
- **A missing plan base stops the worker before launch** and names the branch. Only a plan without a named base can start from HEAD.
- **Report-only tasks refuse write access.** A flow stage with `edit` or `yolo` and no shape gets its own worktree.
- **A Claude session starts with `--perm safe` again.** Its permission list is longer than tmux accepts in one command, so the session never opened. (#101)
- **Relaunching a Claude session brings it back.** The new command is prepared first, and if that fails the running session stays open. (#101) It also returns on the Claude account it started with.
- **A session started without an effort level can relaunch**, on Claude and Codex. An unknown effort is refused and named.
- **A worker that only reads about a blocked prompt is no longer stopped as blocked.**

**Accounts and limits**

- **Keep your main Claude account in reserve** with `accounts protect <name>`. Automatic lanes use it only when it is the sole eligible subscription, or when it has more than 15% left and every other one has 10% or less.
- **A usage reading written this second counts.** It looked like it came from the future, so a session under its cap was refused at random. A refusal now shows the usage, the cap, and which one stopped it.
- **GitHub watchers share one allowance and keep some calls for you.** Busy lanes wait their turn and resume after the reset. An outage or an expired sign-in is reported, and a result that could not be read is read again.

**Safety**

- **Safe mode asks about risky flags hidden in a short group.** `tail -qf` and `fd -Hx` now ask first, as `tail -f` and `fd -x` already did.
- **Error excerpts and shared findings hide the same secrets**, including passwords given as a separate command argument.
- **A stuck notification command is really stopped.** One that ignored the stop signal kept running in the background.

## 0.23.0

Mission Control tells you the truth about your fleet, work is no longer cut off early, and cleanup deletes nothing on its own until you turn it on.

**Mission Control shows what is true now**

- **Questions come first.** The page opens with what only you can answer. Stopped work has its own list with a plain reason for each and when it stopped. Earlier answers fold under their question, and long link lists sit in the details.
- **Mission Control follows the session, not the last report.** Unfinished work stops showing as running once its session ended. A day later its questions stop counting and the card moves to Shipped and ended, and after a week it leaves. The day gives you time to reopen a session that crashed. A permission prompt only you can clear keeps its card until it is cleared. A question also folds an hour after you wrote in that session's chat, unless it asked again. A session that starts new work after shipping gets its own card.
- **One count of what needs you.** The headline, the sidebar, the tab and the cards show the same number, and only questions a person can answer are in it. Work that asked its own lead session shows as stuck.
- **A branch with no push or review verdict for a day shows as parked** and no longer counts as working. A branch deleted after its merge is done, not failed. An approved job whose pull request was squash-merged reads Merged. An approval alone does not count as a merge, and neither does a merged pull request that carried different commits or went to another branch.

**Work starts, finishes and is not cut off**

- **`session start "<task>"` sends the task.** It waits for the prompt box, sends once and confirms. If the session asks something first, the command fails and says the task is not in it. If a menu opens at that moment, the task is kept and goes in once the menu closes, and the command says not to send it again. It used to drop the task without a word. On Windows the task is still sent separately, and the command says so and exits with 1.
- **Sessions start on a slow or busy computer.** A program your shell runs while it reads its startup files is no longer taken for the engine, so a healthy session is not closed at launch or soon after. A slow start gets up to 25 more seconds while something is still running.
- **A stopped session stays stopped**, even when the check that repairs a slow start runs at the same moment.
- **A session tmux refuses to create says why** instead of reporting that another start won.
- **Long Gemini reviews finish.** A background job gets 30 minutes to answer instead of 5. `OSRC_AGY_PRINT_TIMEOUT` still sets its own limit. A `research` job on any engine is no longer stopped because it wrote no file, and a quiet Gemini edit job gets the full stall window on every Gemini lane. Gemini and Devin jobs, which stay silent while they think, are no longer called stalled after a few minutes.
- **A background job no longer waits forever on a busy computer.** When no other job is running and only load is in the way, one starts after ten minutes.
- **Windows: ending a loop step no longer stops Mission Control**, and a step never replaces one that is running. Helpers that other work shares are not started inside a step there; the next command outside the loop starts them.

**Checks and reviews survive a crash**

- **Lanes recover from a crash.** If Mission Control or a poll dies between saving a passed check and queueing its review, the next poll queues it. A lane lock left by a dead process is released sooner, and its proof can run again. A review of a removed lane no longer counts for a new lane with the same name.
- **Removing a lane stops its running check** and leaves no result behind. Adding the lane again starts a fresh check that an older one cannot answer for. A check that finishes while its lane is busy waits and saves its result. A canceled proof no longer prints the previous pass.
- **Lane cleanup refuses links** in its own check and proof folders, so it never removes files somewhere else.

**Workers share what they learn**

- **Related workers can share checked facts automatically** in a plan or a fanout task list. Independent opinions and reviews stay separate. Use `--no-share-findings` for unrelated work, or `plan share <plan> off` to stop new posts mid-run. Workers are asked to post what failed as well as what worked, to read before anything long or costly and again before they finish, and to say what they did not check. Status shows how many findings were posted and read.
- **Shared findings turn away more secrets**, including passwords given as a flag and tokens set as variables.

**Safer cleanup**

- **Automatic disk cleanup is off until you turn it on.** Installing or updating never turns it on, and neither does a background job. Type `disk sweep own` to let it remove Outsourcerer's own finished output, or `disk sweep on` to include folders you claimed. `disk sweep` alone only shows what would go. An existing choice survives updates.
- **Cleanup checks more before it deletes.** A branch counts as merged only when a remote still holds its commits. Loops you can resume, open files, `.DO-NOT-DELETE`, your keep list, claims, nested repositories, network folders and folders swapped during the check all stop it. Freeing space under pressure, the sweep and `cleanup --apply` follow the same rules and take turns.
- **Finished lanes** can give back clean, merged worktrees after seven days once the sweep is on. If the job record is gone, `disk sweep` keeps the worktree and points to `cleanup`.
- **Disk status** runs checks together, prints free space first and names unfinished checks within about 10 seconds. A listing timeout leaves the pressure monitor running.

**Fewer interruptions**

- **Quieter.** A job that a running `supervise` covers is no longer reported as unwatched, and the suggestion to split one lane is made once, not every half hour.
- **Asking for help never sends anything.** `lane msg --help` used to send the word "--help" to every session, and `session send --help` typed it into yours. Both now print their usage. `exclude add` no longer accepts a flag as a model name.

## 0.22.1

**Fixes**

- **Codex cloud works with current Codex** (0.175.0 and later). `cloud start --vehicle codex` no longer needs an environment id there and passes the model you chose. When Claude is tight, `--vehicle auto` now picks Codex cloud on your ChatGPT plan before metered Devin. Tested against a stand-in CLI, not yet with a live cloud session. (#106)
- **Windows: finished cloud lanes no longer show as `failed`.** `jq` ended lines with an extra character there. Every `jq` call now reads the same on all systems. (#105)
- **Unsent Codex messages of two or three rows are read whole**, so a send no longer mistakes one for an empty box. (#102)
- **Mission Control reads Claude Code session files that lack a last newline.** (#103)
- **A one-time low-disk code works once.** A second command could use the same code if another launch was refused at the same moment.

**Interrupted work can be picked up**

- **Messages are not sent twice after a crash.** A sender that died before typing is replaced. If the message may have gone out, it is held for you: `session queue <session> <ticket> resend` or `drop`.
- **A cloud start that is cut off stays visible** in `status` and blocks a second start under the same name.
- **A session that hit its limit has one owner**, the watcher or the move to another lane. `session recover <id>` frees a move that was cut off.
- **Work paused for low disk space** resumes even when one of its two records is damaged. A child process started during the pause is paused and resumed with the rest.
- **Proof results are saved one at a time**, and a pass never clears a stop.

## 0.22.0

**Check these when you update**

- **Workers no longer get your logins by default.** Variables such as `GH_TOKEN`, `NPM_TOKEN`, `DATABASE_URL` and `SSH_AUTH_SOCK` are withheld from every worker and from sessions opened with `fleet open`. Give a job what it needs with `--with env=GH_TOKEN`. An unsandboxed worker still runs as you and can read your login files. `references/keycards.md`.
- **A revoked cloud consent stays revoked.** A nested launch or a retry could grant it again after `consent revoke`. `OSRC_CLOUD_ACK=0` now blocks cloud launches even with the flag.

**Fewer interruptions**

- **Reminders spread out.** An unresolved event repeated every 5 or 20 minutes for as long as it stayed open, even for a session that died weeks ago. The gap now doubles up to an hour, then becomes once a day, and a session that is gone goes quiet after a week. `OSRC_SUPERVISE_REMIND` still sets a fixed gap.
- **Asking for help never starts a job**, and a plan you paused on purpose is no longer reported as underused.
- **Warnings stay with their owner.** The end-of-turn check no longer calls another busy session stuck, and a job is no longer shown as blocked because its own test text contains that word.
- **Mission Control question cards remember.** An unanswered question keeps one card with its history, can be snoozed, and takes feedback such as "shorter". Different questions stay separate cards.
- **An answer wakes the session that asked**, from the page or from `hub answer`.
- **The Undo button** no longer hides the result after you move a project back.

**Planning and load**

- **Heavy local commands take turns.** Builds and test suites are planned from measured free capacity, learned peaks and project priority, and `status` says how long a job has waited.
- **Jobs on another computer you own.** `machine add`, then `bg --on desk` or `--on auto`. The other computer returns a branch for review. A lost connection means unknown, and a second copy is never started on a guess.
- **Team leads.** `bg --lead 3` lets one job run a small team with a shared limit on workers and time. Stopping the lead stops the team.
- **A killed loop can be resumed**, `loop escalate` included, and ending a loop stops the workers it started.
- **Plan tasks launch again on the Bash that ships with macOS.**

**Checking work**

- **Reviewers come from another model family** than the builder when one is ready. Exclusions win over pins.
- **`outcomes` shows what lasted.** Landed changes are checked through day 14, with cost per finished change by model, lane or kind. Checks that passed or failed also inform `advise`.
- **`drive` checks a product in a real browser**, and **`repro` tries a bug report twice in clean copies** before anyone starts a fix.
- **Proof is recorded by default** on ship tasks, in report-only mode.
- **`docs/STATE-MACHINES.md` maps every state**, and a test fails when the code and the map disagree.

**Early, try with care**

- **T3 Code**, both ways: T3 as a lane (`--provider t3`) and Outsourcerer as an agent inside T3 (`outsourcerer acp`). Tested against stand-ins, not yet against the real app.
- **Live rooms** (`room open`): an encrypted chat for two browser tabs and a read-only agent, on one Mac.
- **Main sessions** (`fleet open`, `tell`, `stop`) and **an always-on watcher** you install yourself.
- **A door for your own chat assistant** (`hub door`) to relay answers. Closed until you open it in a terminal.
- **Build folder cleanup** and **findings shared between parallel workers**. Both are off until you switch them on.

## 0.21.0

- **A started plan advances by itself.** A plan used to move only while someone ran `plan run`, so a finished job could wait for hours. Now a small background process per plan checks each finished job, lands it if you asked for `--auto-land`, and starts what is ready, about once a minute.
- **A plan that needs you says so until you act.** A land conflict, a held task, a failed task or a plan that stopped moving is now a `supervise` event with the exact next command, repeated while it is unresolved. `plan auto status` shows it on request, `plan auto off` stops it for one plan, and `OSRC_PLAN_AUTO=0` for all.
- **No desktop pop-ups unless you ask for them.** Desktop notifications are now off by default, because the session that runs the lanes already gets every event. `outsourcerer notify on` brings them back, `notify off` stops them, `notify status` says which. Beacons and watchers that are already running this version follow the switch without a restart. `OSRC_NOTIFY_CMD` keeps working when set, and events still reach `supervise`, Mission Control and the log.
- **`sol`, `terra` and `luna` follow Codex's own model list.** They meant GPT-5.6 even after Codex retired it. They now follow the successor Codex names (today `sol` is `gpt-6.2-sol` and `terra` is `gpt-6.1-terra`), in every lane, in `advise`, in the exclude list and in the effort floor. Without that list they keep their written ids.
- **`-m astra` runs on your ChatGPT plan and `-m neon` on your Google plan.** Both used to go to Devin, which can bill. Excluding `gpt-6.3-astra` now refuses `-m astra` too.
- **A bare model name nobody knows is refused** instead of sent to Devin. Name the lane with `--provider` to use it anyway.
- **New Claude models are known without an update.** The cached model catalog now refreshes in the background once it is a day old. It used to refresh only when missing or on request, so one cache was 4 months old. The check runs in `brief`, `advise` and `suggest`, needs no key and never delays a pick. A missing catalog is fetched by `brief`. `OSRC_MODELS_TTL` (seconds) changes the age, `OSRC_MODELS_AUTO_REFRESH=0` turns it off.
- **`fable`, `opus`, `sonnet` and `haiku` follow the newest release in that catalog**, in the exclude list and in `advise`. Offline they mean Fable 5.2, Opus 5.6, Sonnet 5.6 and Haiku 5.5. Excluding an older version still leaves the alias usable; excluding the current one refuses it.
- **`advise` no longer waits for its own background refresh** when its output is captured.
- **`crew` no longer loses work.** A worker's worktree is removed only when everything in it was integrated. Uncommitted, untracked or git-ignored files (dependency caches excepted) keep it, and a reverted worker keeps its branch.
- **`crew` integrates only finished, committed work.** Commits from a failed, blocked or killed worker are kept for you to look at, not merged. Files, commits or branch switches made by the `--check` command never reach your branch.
- **`crew` never overwrites your untracked or git-ignored files.** If the result adds a file you already have, it stops, names the file and keeps the result on its own branch. A secret scan that cannot read the changes now blocks them.

## 0.20.0

- **Mission Control shows the same number everywhere.** "Waiting on you" means one thing on Home, on the project page and in the sidebar: open questions from the last week plus agents that cannot go on. A plain board note or a question you already answered no longer counts. Older questions fold.
- **The project page is a list you can read.** Tracks are rows, grouped by where they stand (waiting on you, failed, being built, in review, not moving yet, finished), and the last two fold. A track run as several pieces is one row. Statuses count in the board's own spelling, so "done" and "Checked and merged" are finished and "queued" is no longer "working".
- **"While you were away".** After 30 minutes without you, Home says which projects moved and by how much, until you press Got it. The snapshot stays in your browser.
- **Folds fold, and the sidebar stays put.** Sections keep the state you left them in, and the sidebar no longer scrolls sideways.
- **Exports can no longer overload the machine.** An export that waited three minutes behind a slow one used to start its own, so on a busy Mac 35 ran at once and nothing finished. Now one export of each kind runs per installed version (the whole page, or one project), and a caller that waited too long stops with a clear message (exit code 75). An export ends after 10 minutes at most, and when its caller or the Mission Control server is killed, its child processes end too, also on a machine too busy to list its own processes. Supervisors share a recent export instead of each making one, and the page's background refreshes run one at a time.
- **Mission Control rests between slow exports.** On a loaded machine the server started the next export as soon as the last one ended. It now rests twice as long as the export took, 10 minutes at most, and a page request never starts an export it cannot wait for, so a poll no longer gives up while its export still runs.
- **Sessions on different versions share one Mission Control.** An older session used to stop a newer session's server, and the newer one stopped it back, each time paying for a full export. Now only a strictly newer version replaces a running server, once. 0.19 sessions leave a 0.20 server alone.
- **One job cap for the whole machine.** Each orchestrator kept its own cap, so five together could start 30 jobs. Background jobs (`bg`, `fanout`, crews, plan tasks, `resume`) now wait for a free slot, oldest first. `status`, `watch` and Mission Control say so: the track reads "Queued", not "Building". Default: two thirds of your cores, 4 to 16. A job gives its slot back when it ends, also in a container that never cleans up ended processes. Set `OSRC_JOBS_MAX` to change the cap, 0 for no cap. Interactive sessions, cloud runs and jobs started from inside another job do not take a slot.
- **`boost`: expert words for a vague prompt.** `outsourcerer boost "<prompt>"` (or `/outsourcerer:boost`) lists the exact terms that fit what you described, each with an ask, and the agent rewrites the prompt in front of you. It runs locally, calls no model, and never rewrites silently. See `references/prompt-boost.md`.
- **Plan limits you can read at a glance.** Each plan is one bar of what is left, with its reset day. A tick shows where steady use would be, and a plan that will run out early says when. Every plan is always listed, spent ones included, and a reading too old to trust shows no bar. Click a plan for all its windows. "Out" now means nothing is left; a plan with a little left reads "Nearly out".
- **Home uses the width.** Decisions and projects sit side by side on a wide screen, and the sidebar scrolls as one list.
- **Every fold works the same.** The whole header is the button, it stays in reach while you scroll a long section, and closing it brings you back to where it was. A project's hover card no longer covers the page you just opened, and the status bar stays on screen on long pages.
- **Agent counts are real.** Home showed "1 agent working" while six were. Queued, parked and idle tracks no longer count as working, and the export and the page now read every status word the same way.
- **`cancel` cancels.** A job canceled while it was still launching ran anyway. Job endings are now read by one rule everywhere, so a finished-but-unchecked job says so. A job started under another time zone no longer reads as dead, and `cancel` stops it.
- **An approval nobody owns still reaches you.** A job blocked on an approval, with no orchestrator attached, did not count as waiting on you.
- **Two installed versions no longer share an export.** One could print the other's result after waiting for it. An export waiting on a lock folder that vanished no longer spins forever.
- **Every command starts faster on a busy history.** The unwatched-job check started two processes per job ever kept.
- **Project history no longer holds up the page.** It is built behind the page, and one build costs about a third to a fifth of the processor time it did, with the same rows. The job reader reads each launch record once instead of six times.
- **Finished runs without an owner stay out of the way.** Everything still running or, however old, waiting on you (an approval, a failed proof, a review) is listed, plus the newest 20 that ended in the last day and a count of the rest. `OSRC_HUB_UNOWNED_ENDED` changes the 20.
- **Locks hold on Ubuntu 26.04.** Its `mkdir` can report success for a folder that already exists, so two processes could both win a claim, including the cash cap's. Every claim now uses a helper that has one winner, and a test refuses a bare `mkdir` claim.
- **Work that waits on you is never hidden.** A job under a board that needed an approval or an answer did not show anywhere. It now shows on its track, or as its own row, and counts in every total. Finished work that still needs your verdict no longer folds away.
- **A new question is not mistaken for an old one.** Boards reuse ids such as D1. Your old answer used to close the new question with the same id.
- **Large boards export on Linux.** A big board went past the size limit for one program argument and its project came out empty. Boards now travel through a pipe, and a project that cannot be read says so instead of looking quiet.
- **A bad record no longer breaks the page.** One unreadable job, review, odd board entry or missing page file used to hide more than itself. Each is skipped or named.
- **On a phone, opening a project takes you to it** instead of to the sidebar above it. Opening a question keeps it under your finger.
- **A busy Mission Control says busy, not broken.** While another export has its turn, the page keeps the last good numbers. It reports a failure only when one is real, or when it waited 15 minutes.
- **A stuck lock gets one cleaner.** When an export, a phone sync or a job died holding its lock, two waiting processes could both clear it and both go ahead. Now one clears it and the rest look again. Job slots also hold when two terminals use different time zones, and when only a job's supervisor was killed.
- **A notification that failed is sent again.** A lane counted as announced even when the message never went out. Now it waits in a queue until your notifier accepts it (tried again after 1 to 20 minutes, for up to a day), also after quiet hours and the cap. Several waiting lanes arrive as one message, and a notifier that hangs no longer holds up supervision at every event.
- **Cash caps reach you.** The 80% warning and the park each notify once, and so does a session whose message box is blocked. A launch refused because it needs your yes to spend, or because the plan reached its cap, tells you too, at most once an hour per lane. A routine update no longer repeats an approval you already saw.
- **Your phone copy cannot miss an update.** Changes that were never published are sent again, and a change you took back before it was published is taken back on the phone too. The orchestrator confirms with `hub link synced <id>` after publishing.
- **Plans start faster on a large repo profile.** `.outsourcerer.toml` is read in one pass instead of several processes per line, quoted keys may hold `[`, `]`, `*` or `?`, and a comment may hold any bytes.

## 0.19.1

- **`supervise` works on Linux again.** In 0.19.0 a lock helper read a variable before setting it, which bash 4 and newer refuse under `set -u`, so supervise stopped with an internal error on most Linux machines. macOS was not affected.
- **`cloud start --vehicle claude` works on Windows Git Bash (#92).** Git Bash has no tmux, so claude used to start without a terminal and fail after 30 seconds. It now runs through the same winpty broker `session` already uses on Windows. A host with neither tmux nor winpty still refuses the claude vehicle up front and says why, and `doctor` shows a "cloud: claude vehicle" line (ready via tmux, ready via the winpty broker, or unavailable with the reason). `OSRC_CLOUD_ASSUME_TTY` is now documented as a test hook, not a user setting.
- **The Devin lane works on a Devin Free plan (#95).** When Devin answers "Upgrade to Pro to access this model", a run where you did not pick the model retries once on swe-2-flash, which the Free plan serves, and says so in one line. A model you picked with -m is never swapped: the run fails with Devin's message and tells you swe-2-flash (or no -m) works. Outsourcerer remembers the Free plan for a day, so later runs, advise, the health probe and the offline default skip glm-5.2 / swe-2-high up front instead of paying a refused attempt each time. `doctor` says "Devin plan: Free, glm-5.2 / swe-2-high need Pro; using swe-2-flash" and re-checks every run, so an upgrade is noticed at once. swe-2-flash still asks for spend consent unless Devin's live catalog marks it Free.
- **Two watcher loops no longer both send `continue`.** A live claim was judged stale against a pinned clock, so a second loop broke it and sent a duplicate.

### Known issues

- In CI, the oldest of three stacked `supervise --loop` waiters can exit without printing "superseded" (test_watchsvc ping-pong). The waiters do not double-run; the fix is in progress for 0.19.2.

## 0.19.0

### Added and fixed

- **A message typed into an open approval menu no longer freezes the lane.** Claude Code puts such text in a composer under the menu ("Send or clear your message to answer") and appends every answer key to it. `session send` and the autonudge now never type into an open menu: they say "menu open, message queued" and deliver the message once the menu closes. The screen reader names this state (`menu-unsent`), supervise reports it as `composer-blocked` with the exact next step, and every answer Outsourcerer sends clears that text first and fails loudly if the menu stays open. Claude Code 2.1.345's lower-case menu footer is now read as a real permission prompt (command included) instead of a generic menu.
- **The README says what Outsourcerer does today, and only what we can back.** It leads with "Stop being the bottleneck for your own AIs.", a 60-second start and three plain promises. Claims that a routed model gives better output are gone until a bench measures it; the Mission Control section no longer renders below the page footer; the full feature list moved to `docs/what-it-does.md`.
- **Names you can hold.** New aliases, old names keep working: `checkin` (= `brief`), `spend` (= `tab`), `advisors` (= `second-opinion`), `connect codex|droid|cursor|hermes|devin` (= `parity-*`), `supervise --install` (= `watcher install`), and driving modes `autopilot | ask-first | hybrid` (auto/manual still accepted, your saved mode is untouched). `--help` now opens with what the tool is and ends with these names.
- **Outsourcerer taps you on the shoulder.** When a lane needs you (an approval, a question, a limit, a failure) or finishes, you get one desktop notification on macOS or Linux, or through your own command (`OSRC_NOTIFY_CMD`, which is how a phone push plugs in). One per lane and state, at most 5 per 10 minutes, silent during `OSRC_NOTIFY_QUIET` hours, and it carries only the lane name and a short headline, never the lane's output. `OSRC_NOTIFY=0` turns it off.
- **The `outsourcerer` command now exists, and the first run says hello.** `outsourcerer install-cli` puts a small launcher in `~/.local/bin` (or `--dir`) that always runs your newest installed copy, so plugin updates need no reinstall, and it never overwrites a file it did not write. The first session brief now opens with a short welcome and offers one free, read-only first job (mapping your repo) before asking how you want to drive.
- **supervise stops crying wolf and never misses a local hand-in.** A lane added with `lane add --repo <local clone>` that committed READY without pushing is now seen as READY instead of "never started"; a lane that committed READY in its worktree is reported done instead of being autonudged; sessions you ended with `session stop` stop firing events, approval reminders for menus already answered are dropped, and a lane idle while its background test run is busy on the CPU is no longer called stalled.
- **Retries search instead of repeating.** When a task or `loop verify` attempt fails, the next try is told every approach already tried (with its check result and change size) and asked for a different one, and it starts from the best earlier attempt (most checks passing) instead of from scratch.
- **A session that hits its plan limit moves its work.** When a Claude Code, Codex, Devin or Antigravity session shows its own limit banner, supervise now parks that lane until the reset the banner states, so new runs and plan tasks skip it. It saves the stopped screen as a handoff and names a ready lane to continue on: in auto mode it starts that session for you once, in manual or hybrid mode the event carries the exact command. It never moves work onto a paid lane without your consent, waits out short backoffs instead of moving, and ignores screens that only quote a limit message.
- **Lanes share what they find, candidates stay independent, judges come from another family.** `lane msg "<text>"` with no recipient now goes to every lane. Best-of-n candidates and council advisors can't message each other until the judge starts, and a reviewer or judge that would run on the same model family as the work it checks moves to another family when its list has one.
- **Every lane shows one attention state.** `fleet ls` has an ATTENTION column, and `fleet show`, `fleet ls --json` and the Mission Control export (`attentionState` on each lane) carry the same word: needs-you, working, stuck, done-unchecked or done-verified. "Verified" means a passing proof that ran real checks, an approving review or a merge; anything else that finished reads unchecked.
- **Cash caps for paid jobs.** `bg --cash-cap 5 ...` (or a lane default with `lane cash-cap or 5`) watches what a job spends while it runs on an OpenRouter lane (other per-use lanes refuse the flag, since their spend can't be read live): at 80% you get a heads-up in the log and Mission Control, at 100% the job is asked for a short wrap-up note (what's done, what's left, how to resume) and then parked instead of failing. `resume <job> --cash-cap 10 --spend-ok` picks it up with the note in hand. The Tab's ledger row shows the cap and the park.
- **Outsourcerer works in parallel by default.** `plan start` sizes its launch cap from your idle cores, free memory and plan size (not a flat 3, never below 2) and says why, how many tasks start now, and the critical path. A single lane handed several independent deliverables prints a `FAN OUT` line with a ready `plan start` split, and `supervise` raises `EVENT underused` with the exact launch command while ready work waits under the cap. A Claude plan session no longer reads "bills unknown" and gets refused when `claude auth status` is slow under load: the read is retried, then the last plan reading (15 min) is reused.
- **Mission Control on your phone keeps one link.** `hub link <url>` pins one private artifact for all your sessions (a second one is refused), `hub report` and `mc` print that phone link, and supervise wakes one orchestrator with `EVENT mc-sync` at most every 5 minutes, only when something really changed, with a size-capped payload of just the changed projects.
- **`--perm safe` stops asking about harmless commands.** Its ask rules now match a flag only as its own word, so `tail -3 lib/devin-free.sh`, `echo syntax-ok` and `ps -eo … | grep -E` run without a human, and no rule matches flag text inside a quoted argument any more (`ps -o etime=`, `sed 's/--out//'`), while `tail -f`, `find -ok`, `ps -E` and the other risky forms still ask.
- **Devin jobs start only the MCP servers they ask for.** Each Devin job now runs with no MCP servers unless the task names some (`--with mcp=a,b`, which Devin jobs now honor; an unknown name stops the job before it starts). Your sign-in, skills and settings still reach the job. `OSRC_SESSION_MCP=full` keeps every configured server.
- **Devin's rolling free-model rate limit is handled as its own refusal.** "Reached free model rate limit … resets in N minutes", a short shared window across all free swe models, now parks the Devin lane for Devin's stated reset and records the job `rate_limited`, instead of reading as a paid-balance refusal. No sibling probe is spent (one shared bucket), dispatch and fallback skip Devin until the reset, and `posture reset` clears early. When no reset parses, the park is a labeled estimate (`OSRC_DEVIN_RATE_LIMIT_DOWN_TTL`, default 20m).
- **The park can't overrun what Devin asked.** A stale or just-passed reset clock no longer rolls the lane down for ~a day: the stated duration wins when the two disagree, anything past ~6h reads as unparseable, a minutes-long limit no longer marks a declared daily cap spent, and a shorter window never cuts a longer confirmed lane mark. Jobs that only quote the wording keep their real failure reason, and a paid run refused by the free bucket is told so plainly instead of being called a paid model.
- **`cloud start` no longer refuses over a gitignored key file it could never send.** The hosted session clones your pushed remote, so an ignored, untracked `.env` in your checkout stays on your machine and the launch goes ahead with a note. A tracked or unignored key file still blocks, and so does a key pasted into the brief. A blocked `session start` now points at `run`/`edit`, which move the work into a secret-free copy for you.
- **Proofs find your tests on their own.** When a lane has no check configured, `proof` (and a cloud lane's READY) now runs the repo's obvious one, read from the base branch: `.outsourcerer.toml` `[factory] check`, then `package.json` "test", a Makefile `test` target, pytest config, `Cargo.toml`, or an executable `tests/conformance.sh`-style runner. It prints the command and its timeout (900s) before running, skips a tool this machine lacks instead of failing the lane, and flags a lane that edits the file naming its check for review. Opt out with `--no-detect` or `OSRC_PROOF_DETECT=0`; with nothing to find, the proof stays "unverified" and names every file it looked for.
- **`doctor` and the plan-quota check know the free-model rate limit too.** `doctor` now says RATE-LIMITED with Devin's reset instead of "UNCONFIRMED", and a rate-limited check model no longer counts as proof the daily quota is spent. The test gate also fails when a suite filter selects nothing, instead of passing on zero suites.
- **`bench routing` measures one model against routing.** Six small bug-fix tasks with real tests run once on the model you name and once wherever `advise` sends each task, scored by tests passed (the original tests, so editing them never counts), guard findings, wall time and cash. It only prints the plan and cost unless you add `--run`, and paid lanes need `--spend-ok`.
- **A `done?` job records `completed_unverified`.** A delegate that exits 0 without the `OSRC::DONE` marker was stored as `blocked/provider_error`; it now records what it is: finished but unproven.
- **The outcome log stops blaming providers for endings they didn't cause.** A job you cancel records `abandoned/user_cancelled`, a job killed from outside records `external_kill`, an Antigravity print timeout records `timeout`, and a lane refusing an unsafe verb records `refused`, instead of all four reading as `provider_error`. Interactive sessions now write one outcome row per run when they stop or reach their done contract.
- **Honesty checks follow every lane.** Worker briefs now say not to weaken tests and to list what was not verified, READY proofs and review items carry any reward-hacking findings, and supervise wakes you mid-run the first time a lane's commits show a new one.

- **Hardened before release.** A 16-agent torture room went through this release before it shipped, and every serious finding below the known issues was fixed with a test that failed first: the cash cap now refuses instead of reading $0 on lanes it cannot meter, and a parked job resumes once; a limit hop never puts two agents in one worktree; the supervise lock has one owner and breaks a stale lock atomically; the honesty guard can no longer be blinded by `diff.noprefix`, and a fresh state folder no longer skips it; `install-cli` quotes its path; `--perm safe` asks again for `sort -o`, `pytest --basetemp`, quoted and fused flags; the Devin harvest no longer overwrites your dotfiles or symlinks; parallel Devin overlays and the send queue no longer lose or double messages; a multi-part brief sent with `session start` gets the fan-out nudge.

### Known issues

- **Spend events don't notify yet.** Lane events (approvals, questions, limits, failures, hand-ins) notify you; cash-cap and spend-cap events (the 80% heads-up, a park) are written to the log and Mission Control but don't send a desktop notification. Fix is in progress for the next release.
- **The cash cap meters OpenRouter lanes only.** On any other per-use lane, `--cash-cap` refuses rather than pretend to watch spend it cannot read live.
- **Devin MCP reaping is not in this release.** Devin jobs start only the MCP servers they ask for, but leftover MCP processes from older runs are not cleaned up for you.
- **A few smaller rough edges** found by the torture room are open: a limit hop says "launched" before the launch is confirmed; a truncated proof file can blank the attention column for every lane; `supervise --stop` can miss a waiter in its first second; `--perm safe` does not ask about fused flag clusters like `sort -uo f`.

## 0.18.1

### Added and fixed

- **Disk protection works on macOS.** When space runs low, heavy jobs on a Mac now pause and resume on their own, as they already did on Linux.
- **Antigravity runs headless.** Fresh clones no longer hang on "Trust this folder?", quiet jobs aren't killed as "never started", and lanes launch without your MCP servers unless you add them with `--with mcp=<name>`.
- **Devin ship tasks can run their tests.** Ship tasks get a permission rung that allows test and build commands, while deletes and everything else still ask.
- **Your disk floor reaches every launch.** `OSRC_DISK_MIN_GB` set on a plan carries through to each task it starts. A launch refused for space leaves the task ready, with the one-line retry.
- **Fewer surprises across lanes.** Every lane name a plan prints, `gmnative` included, works with `session start`, and `plan new` no longer takes over another session's current plan.

### Changed

- A paused lane always resumes: an interrupted resume is picked up by the next one, and a pause and resume run in different time zones now agree.
- A stalled delegate that only ticks a timer is stall-killed again on every lane. Antigravity alone gets the longer check, since it prints nothing until it finishes.
- Several Mac-only (bash 3.2) bugs are fixed: a wrong process id in the disk and Antigravity paths, a test helper the Mac doesn't ship, and a lane check that could fail under parallel load.
- Contributors can run the test gate under any bash with `OSRC_TEST_BASH=/path/to/bash bash tests/conformance.sh`, to catch Mac-only bugs on Linux.

## 0.18.0

### Added and fixed

- **Paid models always ask first.** Every launch path (run, sessions, relaunch, model switch, continue, fallbacks, probes) now checks the exact model that actually runs, so a paid model can never slip through as free.
- **Parallel by default.** Say "use Outsourcerer" and independent work fans out across lanes at once, and one held question never stalls the rest of the plan.
- **A watcher you can't lose.** One command installs a standing supervisor that covers every job, session and cloud lane and resumes work on its own after a limit resets. Until it's installed, Outsourcerer says so.
- **Your disk and files stay safe.** Each person gets a floor scaled to their disk, heavy jobs pause instead of dying when space runs low, merged lanes are reclaimed first, and cleanup never deletes a worktree holding untracked or ignored files like a `.env`.
- **Mission Control tells the truth.** Hover any track to see its lane, model, issue and PR; cards refresh from live state, and a stale card nudges its orchestrator.

### Changed

- Interactive Claude lanes start without MCP servers, which keeps them light. Add `--with mcp=<name>` or set `OSRC_SESSION_MCP=full` for a lane that needs a connector.
- A lane cap whose meter has no fresh reading now refuses launches on that lane, and the refusal names the fix.
- `loop escalate --spend-ok` consents only the rungs you named; a paid default rung stops and asks.
- `cleanup <id>` refuses a worktree with untracked, ignored or hidden files and names them. Rebuildable caches (`node_modules`, `.venv`, `__pycache__`) don't block it, and `--force` still removes it.

Thanks to @danikdanik for the reports and fixes this release builds on (#83, #84, #86, #88).

## 0.17.6

### Fixed

- **Model picker reads files as UTF-8** on every system, and Mission Control's server does too.
- **Limit and exclude lists show up in advise again.** A lane at its limit is named as parked with its quota, and excluded models are never scored.
- **Test suite runs on every platform again**, including the new release checks.

## 0.17.5

### Changed

- **Project pages look like the build board.** Done so far, release time and what waits on you up top, then the decisions, the ship steps and the work grouped by theme, all in plain words. Home and the sidebar show projects and decisions only, never lane or session lists.
- **Stale is labelled stale.** A project whose session has not reported for 30 minutes says "Last update from its session: N h ago" and hides its old next step. A decision not re-confirmed for 2 hours says so and drops below fresh ones. Quiet projects fold away.
- **Orchestrators keep their card current.** The stop guard asks a session to refresh its Mission Control card when it is older than 30 minutes or holds a stale decision. Questions need background, a recommendation and at least two choices.
- **Model picker on live data.** `advise` scores models on CursorBench, Terminal-Bench and OpenRouter, compares every effort level, picks the cheapest that clears the bar on real cost per task, and parks lanes at their limit with the time they come back. Answers come from a warm cache in about a second.
- **Session count.** Each project shows how many sessions are working now and how many it has run in total.

### Fixed

- **Mission Control is fast.** Edits show up in a few seconds, and a server left running by an older install is restarted automatically.
- **No blank page after an upgrade.** The page's script hash is computed from the file actually served.
- **Plan labels are right.** Devin and Factory Droid read as subscriptions; Antigravity's headline is the main Gemini pool, and its signed-in plan is never treated as paid. Free Devin models no longer ask for spend approval.
- **Supervise reads quota screens.** An Antigravity "quota reached" or retry timer is reported as a limit with its reset time, not as a stall.
- **Safer auto-approvals.** The safe policy reads Devin's new approval dialog and approves read-only commands, while environment settings that could run another program still wait for a person.
- **Session start is steadier**, and the Antigravity input hint is no longer mistaken for unsent text.

## 0.17.3

### Fixed

- **Plans are always current.** Mission Control checks your plan limits the moment you open it and every 5 minutes after, and the refresh button forces a real check.
- **Antigravity shows your Gemini quota.** The headline reads the Gemini pool, not the Claude and GPT pool that sat at 0.
- **Refresh actually refreshes.** It re-reads every project and redraws the page, instead of timing out quietly.
- **Done stays done.** A project you mark shipped stays shipped in every tab and after restarts, and "running" counts only lanes that are working.
- **New Gemini models are picked up automatically.** Outsourcerer asks Antigravity what it serves, so gemini-pro now runs Gemini 4 Neon, --effort picks the matching rung, and advise warns when its benchmark scores are over a week old.

## 0.17.2

### Fixed

- **Finished lanes leave the review list.** Work that already landed on main closes its review item, so "waiting for review" counts stay honest.
- **Watchers stay on their own session.** Supervise reports only your lanes, a stall reports once instead of on every re-arm, and auto-review claims only the exact item it checked.
- **Sandboxed lanes ship their work.** When a lane's sandbox cannot commit, Outsourcerer commits it after a secret scan, with hooks off. Devin edit lanes may run their tests.
- **Safer answers to prompts.** A plain "yes" never picks a lasting "always allow", and "yes" on a menu with two Yes rows is refused as ambiguous.
- **Cloud and routing fixes.** Claude cloud launches run under the account that was checked and only count real session links. Gemini text runs stay keyless. "On my Mac" routes local, and SWE-2 Flash counts as free.

## 0.17.1

### Fixed

- **"Things need you" is clickable again.** Each decision sits in the tile as its own link and opens its card; the tile itself opens the most urgent one.
- **No more wall of alerts.** The top strip is back to one "Live" line. Lanes waiting for review and missing watchers show as one short "Claude's to-do" line per project, since they are the orchestrator's job, not yours.
- **Every question explains itself.** `hub report --ask` now needs `--why` (background in plain words) and `--rec` or two `--option`s, and the card shows the background, the pick, the choices and how long it has waited. An older bare question says it came without background.
- **Faster CI.** The test gate runs in parallel slices, so a release check takes minutes instead of half an hour.

## 0.17.0

### Added

- **Lanes can't fool their own checks.** `outsourcerer guards run` checks a lane's changes before it hands in. Checks and their settings are always read from the main branch, so a lane can't loosen the check that judges it; if it edits one, the reviewer is told. New checks start in watch-only mode, and a blocked lane can still pass with a stated reason that goes to the reviewer, so work never gets stuck.
- **No more comment slop.** A built-in check catches comments that narrate the edit ("added", "per the review"), excuse comments ("hack", "not sure why") and markdown files nobody asked for. Comment-heavy blocks are flagged in watch-only mode. Plain pattern matching: zero tokens, about 2 seconds.
- **Done means proven.** `outsourcerer proof run` runs the lane's checks itself and writes the proof: commit, commands, exit codes, pass and fail counts. A hand-in without proof for its exact commit goes back to the lane automatically. Mission Control shows "proved: 139 pass, 0 fail" or "unverified" with the reason.
- **Three tries, then a person.** A lane that fails its proof three times stops and lands on your needs-you list with the failing lines, instead of looping and burning tokens.
- **Reviews say their verdict out loud.** Reviewers start with one line, `VERDICT: MERGE`, `CHANGES must-fix=2 nit=1` or `BLOCK`. Only must-fix findings send a lane back; nits and pre-existing issues become notes. Re-reviews see only what changed since the last round: 61% smaller prompts.
- **No lane waits unseen.** A lane that sits idle while its own background job runs, or after promising to "continue when it finishes", is now `stalled`, a separate event from idle. The watcher nudges it once by itself and tells you if that doesn't get it moving. Lanes waiting on a person are never nudged.
- **Prompts never wait quietly.** Approval prompts and questions repeat every 5 minutes with their age, and an answer keypress that didn't land is reported instead of assumed. If your lanes have no watcher running, the next engine call and Mission Control both say so.
- **Mission Control never looks dead.** A "Live, updated 5s ago" line is always on screen. A tab left over from an older Mission Control says so and offers Reopen instead of spinning, and Mission Control opens by itself when work starts on your desktop (`OSRC_MC_AUTO_OPEN=0` turns that off).
- **Repos tune their own checks** in `.outsourcerer/guards.conf`, and `.outsourcerer/guards/`, `guards.conf` and `verify` can now be committed while lane state stays ignored.

### Fixed

- **Every wake arrives once.** The watcher no longer repeats an event it already delivered, never drops one when a lock is busy, and an old done file can't make a working lane look finished.
- **The Claude desktop app's stock base URL no longer reads as a proxy.** `ANTHROPIC_BASE_URL=https://api.anthropic.com`, which the desktop app sets in every session, used to mark a plan login as billed per use. The stock value now counts as first-party in the environment, and in `settings.json` when jq is installed. Any other host or path still counts as a redirect, and a `settings.json` that cannot be parsed is still checked line by line. Thanks @NehoraiHadad (#78).
- **Windows `session send` stops pressing extra Enters.** Once the engine has visibly started or finished a turn after your text, the winpty broker no longer presses Enter again, so a send can't land twice. Text typed while a turn is still running keeps its retries until a new turn proves it went through. Thanks the maintainer G's Agent (#77).
- **Steadier tests.** test_supervise runs in about a minute instead of ten, with every check kept. Local checks run on a near-midnight clock so date bugs show up before CI.

## 0.16.4

### Added

- **Windows sessions work end to end.** On Windows Git Bash, `session start`, `send`, `read --state`, `clear` and `stop` now run through the winpty broker with Codex, and a new `session answer <n>` picks an option in an open menu. A start whose engine dies at boot fails loudly with its last output instead of saying "Started", `send` refuses to type into an open menu, and it presses Enter only once. Thanks @NehoraiHadad (#75).
- **Mission Control follows your system theme.** With no saved choice, the page opens in light or dark to match the OS. Thanks @danikdanik (#73).

### Fixed

- **Windows drive paths.** Running the engine as `C:/.../outsourcerer.sh` loaded none of its libraries, so background runs failed with "nothing started". Drive paths are now treated as absolute. Thanks @NehoraiHadad (#74).
- **`outsourcerer mc` opens the page and returns.** It reuses a Mission Control that is already running, or starts one in the background, instead of running a second server in the foreground that never returned.
- **No endless "Loading" after a restart.** Mission Control shows your last saved projects at once and swaps in fresh data when it's ready.
- **Long plan headlines no longer crush the plan name** in the sidebar ("A n t i g r a v i t y" down one column). The row shows the percentage; each model group is listed below it.
- **Devin says what its limit is.** "Free · no limit" for its free models, with a note that Devin Cloud runs use your plan's cloud quota, which the Devin CLI does not report.
- **Cleaner names.** Short id fragments like "49e4" no longer show up in lane and project names.

## 0.16.3

### Added

- **Every project keeps its full history.** Each project page shows a timeline of every lane that ran and how it ended, every release shipped, every PR merged and every issue closed, with links. Home cards sum it up in one line. GitHub data is read only and refreshed at most every 10 minutes.
- **All your plans at a glance.** The plans card lists every checked plan with what's left and when it renews.
- **Every plan checks itself.** No plan on the card says "not checked yet" any more. Codex is read live from `codex app-server` (both windows, with reset times), Antigravity from its own `/usage` screen (each model group's weekly and 5-hour quota), Devin shows its free models and plan, Factory Droid confirms the sign-in and shows pay per use, and Claude shows its last statusline reading with its age. Checks run in the background, are cached, and every row says when it was checked. Names wrap instead of truncating, the icon sits beside the name, and pills no longer clip.

### Fixed

- **Renewals always read in days.** Saved plan checks from earlier versions now show "Renews in 3 days · Thu 19 Nov" instead of hours.
- **Real names everywhere.** Lanes and projects show human names, never session ids.
- **Finished lanes stay visible.** They fold under Finished instead of disappearing.
- **A calmer plans header.** One line, with a neutral stamp for the last check.

## 0.16.2

### Added

- **Mission Control is never empty.** Every session that uses Outsourcerer shows up on its own and stays while it works, between lanes included. Finished lanes stay listed for a while instead of the whole project vanishing, and sessions that never used Outsourcerer stay off the page.
- **`outsourcerer hub report`.** An orchestrator can set its project's name, status, progress, next step and questions for you in one line, and they show on the card.
- **Also running.** Mission Control lists the other Claude sessions working right now, each named by its project and its own title, read only.
- **Proven on Windows and on newer Ubuntu.** CI now runs the background-job path under Windows Git Bash and the lock suites on uutils coreutils.

### Fixed

- **Renewals read like a calendar.** "Renews in 3 days · Thu 19 Nov", or "today" and "tomorrow" with a time, in your local time.
- **A clearer Mission Control.** Local times everywhere, no faded text, neutral plan labels, cards sized to their content, and a phone layout that stacks priorities and wraps long lane names.
- **The watcher keeps watching.** A lane that is waiting on its own test run counts as busy, a lane you stop yourself reads as stopped, and a crashed lane is always reported.
- **Background jobs keep the route you approved.** The lane and model you said yes to are bound at launch, engine defaults and prompts pass through intact, and delegate output is captured live on every platform.
- **OpenCode read-only runs on Windows.** The working folder carve-out uses the path form OpenCode sees on Windows.
- **Text reads the same everywhere.** Shipped Python reads and writes UTF-8 explicitly, so Windows code pages no longer break it.
- **No surprise browser windows.** Tests never start a real browser, and headless runs never ask for your keychain.
- **Steadier tests.** The macOS free-guard test no longer guesses which process is dead.

## 0.16.1

### Added

- **OpenCode lane.** `--provider opencode` runs tasks through the OpenCode CLI with OpenCode Go models. Every OpenCode model asks before it runs (`y/N` in a terminal, `--spend-ok` in scripts), read-only runs deny writes and the task tool, and a repository's own OpenCode settings never change billing or credentials. Thanks to Dani Kamanovsky (#56).
- **Mission Control is one command away.** `outsourcerer mc` (or `mission-control`, or `/outsourcerer:mission-control`) opens it, and the first background job of the day prints the command.

### Fixed

- **Mission Control shows your work clearly.** Projects carry real names from their repository and task, only sessions doing work right now appear, each card lists its live lanes with model and status, unknown progress shows no bar, and the page loads much faster.
- **Plan labels say what they mean.** Lanes billed per use read "pay per use", lanes whose plan login can't be confirmed read "plan not confirmed", and subscriptions carry no label.
- **Healthy Devin jobs keep running.** A short first reply that opens with a status word now counts as output, and a Devin job whose log stays active is handed to the stall and hard-timeout checks instead of being stopped at startup. A malformed `OSRC_NOINIT_SECS` falls back to the default. Thanks to Dani Kamanovsky (#57).
- **A yes covers what you were shown.** Consent for one lane and model no longer carries to a different pay-per-use lane on a fallback; a fallback moves on to a lane you have already covered.
- **Busy locks stay quiet.** Two jobs reaching for the same lock no longer print a stray error on Linux.

## 0.16.0

### Added

- **One watcher for everything you own.** `supervise` covers every job, session and remote lane in one background command and returns the moment one of them needs you: an approval prompt, a question, a finished turn, a stall, a failure. Each event comes with the exact command to run next. The stop guard now sees idle sessions with queued work, delegates that stopped to ask, and remote lanes, so a turn no longer ends with nothing left to wake it.
- **Remote lanes.** `lane add <id> --branch <remote-branch>` registers work that runs where Outsourcerer can't attach: Claude cloud sessions, Devin cloud, any CI or worker that pushes a branch. A READY push is picked up by the same watcher, and `--done-when check:"<cmd>"` runs your check on the READY commit before any review is spent.
- **A review queue with one reviewer.** `review reviewer <session>` names the reviewer, `review queue add` lines work up, `review next` sends the oldest item with a generated brief. READY work goes to review without you carrying the list in your head.
- **Sessions that know what is on screen.** `session state` reports approval, question, working, idle or composer with the evidence line. `session send` checks that the message landed and was submitted, and refuses to type into an open prompt. Claude Code's composer and status lines are no longer mistaken for a menu.
- **A built-in safe approver.** `session approve-policy safe` answers routine prompts once: read-only commands, edits inside the lane's worktree, and tests through a protected sealed runner after its OS sandbox passes a launch check. Other test and build commands, deletes outside the worktree, pushes, installs and credential access wait for you. Every decision is logged. Off by default.
- **Fewer prompts from the start.** `session start --perm safe` launches a delegate on its engine's own pre-allow level. For Claude that is read-only, test and build commands plus edits in the workspace; deletes and everything else still ask. Engines with no such level start as before and the banner says so.
- **A done contract per session.** `session start --done-when` takes `file:`, `branch:<b>@<marker>`, `check:"<cmd>"` or `pr:<owner/repo>#<n>`, so "done" is something the watcher can check instead of something a delegate says.
- **Used-up plans are skipped.** A lane whose plan meter reads 90% or more on a fresh reading is left out of `advise` and not launched into. `--force-lane` or an explicit `--provider` goes ahead anyway, and `OSRC_LANE_LIMIT_PCT` moves the line. A stale reading counts as unknown and never blocks.
- **Paid lanes always ask first.** Anything that bills per use (OpenRouter, TokenRouter, Gemini API, paid Devin models, any API-key login) or whose billing can't be proven needs your yes on that command: a `y/N` prompt in a terminal, `--spend-ok` in scripts. Billing is read from your real login, so an API-key Claude or Codex login is treated as paid.
- **Caps per lane.** `lane cap <lane> weekly<=40` keeps a lane under a share of its plan, `lane limits` shows billing and caps, and `lane summary` lists every signed-in harness with what is left.
- **Cloud sessions.** `cloud start <id> --repo <owner/name> --base <branch> --brief <file>` launches a hosted Claude, Devin or Codex session that keeps load off your machine. `cloud where` and `cloud ls` find them again. Metered ones need `--spend-ok` every time.
- **Mission Control.** `hub serve` opens a local page with every project you are running: progress, lanes, limits, and the decisions waiting on you, answerable from the page. Home shows the top-priority decisions first. **Mark done** moves a project to Shipped and **Move back** returns it to running, with a six-second Undo; a project you marked done stays done. A half-typed answer survives refreshes. The page makes no third-party requests and the API sits behind a local token. `hub export` prints the same data as JSON.
- **Cleanup you can trust.** `cleanup` lists what your sessions created with a SAFE or ASK verdict for each. `--apply` removes only the SAFE ones.
- **Claude multi-account lanes.** `accounts add work` registers a second Claude config directory with its own official login, and `accounts` shows each one's weekly and five-hour headroom. New Claude lanes start on the account with the most room under your caps, or the one you name with `--account`. Running lanes never move. Each account must be your own. Outsourcerer never stores, copies or relays login tokens; it only points Claude at a config directory. We have not confirmed how Anthropic's terms treat one person using several personal subscriptions, so check them for your case.
- **A lighter orchestrator.** Supervision refreshes project and limits snapshots itself every 10 minutes, so no extra timer is needed. `supervise --auto done,limits` sends verified READY work to the reviewer without waking you. `handover --check-context` prepares a handover when the orchestrator passes 150,000 input tokens (`OSRC_ORCH_CTX_MAX`). Reviewers rotate after two reviews or 35% context, re-reviews read only what changed plus the earlier findings, and `OSRC_LEAN_LAUNCH=1` starts Claude sessions with a strict MCP config while keeping `CLAUDE.md`.
- **Session handover.** `handover` writes a pickup brief and `adopt` moves everything a session owns to the new one, so a long-running orchestrator can be replaced without dropping a lane.
- **Lane messages and a team score.** `lane msg` and `lane inbox` let lanes leave each other notes. `team score` shows what each lane delivered.

### Changed

- **Paid failover is confirmed per command.** `OSRC_FAILOVER_CASH_OK=1` lets failover consider paid lanes, and each hop confirms with `--spend-ok` on that command. The stop message names the cash lanes it skipped and exactly what to add.
- **Antigravity (`agy`) is the Gemini text lane.** `OSRC_GEMINI_VEHICLE=gemini` explains the switch. `GEMINI_API_KEY` still serves the image lane.
- **Devin's default follows the live Free list.** The model is picked at run time from the models Devin currently marks Free. Plan-included models that are not Free count as paid and ask first.
- **`session effort <level>` sets effort for exactly the session you mean.** Typing `/effort` into a Claude pane is caught, since it would change every later session.

### Fixed

- **Long quiet Devin commands run to completion.** A test suite or build that writes no files keeps going until the stall window (30 minutes by default; `OSRC_DEVIN_NOWRITE_KILL` sets it). (#58)
- **Launch checks read processes reliably.** The reuse guard engages after the first real start-time reading. (#60)
- **INSOURCE blocks refresh on every `parity-*` run.** The template stays model-neutral and version-free, and symlinked or read-only `AGENTS.md` files are handled safely. (#62)
- **Locks keep exactly one owner everywhere.** Directory claims no longer trust the system `mkdir` to be atomic: Ubuntu 26.04's Rust `mkdir` could let two contenders win. Claims use Perl or Python, the native `/bin/mkdir` on macOS and BSD, or refuse with a clear message.
- **Stale-lock cleanup never removes a newer owner.** Recovery for the Devin, heartbeat, remote and done locks holds a guard until removal finishes.
- **API keys stay off the command line.** The local-model key now reaches `curl` through a private header file, like the other keys, so other processes cannot read it.
- **Clean paths on macOS.** A trailing `/` in `TMPDIR` no longer produces `//` paths.
- **Tests run in their own scratch home and tmux server**, with a guard that keeps your real ones untouched.

## 0.15.3

### Fixed

- **A gitignored `.env.local` no longer stops cloud jobs.** When the only credential files in your checkout are gitignored, `run`, `edit`, `bg` and `fanout` now run the delegate in a clean copy of your checkout (uncommitted work included, those files left out) instead of refusing. One notice shows where it ran and the command that brings the edits back. A tracked `.env` or a pasted secret still blocks. Off switch: `OSRC_CLOUD_AUTOISOLATE=0`. (#51)
- **Codex can write on Windows.** Isolated Codex runs now keep your `[windows] sandbox` setting, so edit jobs change files instead of ending with every write blocked. `doctor` warns when the setting is missing. (#52, #53)
- **No false NOT-ARMED alarm on Windows.** The shared supervision watcher is off on Windows by design, and every run used to warn that it was unsupervised. Each job is still watched by its own supervisor, so the warning is gone and `heartbeat status` explains the Windows setup. (#52)
- **Windows docs match reality.** `session start` isn't available on Windows; the docs and the no-tmux hint now say so and point to `run`, `edit` and `bg`.

## 0.15.2

### Fixed

- **New runs aren't called dead in their first seconds.** A status check that landed between a run starting and it recording its process marked the run interrupted, and supervision stopped watching it. Runs now get the same short launch grace there that they already had before starting. (#48)
- **Time limits only cost what the work takes.** Under load, about one bounded call in a hundred (lane health checks, login probes) waited out its whole time limit even when the command had already finished. Bash sometimes misses the signal that stops the timer, so the timer is now stopped directly as well.

## 0.15.1

### Added

- **Decisions can go ahead without you.** `task hold t4 --reason "Postgres or SQLite?" --default SQLite --until +2h` gives a held decision a fallback answer. If nobody answers by the deadline, `plan run` uses the default and keeps going, so a plan left running doesn't stall on a question that already had a sensible answer. Answering first always wins.
- **Retries that fit the failure.** A launch or network blip retries on the same model. A model or lane problem moves to the next model on the task's list. A run that timed out or wedged comes back asking for the smallest piece the worker can finish and verify, with the rest listed as open items. The same model or too-big failure twice in a row comes to you for a re-plan, instead of a third identical try.
- **Thin briefs never spend a worker.** A ship task you add with no spec, no check and nothing it builds on is held with the missing piece named before any worker starts, and no attempt is used. Flow stages follow their template.

## 0.15.0

### Added

- **Pi lane.** `--provider pi` hands work to the Pi coding agent with whatever it is signed in to (Claude, ChatGPT, Copilot and more through its `/login`, or API keys). `-m` passes straight through to Pi's catalog and `--effort` maps to its thinking level. `run` and `explore` are read-only by tool list, because Pi never asks before a tool runs. `session start --provider pi` opens Pi in tmux.
- **Grok Bot lane.** `--provider grokbot` sends a task to your Grok Bot through a routine's webhook. The bot works on its own cloud computer and pushes a branch to your repo; Outsourcerer waits for it and prints the bot's result. Nothing is merged for you. Setup: one webhook routine in Grok Bot and two lines in `~/.env`. Beta: built to the documented webhook, not yet run against a live bot.
- **Install on Cursor and Grok Bot.** The repo now ships a Cursor plugin manifest, so Cursor, and Grok Bot through its plugin marketplace, can install Outsourcerer. Not yet tried on a live bot.

## 0.14.2

### Added

- **Claude Code can't walk away from running work.** The plugin now ships a stop guard. If Claude tries to end its turn while a run it launched is still going and nothing will wake it when that run finishes, the turn stays open and Claude is told the exact `wait` commands to start. Runs already being waited on, finished runs and other sessions' runs never block it. It reminds at most twice for the same runs, and `OSRC_STOP_GUARD=0` turns it off. (#48, thanks @dlibis)

## 0.14.1

### Fixed

- **Background runs no longer die at launch.** A slow-lane `run` started from an agent moves to its own tmux window. The launch check read the running Outsourcerer script as an idle shell, so after 6 seconds it reported "did NOT stay up" and closed a healthy run. It now sees the run, and the heartbeat tracks it as alive. (#47, thanks @dlibis)
- **A run that finishes in seconds returns its answer.** If the work ends before supervision attaches, you get its output and exit code instead of a launch error. If the window never starts the run at all, it falls back to the headless path. (#47, thanks @dlibis)
- **Quiet models are not reaped as stuck.** Lanes that print nothing until the answer is ready (Cursor with a thinking model, for one) were stopped after the silence window. The watchdog now checks whether the delegate is still using the CPU before it calls a job stalled. `OSRC_CPU_LIVENESS=0` turns this off. (#48, thanks @dlibis)

### Added

- **Agents get woken when work finishes.** `wait` now takes a tmux session as well as a job id, and returns with the run's output when it ends. Every launch prints a **WAKE** line: start that `wait` as a background command and Claude Code or Codex takes a turn the moment the job is done. (#48, thanks @dlibis)

## 0.14.0

### Added

- **Software factory.** Plan multi-step work as a task graph on disk (`plan`, `task`, `plan run`). It survives the session, runs ready steps in parallel, and picks up where it left off after a crash.
- **Context travels between workers.** Every task gets a brief with its supplied spec, bounded results from direct dependencies, and decisions on those dependencies or its own task.
- **A recorded done contract.** Code tasks need real commits on a named branch, a passing check when configured, and a clean secret scan; research tasks need a report and skip shell checks. Checks are optional. Every verdict is saved as evidence.
- **A merge gate that protects local changes.** `land` merges one change at a time per repo and re-runs configured checks on the merged result. It can advance a clean target checkout. `--pr` or task `--deliver pr` requests a pull request; `--deliver branch` records verified branch delivery without merging.
- **Ready-made flows and held decisions.** `council-build`, `spec-build` and `best-of-n` set up a whole plan in one line, and choices that belong to you wait as held steps.
- **Persistent model exclusions.** `exclude add <model-or-family>` filters matching visible choices in routing, advice, failover, second opinions, loops and plans. Unobservable engine defaults and automatic image-backend selection are outside this guarantee. Fixes #45.

### Fixed

- **Required worktrees fail closed.** A crew or plan worker that cannot get its own git worktree now stops instead of running in your checkout. Worktrees isolate files, not permissions: an unsandboxed worker retains your user's rights. Use sandboxed verbs and lanes for untrusted work.
- **Worker worktrees stay out of your `git status`.** The `.outsourcerer/` folder is added to the repo's local exclude list.
- **"NOT-ARMED" says why.** When the supervision watcher fails to start, the message now carries the real reason.

## 0.13.6

### Fixed

- **Devin dispatches no longer queue behind each other for nothing.** Every Devin dispatch took the skills-home grant lock for its whole run, even with no `--with` grant, so one long Devin job blocked every other Devin dispatch on the machine and a Devin fanout ran one job at a time. Waiting jobs sat silent after the disclosure banner until the watchdog killed them as `no-init`. The lock is now shared by grant set: dispatches with the same set (including every ungranted run) run side by side, and different sets still never share the skills home. (#43, thanks @danikdanik)
- **A job waiting on the grant lock says so.** It prints which pid holds the lock, and the background watchdog does not count the queue time against the no-init, no-write or stall clocks. The hard timeout still counts from launch. (#43, thanks @danikdanik)
- **A waiting grant set is not starved.** Once a dispatch is queued for a different set, new same-set dispatches queue behind it instead of joining ahead of it. (#43, thanks @danikdanik)
- **`classify` no longer reports a killed job as having a deliverable** because of the shell's own lines in its log ("Terminated: 15", other job-control notices, engine diagnostics, the lock wait line). A job killed as `no-init` never counts as having one. (#43, thanks @danikdanik)
- **Lock and state-lock checks no longer print "No such file or directory" into job logs** when another dispatch releases a lock at the same moment.

### Upgrade note

- **Do not mix pre- and post-0.13.6 dispatches against the same Devin skills home.** Finish or cancel Devin jobs started by an older Outsourcerer before dispatching with this one. In the rare case that a 0.13.6 dispatch is killed hard while others share its lock, an older dispatch can take the lock over underneath them.

## 0.13.5

### Fixed

- **A finished background job keeps its own exit code.** The blind-turn guard no longer runs inside a job's child process, so a delegate that finished cleanly is not recorded as failed with exit 7 because something else in the fleet needed attention. (#37, thanks @danikdanik)
- **The guard no longer reports your own session as a stuck delegate.** The calling Claude Code session is recognized and skipped; other sessions are still reported. (#36, thanks @danikdanik)
- **Devin's newer "rejected a tool call that requires confirmation" exit is named for what it is.** The job ends `permission-blocked` instead of `done?`, and a job that has already ended this way is shown as stopped, not as a live prompt waiting for an answer. (#37, thanks @danikdanik)
- **Devin `edit` runs are told up front that confirmation-needing commands end the run,** so the delegate makes its edits first and hands the verification commands back. `OSRC_DEVIN_EDIT_NOTE=0` turns the note off. (#38, thanks @danikdanik)
- **A lane-down mark keeps the provider's own wording.** `posture status` shows the refusal line that took the lane down (`<lane>.down-evidence`), sanitized and redacted, and a later mark with the provider's stated reset replaces an earlier estimate. (#40, thanks @danikdanik)
- **Bounded commands return as soon as they finish.** A captured or piped call through the built-in timeout used to wait out its full bound even when the command returned instantly, which slowed catalog and login checks on every run.
- **Interactive sessions for Droid, Cursor, Hermes and Cline launch reliably when the CLI's help text is long,** and fleet naming keeps long replies instead of discarding them.
- **Process identity checks agree across system locales,** so a live job is not mistaken for a dead one on a machine with non-English date formatting.

### Tests

- **The conformance gate bounds every suite** (`OSRC_SUITE_TIMEOUT`, default 600s; `0` disables), so a suite that never exits fails loudly with its output instead of parking the run. The race-round barrier that could spin forever is bounded too. (#39, thanks @danikdanik)
- Removed two classes of intermittent failure from the suites (early-closing pipes under `pipefail`, and a wall-clock window that assumed a fixed run time), and made the supervisor wedge tests deterministic under load.

## 0.13.4

### Added

- **`--with skills=x` now transfers each granted skill's whole directory across every delegate lane** (SKILL.md plus `references/`, `scripts/`, `assets/`), staged per dispatch with a manifest, so a granted capability actually arrives at the delegate or the dispatch refuses — no more silent "ran without the skill it was told to use." Repeated `--with mcp=` specs combine instead of last-one-wins, and `--with skills=all` grants every resolvable skill.

### Fixed

- **Every grant spec in a combined `--with` is now validated, not just the last one.** A malformed or empty non-final spec (e.g. `--with "skills=recall, mcp=whatsapp"`) used to slip through and silently drop the empty member — honoring a different grant than the one written. It now fails loudly at validation, closing the gap this feature exists to prevent.

## 0.13.3

### Fixed

- **The free-model list is now catalog-driven, so it can't drift behind Devin again.** Which models are free was a hardcoded list — that is exactly why `swe-2` was silently unrecognized until 0.13.2. Now any model Devin's own live catalog marks `cost_tier="Free"` is recognized as free with no code change, and the shared-quota escape probe targets a real Free model discovered from the catalog. The hardcoded set remains only as an offline fallback (no network / `OSRC_FREE_CATALOG_CHECK=0`). Cost-safe: a model family with any paid variant is never treated as free.

## 0.13.2

### Fixed

- **A daily-capped GLM no longer strands free work — the plan-quota probe now checks `swe-2`.** When Devin's shared daily plan bucket (glm/swe-1.7/kimi) is spent, the "one refusal does not prove every plan-included model is spent" probe was checking `swe-1-7`, which shares that same bucket — so it just re-confirmed exhaustion and marked the lane down. It now probes **`swe-2`**, a *separate* Free tier (Devin catalog `cost_tier=Free`; verified live: `swe-2` answered while `glm-5-2` was daily-capped). So free work keeps running on the lane via the model that actually still answers. Override with `OSRC_DEVIN_PROBE_MODEL_ALT`.
- **`swe-2` is now recognized as a free/plan-included model.** It was absent from `_devin_is_free_model`, so a `swe-2` dispatch — the escape when the shared bucket is spent — was treated as a paid model (wrong cost disclosure, no free-tier mis-gate protection).
- **A tmux-less host no longer refuses to run (issue #35).** A non-interactive slow-lane auto-detach used to hard-fail when `tmux` was absent (CI, sandboxes, agent runners). It now falls back to the supervised headless bg path and recommends installing tmux for steerable sessions. Restore the strict behavior with `OSRC_REQUIRE_TMUX=1`.

## 0.13.0

When the harness a job is running on hits **its own plan limit** mid-job, Outsourcerer now verifies
it, moves the work to another harness you have, and tells you in plain language. 0.12.3 could only
recognize Devin's limit, and it did so too bluntly.

### Fixed

- **The 0.12.3 over-block.** A Devin daily/weekly-quota refusal took the whole `dv` lane down and
  told you not to retry any free model, assuming every plan-included model shared the spent bucket.
  Now it is **probe-then-decide**: one bounded request to a *sibling* free model runs before anything
  is marked down. Refused too → confirmed, lane down until Devin's stated reset. Still answers → the
  lane stays up and you are told which free model to keep using. No answer → only the short
  self-healing transport window, never a day-long block on a guess.

### Added

- **Per-harness plan-limit detection.** One dispatcher routes a failed run's output to a matcher for
  its lane, each grounded in that CLI's real refusal wording: Codex ("You've hit your usage limit.
  Try again in …"), Claude Code ("Claude usage limit reached. Your limit will reset at …", including
  the headless `is_error` result that exits 0), Cursor, Warp/Oz, Droid (Factory), Cline, and Devin.
  Matchers are context-anchored, so context-window errors, transient per-minute 429s, and ordinary
  output containing "limit" never read as a plan refusal. The lane's own stated reset ("try again in
  9h 41m", "will reset at 3pm", "resets 4pm") sets the down window; unparseable resets stay empty
  rather than guessed. Codex and Claude Code confirm from their own live meters. `brief`/`status`
  show a per-lane meter and any live lane-down notice for every plan lane.
- **Cross-harness failover with a human notice.** A confirmed (or plausibly) spent harness hands the
  job to a harness you actually have and that is ready right now: the **same model** elsewhere when
  one serves it, else the **nearest-tier equivalent** from the tier table. Every hop prints
  `>>> [failover] <source> <reason>. You have <target> — moving this to <model> there and continuing.`
  When nothing is ready it stops honestly: `>>> [failover] every lane you have is at its limit or
  absent; nothing to fail over to. Waiting for <soonest reset> or add a lane.` Bounded by
  `OSRC_FAILOVER_MAX` hops per job (default 2).
- Four new test suites (`test_devin_plan_quota_probe`, `test_lane_plan_limit`, `test_failover_pick`,
  plus the extended `test_devin_plan_quota`).

### Safety

- **Mutating jobs are re-dispatched fresh, never byte-resumed.** A read-only job simply hops. An
  `edit`/`yolo`/`research` job is re-dispatched on the new harness with a handoff note to continue
  from the *current* repo state (inspect the tree, keep what is done, finish the rest); nothing from
  the interrupted turn is replayed. This is the only automatic retry a mutating verb ever gets.
- **Cash lanes need consent.** OpenRouter, TokenRouter, and Claudex are failover candidates only with
  `OSRC_FAILOVER_CASH_OK=1`; otherwise the stop line names them and the switch. A pinned `-m` moves
  only to the same model; a different-model pick is refused unless `OSRC_FALLBACK_PINNED=1`.

## 0.12.3

On a long Devin Pro session the **shared daily plan quota** can be exhausted, which blocks every
plan-included model (glm/swe/kimi) at once. Outsourcerer modeled only the paid ACU pool, so it read
that exhaustion as a "mis-gate, not a real limit" and pointed you back at the same dead lane.

### Fixed

- **Devin's plan-included daily/weekly quota is now modeled as a real, shared, exhaustible bucket**,
  distinct from the paid ACU pool. On a genuine daily/weekly exhaustion, Outsourcerer marks the whole
  `dv` lane down until Devin's own stated reset and steers **off** Devin (OpenRouter via `--provider
  cc`, or a native lane), instead of the old dead-end "retry on glm/swe" advice. The reset time is
  parsed from Devin's "resets in 11h26m" / "resets at 09:00 UTC" wording, never guessed.
- **The dead `devin usage` call is guarded.** The current Devin CLI has no `usage` subcommand; every
  hint now points at the dashboard (`app.devin.ai/settings/usage`) instead of a command that errors.
- **`advise` no longer recommends a pure-reasoning model for edit-run-verify work.** Such tasks now
  classify as agentic, and Kimi K3's near-frontier scoring bump is reasoning-shaped only, so it stops
  floating to #1 on edit/agentic jobs (a hard pure-reasoning task still picks it).

### Added

- **Zero-write watchdog.** A live-but-writeless delegated run (a model burning its budget on reasoning
  without touching a file) is now surfaced as `no-progress-writes` past `OSRC_NOPROGRESS_SECS` (default
  600), for mutating verbs only; read-only and text-only lanes are exempt. Surface-only unless
  `OSRC_NOPROGRESS_KILL_SECS` is set. Catches the reasoning-budget burn that motivated this release.
- **Per-session Devin-plan dispatch meter.** Warns past `OSRC_DEVIN_PLAN_JOBS_WARN` (default 8) that
  glm/swe/kimi/deepseek share one daily bucket, so heavy stacking is visible before it runs out.
- **glm-5.3 family incl. `glm-5.3-flash-high`** in the model table, bench map, and Devin resolver;
  `advise` prefers the cheaper capable variant within a family (flash-high over -high) unless
  `--effort max`. `OSRC_ADVISE_VARIANT_PREF=0` disables the preference.
- Three new test suites (`test_devin_plan_quota`, `test_nowrite_watchdog`, `test_advise_task_shape`).

### Scope

- The plan-limit detection and lane-down-until-reset are **Devin-specific** in this release. The
  general "any subscription harness (Warp, Droid, Cursor, Cline, native) hits its own plan limit and
  fails the work over to another harness you have" mechanism is future work. Proactive conservation
  (Claude / ChatGPT windows) and read-only transport-fallback already exist and are unchanged; the
  zero-write watchdog and the `advise` routing changes are lane-agnostic.

## 0.11.1

### Fixed

- **Conformance no longer fails on Linux CI for `test_gemini_lane` and `test_watcher` (false failures).** Several source-inspection assertions ran `awk '/start/,/end/' "$SRC" | grep -q PATTERN` under `set -o pipefail`. `grep -q` exits on the first match and closes the pipe, so `awk` takes a `SIGPIPE` (exit 141); `pipefail` then promotes that to a pipeline failure — but only where the writer is still running when `grep` closes, which is Linux's process timing, not macOS's. The assertions therefore reported the pattern "not found" (e.g. "agy invoked without --model", "background launch does not auto-arm heartbeat") on ubuntu while passing on macOS. Fixed by removing the pipe: the `awk` output is captured and fed to `grep -qF` via a here-string, so `grep`'s own exit status is the verdict and no `SIGPIPE` can taint it. Verified green in a real ubuntu container and on macOS.

### Changed

- **Version sync.** `OSRC_VERSION` in the script had lagged at `0.10.5` while `plugin.json` was `0.11.0`; both now read `0.11.1`, so `doctor`'s drift check is clean. A new `test_version_parity.sh` (adapted from a contribution by @danikdanik) asserts the two copies match, so this can't silently drift again.
- **README.** The "bring your own orchestrator" section now names the verification + lifecycle layer (classified job ends, bounded verify→retry) instead of reading as pure routing, and the fleet-supervision line documents the heartbeat wake (`OSRC_HEARTBEAT_WAKE`) and the arm-liveness gate.

## 0.11.0

### Hardened (supervision liveness)

- **A session can no longer claim supervision is "armed" over a dead or mismatched watcher.** An arm-verify gate now binds every `armed` claim to a live beacon by pid + process-start time + beacon argv identity + a per-arm token; it re-arms once and otherwise renders a loud `NOT-ARMED` rather than a false green. Arming happens automatically on `bg`/`fanout`/`session`, and the real `heartbeat start` command and `fleet supervise` route through the same gate.
- **Unreaped zombie leaders no longer wedge the fleet.** A leader in `ps` state `Z` is rejected and evicted, so supervision recovers instead of hanging behind a defunct process.
- **The `NOT-ARMED` state is now durable and self-clearing.** A per-job marker is written when arming fails, re-evaluated on each render, and cleared only by a later successful arm (with winpty parity on Windows).
- **Stale-session detection survives an acknowledgement.** The stale-session alarm re-fires after an ack on an otherwise quiescent fleet; the wake-queue and ack reads now happen under the state lock (no lost wakes), and an ownerless mkdir-election directory is stale-broken.

### Fixed

- **`session start` no longer dies with a bogus "model token is empty" for override-less lanes.** Interactive CLIs that carry no model override (droid/cursor/warp/hermes/cline) start cleanly; the `codex-session` model is optional too.
- **Devin interactive sessions no longer silently drop `--effort`.** When effort is requested but the TUI would ignore it, the lane now warns loudly instead of running the default in silence — effort is never dropped without a word.
- **The long-standing "CI red on 6 suites" is fixed.** The conformance runner now gives each unit suite a fresh `OSRC_HOME`, so one suite's jobs/sessions/locks/registry state can no longer perturb later tmux/session-heavy suites; six suites that passed standalone but failed in aggregate now pass together. `test_tier_churn` is registered so the never-run-suite guard passes, and a fake-CLI arg was renamed (`no-flag` → `noflag`) to clear a subshell-counter lint false positive (behavior unchanged).

### Changed (churn-proof routing)

- **Model tiering no longer needs a table edit for every new family.** `tier_from_name` lets a size suffix outrank the family and uses version-agnostic globs, so a newly released family tiers correctly on its own; an effort floor is applied for models that reject `none`/`minimal`, and the frontier scaffold gained a finish clause.
- **Conserve mode and lane scoring bind to the more-spent of the 5h and weekly plan windows**, so routing protects whichever limit is closer to the edge.

### Tests

- 6 new heartbeat/liveness suites (arm-liveness, autoarm, ownership, rearm-command, stale-alarm, tier-churn) — 68 new assertions. No new conformance regressions.

## 0.10.6

### Fixed

- **The keyless Gemini lane no longer dies when `agy` rejects `--effort` for a model.** A resolved flash id (e.g. a concrete `gemini-3.5-flash`) is treated as effort-less by some `agy` builds, which hard-reject the `--effort` pair with "not supported for model …". The old code lumped that in with "invalid model selection", cleared the healthy catalog, and gave up — so a default `run` on the Gemini lane failed outright. The lane now retries once with the effort flag dropped (the model runs at its own default), and the effort error is no longer misclassified as an invalid-model error. The retry match is anchored to require `--effort` on the same stderr line as "not supported for model" (a bare capability warning mid-run must not re-execute an already-started task and double its edits in a mutating tier). Regression test drives the real delegate through a stub `agy`, including a negative case for the bare-warning path.
- **The heartbeat beacon no longer beats forever for a flatlined job (the immortal-beacon bug).** `_heartbeat_active_work` read each job's `status` file raw, so a delegate killed after `running` was written (kill -9, crash, machine sleep) left that word on disk and counted as perpetual active work. The check now routes the status through `_reconcile_status` (read-only on this hot path), which re-derives the real state from pid + process-start liveness, consistent with every other reader. A dead job stops holding the beacon open; a live job still counts. Regression test added.
- **A route preflight no longer wedges every future `bg`/`fanout` launch once delegates are parked.** `bg`/`fanout` validate a dispatch by re-entering the script with `OSRC_PREFLIGHT=1`, but that dry check ran `main()` to the end, where the blind-turn guard fires for a delegating command whenever any delegate needs attention — returning 7. So a passing preflight came back as 7 the moment parked work existed, and the launcher fail-closed with "route preflight returned non-zero", refusing the very work that would clear the backlog. The preflight is now exempt from the blind-turn guard and returns its own dispatch result untouched; the guard still fires on a real turn end. Regression test added.
- **A crashed lock holder no longer wedges every state write on hosts without `flock` (the default on stock macOS).** The mkdir-based state lock left its `.lock` directory behind on a crash, and from then on every registry/obligation/wake-queue/fleet-name write failed closed with "state lock unavailable". The lock now records the holder's identity (pid + process-start marker) on claim, and a later waiter breaks it only when that owner is provably dead — never a live owner, an unwritten owner, or an unprovable `ps`. The break is an atomic rename, so two waiters can never delete each other's freshly acquired lock. Regression test covers break, safety, and end-to-end recovery.

### Hardened (multi-agent adversarial review)

- **`OSRC_PREFLIGHT` can no longer be defeated by an inherited environment variable (security).** The var gates a dispatch-suppressing early return that fires before the cloud/secret gate; read as `${OSRC_PREFLIGHT:-0}` and never reset, an inherited `OSRC_PREFLIGHT=1` (dotfiles, direnv, CI, a wrapper) silently turned every real run into a fake-success no-op that skipped the credential hard-block and returned 0 having done nothing — the same class already closed for `OSRC_CLOUD_ACKED`. `main()` now drops any inherited value and honors only a private `--osrc-preflight-internal` argv sentinel that the bg/fanout re-exec passes (argv does not leak through the environment). Regression test added.
- **The no-flock state lock is hardened against three concurrency defects.** (1) The stale-lock breaker re-reads the owner record immediately before its `mv`, so it can never rename away a lock that a third process legitimately re-claimed in the window after the death proof — a race that could leave two "owners" writing the shared JSONL concurrently. (2) The owner record is published atomically (temp + rename) so a concurrent waiter never reads a half-written line. (3) An ownerless lock (a holder killed in the gap between the mkdir claim and publishing its owner) is reclaimed once it has sat past a grace window (`OSRC_STATE_LOCK_STALE_SECS`, default 30s), closing a narrower re-wedge the first fix left open; a fresh, not-yet-published lock is younger than the grace and is never stolen. Regression tests cover all three.
- **`_reconcile_status` and `cmd_gc` no longer clobber a job's fresh terminal status with `interrupted` (lost update).** Both sampled the status once and wrote much later, so a job whose supervisor wrote `done` in the same instant got misreported as failed. Reconcile re-reads immediately before flipping and honors a terminal verdict; `cmd_gc`'s auto-reap now routes through the shared reconciler (which also checks the supervisor pid, not just the delegate) instead of its own delegate-only check.
- **The Gemini lane keeps its catalog-clear fallback for a genuine `not supported for model` error.** Anchoring the effort-retry to the `--effort` line had also dropped the bare phrase from the invalid-model branch, so a non-effort `X not supported for model` fell through unhandled; it is restored as the fallback while the anchored `--effort` line still takes the retry path first.

## 0.10.5

### Fixed

- **`tab` no longer crashes on an empty-but-existing ledger (#21 follow-up, reported by @asafbendor).** `grep -c` prints `0` and also exits 1 when nothing matches, so the `|| echo 0` after it produced two lines and the arithmetic that followed died with `0\n0: arithmetic syntax error`. A ledger can sit at zero length for a while (a broken `jq` shim makes `record_ledger` return early), and from then on every `tab` failed instead of printing the empty-Tab message. Both counters take the first line and default to 0, a zero-row ledger prints the empty-Tab message, and the same trap in the code-fence counter is closed too. Regression test added.

## 0.10.4

### Fixed

- **Live model catalogs now work on Linux.** The catalog cache freshness check tried BSD `stat -f %m` first; on GNU/Linux that call does not fail, it prints the mount point, which read as a non-numeric mtime and made every cached catalog look stale. So on Linux the cache was never used: the Devin and Warp catalog gate re-probed on every call, the new Gemini resolver fell back to its last-known id, and three test suites (`test_catalog_validation`, `test_advise_dynamic_pool`, `test_gemini_catalog`) were red on the Ubuntu runner. GNU `stat -c %Y` is tried first now. Verified in an Ubuntu 24.04 container and on macOS.

## 0.10.3

### Fixed

- **The keyless Gemini lane no longer dies when Google retires a model id (#21, reported by @asafbendor).** `gemini-flash` resolved through a static table to `gemini-3.5-flash`; Antigravity retired that id, every Google delegation failed with "not recognized as a known model", `doctor` reported a healthy lane as UNCLEAR, and the documented `OSRC_AGY_FLASH_DEFAULT` override never applied because the table had already produced a dated id. By the time this fix was written the live catalog was at 3.8, one release past the id the report suggested pinning. So the family aliases (`gemini-flash`, `gemini-pro`, `gemini-flash-lite`) are now symbolic, and each vehicle picks the newest family member it actually serves at dispatch time: `agy` reads `agy models`, gemini-cli reads the Gemini API model list, both cached for `OSRC_CATALOG_TTL` seconds. An explicit dated id is sent untouched while the catalog serves it; once retired it moves to the newest member of its family and says so, naming the retired id and every pin mechanism. A model `agy` still refuses drops the cached catalog so the next run re-reads it. Both liveness probes and `doctor` go through the same resolver. A regression test drives the resolver against a stub `agy` and greps the source so no dated Gemini id can reach a dispatch or probe again.
- **`~/.outsourcerer/models.local` overrides the built-in model table.** Same `alias|id|lane|tier` rows, `#` comments allowed; its rows win on every lane and survive plugin updates, so a retired or renamed id anywhere is a one-line user fix instead of a patch to the installed script. Rows are charset-checked: the file can add table rows, never shell.
- **Benchmark lookups for the Gemini family aliases follow the release train.** `advise` mapped `gemini-flash` to a fixed OpenRouter slug; it now takes the newest `google/gemini-*-<family>` slug in the cached catalog.

### Changed

- **Install instructions point at each vendor's official guide** instead of a `curl … | sh` style one-liner (Devin, Antigravity, Factory Droid, Cursor), in the reference docs and in every error and `doctor` message. Nothing in the shipped plugin now tells you to pipe a remote script into a shell.
- **Public copy describes the product, not one lane.** The skill card, README, and plugin manifest now say what Outsourcerer is (a cross-harness orchestrator that routes to the best-value capable lane and carries your setup with the job) rather than leading with the GLM default. Every trigger phrase is kept.

## 0.10.2

A correctness release built from five community pull requests by @danikdanik and an adversarial multi-agent review of them (11 reviewers, 3 independent fuzz runs, every finding reproduced before it was fixed). Three PRs merged as-is, one merged in part, one was returned with findings; the review also surfaced two 0.10.1 bugs that were worse than anything in the PRs, both fixed here with regression tests.

### Fixed

- **A pane can no longer be wedged by a single `session send` (macOS).** The endpoint mutation lock shared one descriptor and one state variable with the general state lock, so the obligation record `send` writes inside its critical section released the outer lock behind its back. On hosts without `flock` (stock macOS) the lock directory leaked forever and every later send, interrupt, exit, or model switch on that pane stalled five seconds and failed; on Linux the lock was silently dropped before the keystrokes went out. The mutation lock now has its own descriptor and state, and a directory older than two minutes is reclaimed on the next attempt, so an install already wedged by 0.10.1 recovers on its own.
- **`--with` refuses what it cannot honor.** A spec that was not `skills=…` or `mcp=…` (a bare file path, say) used to be stored and then dropped in silence: the delegate ran without the context you briefed and nothing said so. It is now a hard error at parse time naming the bad token. This is a breaking change for anyone passing `--with /path/to/file`; that form never reached the delegate. (Contributed in #16.) On top of that, the validator and every consumer of `--with` split the spec without pathname expansion, so a file in the current directory named `skills=x` can no longer turn `--with '*'` into a valid-looking spec, and a whitespace-only `--with` is rejected instead of crashing the secret scan.
- **The pure-shell UTF-8 fallback (Alpine/musl) now rejects what strict CLIs reject.** Overlong encodings, UTF-16 surrogate halves, and code points past U+10FFFF passed the shell validator and reached the devin CLI, which crashed on them. The validator and the lossy decoder now apply the same second-byte bounds, the decoder drops those sequences instead of re-emitting them, a newline inside a prompt survives the lossy path (it used to collapse multi-line prompts onto one line), the helpers no longer clobber a caller's file descriptor 3, and the decoder is about thirty times faster on typical prompts. (Contributed in #17.) The decoder also no longer grows quadratically with prompt size: a 500KB corrupted prompt used to stall the fallback path for about forty minutes and now takes under a minute. The guard's callers also keep a prompt's trailing newline, and the shell path is only selected when `od`, `tr` and `grep` are all present, since a missing tool made the validator pass everything.
- **A `*` family entry in `OSRC_MODEL_DENYLIST` denies from any directory.** The list was split with pathname expansion on, so a file in the current directory matching `gemini-3.5-*` rewrote the pattern to that filename and the model you meant to block ran. (Contributed in #20.) The same fix applies to `--route` patterns, which are documented globs and had the same hole.
- **The heartbeat beacon no longer inherits the election lock.** A backgrounded beacon carried a duplicate of the parent's lock descriptor for its whole life; if the parent died between spawn and release, the election stayed locked for as long as the beacon lived and supervision could never re-arm. All three lock descriptors are closed in the child. (Contributed in #18; the same PR's change to accept an unreadable beacon identity as "armed" was not taken, because the identity helper returns that code precisely when the beacon has died, and the 0.10.1 fail-closed test pins the correct behaviour.)
- **`session effort` no longer rewinds the model generation to 1.** The effort record was written without the session's generation, so a generation-3 session got a record stamped 1, which is the key the model-pin lock and its restore obligation use. Non-start records now carry the session's real generation.
- **A relaunch keeps your work when only supervision fails to arm.** `session control relaunch` and `session effort` respawn the pane and then finalize it like a fresh launch; a heartbeat arm failure used to kill the tmux session and everything in it. The pane is now kept, the command still fails, and the message says the pane is live and unsupervised with the command that arms it. A registry write failure still tears down, because a live pane whose registry names the old process is the reap-over-live hazard 0.10.1 closed.

### Housekeeping

- New regression suites: endpoint mutation lock reentrancy and stale recovery, relaunch teardown contract and generation carry-forward, no-glob splitting for `--with` and `--route`; plus new cases for the UTF-8 shell path, the denylist in a colliding directory, and a heartbeat owner whose identity is readable but different (pid reuse). A test harness that extracts `parse_model` by name now also extracts the `--with` validator it calls, so it can no longer report green with the guard undefined.
- Documentation no longer describes `--with` as taking a file.

## 0.10.1

A supervision-hardening release: every path that could report a delegate as launched, steered, or watched while it was actually stalled, unsupervised, or on the wrong model is now closed. Found and fixed through an adversarial multi-agent review of the 0.10.0 supervision code, with a regression test for each finding.

### Fixed

- **A missing terminal no longer means nobody is watching.** Inside an agent harness there is no TTY, so slow-lane delegations were auto-detached to a headless background job even though a supervisor was present. They now run as steerable interactive sessions, and a lane that cannot honor an explicit model choice refuses loudly instead of silently running its default.
- **The droid interactive lane no longer bills the wrong model.** Interactive `droid` ignores `--model` (it exists only under `droid exec`) and reads `-r` as `--resume`, not reasoning effort — so a pinned model fell through to droid's default and an effort flag silently resumed a phantom session. Both are now refused with a clear reason, pointing at the exec path where the flags work.
- **`session send` proves delivery.** A prompt that was typed but never submitted, or a pane that could not be read back, is no longer reported as sent; capture failure and unrelated pane redraws can no longer forge a submission. Lifecycle control (`interrupt`/`exit`/`relaunch`) is now a separate plane from message text, and interactive approval menus — including the numbered Codex style — are detected and answered by option label.
- **The heartbeat keeps beating for interactive work and can't be wedged.** An interactive-only fleet now keeps the beacon alive; a leader record left by a dead process, including a malformed one, is recovered instead of blocking every future beacon; and heartbeat housekeeping failures surface instead of being swallowed.
- **The session registry records ends and never reaps a live session.** Every teardown path writes an end event, a dead session is dropped from supervision by process-liveness (not guesswork), non-start events keep the engine identity, and the dead-session reaper re-checks generation under lock so it can never end a session that was just relaunched. Engine liveness is tracked rather than the shell it runs in, and `session control exit` writes a terminal end.
- **A turn can't end blind.** A guard refuses to end while live delegated work is waiting on you, and distinguishes a delegate that is blocked-awaiting-input from one that is merely quiet — using only fresh fleet state, never an arbitrarily stale snapshot.
- **Codex file reads no longer fail closed.** When the code-mode host binary is present, it is enabled explicitly so a stale local setting can't make every shell and file tool fail.

### Housekeeping

- Version reporting aligned to 0.10.1. Conformance suite expanded to cover each of the above.

## 0.10.0

Five community contributions add new ways to route work, more precise model selection, and more resilient long-running jobs. Thank you to everyone who contributed.

### New

- **TokenRouter lane (`--provider tokenrouter`).** Connect any OpenAI-compatible gateway with a single key (`TOKENROUTER_API_KEY` in `~/.env`) and run any model from its live catalog: `--provider tokenrouter -m <model>`. `-m` is required and passes through verbatim to the gateway's own roster (no hardcoded default). Responses stream, so the lane works under `bg` and `fanout`, and it flows through the same cloud-consent and secret-scan checks as every other cloud lane. Thanks @danikdanik. (#11)
- **`OSRC_MODEL_DENYLIST` keeps specific models out of both recommendation and dispatch.** A comma- or space-separated list of exact model ids or `*` family patterns, enforced in `advise` (never recommended) and at dispatch (an explicit `-m` cannot bypass it). Matched on the resolved model id, so an excluded model stays excluded no matter which alias points at it. Thanks @lufzle. (#13)

### Improved

- **The Antigravity (Gemini) lane honors your exact model choice.** An explicit `-m gemini-3.7-flash` (or any current catalog id) now runs as-is instead of being narrowed to a default, and an id that already names its effort is sent in the form the CLI expects. Family defaults stay configurable via `OSRC_AGY_FLASH_DEFAULT` / `OSRC_AGY_PRO_DEFAULT`. Thanks @lufzle. (#12)
- **Prompts with malformed characters no longer interrupt a delegation.** A prompt truncated mid-character is cleaned at the dispatch boundary with a clear notice so the run continues, with a portable fallback for systems without `iconv`. Thanks @danikdanik. (#14)
- **Long-running jobs shut down cleanly.** Each delegate now runs in its own process group and is torn down as a unit on stop, so a stray child that outlives its parent is reliably cleaned up, with safeguards against signalling an unrelated process. Thanks @danikdanik. (#15)

### Housekeeping

- Internal version reporting is aligned with the release version.

## 0.9.3

Hardening pass from a multi-angle adversarial audit. Seven fixes.

- **A user cancel is no longer misreported as a provider failure.** When `cancel` killed a job, the supervisor could overwrite the `canceled` status with a post-mortem `failed`/`done?`; the authoritative `canceled` state is now preserved in the outcome ledger.
- **A garbage-collected fanout member can no longer hang `fanout wait` forever.** A member whose job directory was removed is now counted as `interrupted` (terminal), not `running`.
- **The local ("nothing leaves your machine") lane enforces its loopback guarantee on every path.** A prefixed model with `OSRC_LOCAL_URL`, and `OSRC_LOCAL_ANTHROPIC_URL`, are now checked against the loopback guard, not just the auto-detect path. Override with `OSRC_LOCAL_ALLOW_REMOTE=1`.
- **Image generation refuses SSRF-shaped URLs.** A model-returned image URL pointing at a loopback / private / link-local literal IP (e.g. a metadata endpoint) is rejected before fetch; real CDN hostnames are unaffected.
- **A skill name can no longer traverse directories.** `_resolve_skill_file` rejects any name containing a slash or path metacharacter, so a crafted name can't pull an arbitrary `SKILL.md` into a delegate prompt.
- **A symlinked statusline stash is refused before its command is run.** The stashed command is handed to `sh -c` on every render, so a planted symlink can no longer become persistent code execution.
- **Permission-denial detection is order-independent.** A real denial whose stream-json puts the message before the `is_error` flag is now counted, so a genuinely walled-off job aborts cleanly instead of spiraling.

## 0.9.2

- **Hardening (protected paths): the config-dir guard now resolves symlinks.** A working directory that is a symlink into `~/.claude` / `~/.codex` / `~/.config` used to slip past the guard because only the logical `$PWD` was matched; the resolved path is now checked too, so a headless `acceptEdits` run can't reach a harness-protected dir through a symlink.
- **Fix (session claims): a crashed controller no longer blocks a session forever.** A controller that died without releasing left a claim directory that made every future claim to that session id fail. A stale claim is now evicted, but only when its recorded PID is provably gone, so a live controller's claim is never stolen.

## 0.9.1

- **Fix (parallel sessions): two Claude Code sessions in the same directory no longer collide on one interactive session.** The tmux session name is now scoped by the owning Claude Code session, so `session read`/`send`/`stop` from one session can never drive another session's agent. Set `OUTSOURCERER_TMUX` to deliberately share or isolate a session by hand.
- **Fix (session start): a lost start race is caught, not injected.** When two `session start` calls raced for the same name, the loser's `tmux new-session` failed silently and its launch command was typed into the winner's pane. `session start` now checks that exit code and returns cleanly on a lost race.
- **Fix (interactivity): a run you watch through a pipe stays in the foreground.** Auto-detach now treats an interactive stdin as watching too, not just stdout, so `outsourcerer run … | tee log` no longer detaches to the background and strands your pipe.
- **Fix (permissions): a trusted read lane can shell out without a false "no permission".** Inside your own Claude Code with driving mode `auto`, the read-only Claude lane also grants Bash, so a headless read/audit task that runs a command no longer dies with a confusing permission refusal. Every other context stays strict Read/Grep/Glob; opt out with `OSRC_LANE_READ_TRUST=0`.

## 0.9.0

- **New: per-model daily quota — spread work across free tiers, skip an at-cap model _before_ it fails.** Many strong models sit behind a free daily request cap (hy3, DeepSeek v4 Pro, Qwen, Gemini's free tier, Devin's plan-included GLM/SWE…). Outsourcerer now knows each cap, tracks usage, and routes around an exhausted one proactively instead of only reacting to a 429.
  - **Declare a cap:** `outsourcerer limits set <lane> <model> 50/day [--reset utc|local]`, inspect with `limits status`, remove with `limits clear`. Lane names are normalized (`devin`→`dv`, `gemini`→`gm`, `cc`/`codex`→`or`) so the cap you set is the cap that fires; `any` sets a bare-model cap on every lane. Introduce a new provider by adding its key to `~/.env` and declaring its cap — no failure needed to learn the limit.
  - **How it counts:** usage is derived from the existing `ledger.jsonl` (every run is already recorded there), so there is no separate counter file to corrupt or reset. A new `epoch` field on ledger rows makes the daily window exact. **No `quota.json` = unlimited = unchanged behavior**, byte-for-byte.
  - **How it routes:** at dispatch, an at-cap model is skipped for the next free candidate (free-before-paid), falling through to a paid lane only when the frees are spent. A model you pinned with `-m` refuses loudly with the reset time rather than silently switching (opt into auto-hop with `OSRC_FALLBACK_PINNED=1`); a mutating run never silently switches models. A real provider quota refusal writes an "exhausted-until" marker that reconciles the count with reality.
  - **Hardened** through two independent code reviews, a multi-agent torture pass, and a final cross-model review: fail-open modes on malformed config / torn ledger lines / float caps are closed, the counter is resilient to interleaved writes, and the Gemini free tier counts correctly across both CLI vehicles.
- **Fix (lane routing): an explicit `--provider` is now authoritative in the `bg` lane, wherever it sits.** `bg run --provider droid -m kimi-k3` (provider after the verb, or the `--provider=droid` equals form) silently fell back to the Devin default — recording the wrong lane, applying the wrong stall-floor, and resolving open-weight aliases to a Devin id. The provider is now captured from anywhere in the argv (foreground, `bg`, and `fanout`), so the lane you name is the lane that runs.

## 0.7.1

- **Fix (Linux): `fleet` and session tracking no longer crash under bash 5.** `_session_registry_append` referenced an uninitialized local (`physical_cwd`) that only bash 3.2 (macOS) tolerated; on Linux bash under `set -u` it aborted the session-effort path. Initialized it so the session registry records correctly on every platform.

## 0.7.0

- **New: `fleet` — one view of every session you're running.** `fleet ls` prints a single honest list of every AI coding session Outsourcerer can see on this machine: your live **Claude Code** sessions plus **every job you delegated** through Outsourcerer, across all lanes (Codex, Devin/GLM, Fable, droid, cursor, warp, cline). No more tab-hunting to find which session is waiting on you.
  - **Honest states, not "dead."** Each session is classified from its live process (`kill -0` truth, not a fragile timestamp compare) and its transcript tail into `Working` / `Waiting on you` / `Maybe stuck` / `Idle` / `Done` / `Stopped mid-task` / `Failed`. The "waiting on you" signal survives a long approval wait instead of being clobbered by a stale status.
  - **`fleet name` — real names from real work.** Reads each session's transcript and names it via the free GLM lane (cached at `fleet/names.jsonl`), so `session-71` becomes `Refactor the auth retry path`. Naming is bounded per lane and falls back cleanly when a lane is slow.
  - **`fleet supervise` — a background heartbeat that catches the stuck ones.** Auto-armed with `OSRC_FLEET_SUPERVISION=1`. Bounds a delegate that never initializes or stalls, instead of letting it sit silent. Backed by the byte-growth stall watchdog and a hard-timeout so a hang is always eventually caught.
  - **Scope (honest):** Claude Code sessions + Outsourcerer's own delegated jobs. It does not yet enumerate sessions other tools started independently of Outsourcerer; unified cross-tool enumeration is planned for a later release.
- **Delegation-robustness hardening (the plumbing behind `fleet` and every long job).** A four-round adversarial gauntlet (independent judge + torture lanes) drove these to green: a **no-init watchdog** that bounds a delegate which never produces model output (positive-output detection, not a permissive catch-all); a **Devin free-lane guard** that reaps only provably-orphaned processes (never a healthy manual or reparented delegate) and never falsely reports the free `glm-5-2`/`swe-1-7` lanes as unavailable; **free-tier own-quota exhaustion retries the other free lane** instead of hard-failing; and a **bash-native `_timeout`** (no external `timeout`/`gtimeout` binary) with a zombie-vs-live discriminator and a busybox `ps` fallback.

## 0.6.4

- **Parity self-heal: dead skill links repair themselves.** Plugin caches are version-pinned (`.../<plugin>/<version>/skills/...`), so every plugin upgrade deletes the directory an earlier `parity` symlinked to — the Devin skills mirror stayed full while the delegate silently ran without skills the host believed it had (one user hit 59 of 83 dead). `brief` now re-pins dead links to their source's current location on every session, on every host — dependency-free (no devin/jq/network/prompt), silent when healthy, capped on the hot path (`OSRC_BRIEF_HEAL_MAX`, default 25) with the overflow deferred to `doctor --fix`, opt out with `OSRC_BRIEF_NO_HEAL=1`. `doctor --fix` repairs in place and prunes truly-gone links, instead of only advising "Re-run: parity". Re-pin follows the dead link's own plugin lineage (a same-named skill from another plugin can't hijack it) and picks the newest version that actually **contains** the skill (real caches carry non-semver `unknown`/hash siblings that a naive `tail -1` would wrongly pick — `parity`'s net-new linker was fixed for the same class, so plugins like compound-engineering now link at all).
- **New lane: Cline (`--provider cline`).** Cline CLI is a first-class engine lane alongside droid/cursor/hermes/warp. `-m` passes through **verbatim** to cline's own catalog. It runs on the user's own Cline setup: a ClinePass subscription (~$9.99/mo, discounted open-weight models like GLM, DeepSeek, and Kimi) or their own keys in `~/.cline` — full supervision (bg/fanout/watchdog/ledger/cloud-gate). The roster and pricing are cline's, not ours; the Tab tracks the spend. `run`/`explore` → `--plan` (read-only, **version-gated** ≥ 3.0.36); `edit`/`research`/`yolo` → act mode with `--auto-approve true` (cline has no OS sandbox). `--effort` maps to `--thinking`. Wired into every provider list, the router cost-class + default-model + lane-map seams (so dispatch actually reaches the lane on both the `-m` and no-`-m` paths), the cloud gate, session start, and ledger bucketing; `cline --version` gate is timeout-bounded. **Supervision limitation (disclosed):** cline's hub/spoke can spawn detached spokes that survive a cancel/watchdog kill (same class as codex MCP grandchildren on macOS); `_kill_tree` reaps best-effort and warns.
- **`classify` subcommand — post-hoc false-stall detector for terminated jobs.** `classify <job-id>` reads the job dir and prints a routing label + reason: `REUSE-OUTPUT` (did real work despite being killed — don't rerun), `RETRY-DIFFERENT-LANE` (lane blocked — quota/credit/permission), or `REAL-FAIL` (escalate). `--json` for a small object. Deterministic, zero-LLM, zero-cost. Classification order: done → **usable work wins (commits / writes / non-refusal deliverable) → quota → permission-blocked → real-fail** — a job that produced a real deliverable is REUSE-OUTPUT even if its log narrates "429 Too Many Requests", so genuine work is never discarded as credit-exhausted (quota is read from `out.log`, the deliverable from `last.txt`; when `meta.json` records no cwd the scan is skipped rather than run against the orchestrator's own repo). The false-stall window is bounded to the job's own runtime (`.startmark` → `$jd/exit` mtime). Hardened against a `grep -q`/pipefail SIGPIPE that dropped the commit signal and an `OSRC_PREAMBLE_MAX` awk-program injection.
- **Fixed a RED CI on `main`:** `test_devin_org_policy_posture` read the file mode with BSD `stat -f` first, which on Linux is a filesystem query that exits 0 with junk — swapped to GNU `-c` first, BSD fallback.
- **Torture-room hardening pass.** A full 13-agent multi-phase gauntlet on this release caught and closed 2 CRITICAL (cline dead-on-dispatch; parity net-new skipping non-semver plugins) + several HIGH before ship; conformance suite 81 passed / 0 failed. PR #9 (Cline lane) and PR #10 (classify) by @danikdanik.

## 0.6.3

- **`session start -m <alias>` now starts the model's NATIVE lane — the alias picks the lane.** A logged
  bug: `session start -m terra` launched the **Devin** CLI with model "terra" instead of
  codex-native, because the provider defaulted to devin and the session-start paths never applied the
  alias→lane map (the exact "sol/terra on Devin" mistake the skill warns about). `delegate()` already
  honored it; `session start` was the one path that skipped it. Now, when `--provider` is not given
  explicitly, a native-family alias remaps the harness: sol/terra/luna/gpt-5.x → codex, opus/fable/sonnet/
  haiku → claude, gemini-* → gemini. Open-weight/dual-lane ids (glm/deepseek/kimi) stay on Devin (the free
  default), and an explicit `--provider` always wins. The docs promised this guarantee; now it holds for
  `session start` too.
- **`session send` to a Devin session: confirmed the text actually lands (regression-locked).** A logged
  bug reported `session send` returning "delivery unknown" with the text never appearing (raw
  `tmux send-keys` worked). Root cause was the 0.6.1 composer guard failing closed for Devin and aborting
  before typing; the 0.6.2 honest-send rewrite already fixed the delivery (Devin's composer state resolves
  to `empty`, so the send proceeds to `send-keys` + Enter and reports "sent — unverified"). This release
  adds a regression test that mocks tmux and asserts the keys are actually delivered, so the "text never
  lands" class cannot come back silently.

## 0.6.2

- **Fable-pin: a claude-native session that falls back to Opus can now be flipped back to Fable, live.**
  A Claude Code session launched on Fable can drift to Opus (the Fable 5 → Opus 5 → Opus 4.8 tier
  ladder). The model-drift framework already DETECTED this, but observation needed an external hook and
  restore was wired for Devin only, so a real Fable session was never seen and never corrected. Now the
  claude-native lane has a **built-in model observer** (reads Claude Code's status footer; disable with
  `OSRC_CC_MODEL_OBSERVE=0`) and a **restore adapter**: `session model fable` navigates Claude Code's
  `/model` picker and re-pins Fable **session-only** (it never changes your global default), then
  confirms the switch against the footer before reporting success — handling the "this conversation is
  cached, switch anyway?" confirmation a session with history shows. The picker only opens between turns,
  so the flip works on an idle session (which is when you notice drift — after output lands) and declines
  cleanly mid-turn. For cc the heartbeat is **report-only**: it detects drift and wakes the orchestrator
  rather than typing into the session, so it can never interrupt an in-flight turn (pane-scraping can't
  prove a turn isn't running); the actual flip is the orchestrator-initiated `session model fable`.
- **Vocabulary hygiene — keep model-facing text out of the fallback cascade.** Some generations fall
  back to a heavier tier when the text they READ pairs jargon with a violent-sounding word ("kill
  switch", "hijack", "orphaned", "blast radius"). New **`sanitize`** subcommand scrubs that vocabulary
  from any prose/state/todo/memory/commit file (`sanitize <path>` reports; `--write` applies;
  `--aggressive`/`OSRC_VOCAB_AGGRESSIVE=1` also softens common tech words). It is prose-oriented and
  refuses source files, so a real `kill "$pid"` syscall is never touched. Outsourcerer also scrubs its
  OWN async-push summaries at the source (the text that re-invokes an orchestrator; opt out with
  `OSRC_VOCAB_GUARD=0`) and softened its own watchdog wording. Map + rationale:
  `references/vocabulary-hygiene.md`.
- **`session send` to a managed session no longer reports "delivery unknown" when it did deliver.**
  The composer/receipt check was adapter-only, so without an external probe every managed `session send`
  failed with "delivery unknown" even though `tmux send-keys` delivered. It now reports HONESTLY instead
  of failing: delivery is confirmed only by a real external receipt adapter; without one it says "sent —
  keys delivered, delivery not independently verified" (rc 2) and records `delivery_unknown`. No receipt
  is ever forged from `send-keys` success (which only proves tmux queued the keys, not that the app
  consumed them). A broken/misconfigured probe fails closed, and `OSRC_MANAGED_SEND_BUILTIN=0` restores
  the strict regime where a send without a usable adapter is a hard failure.
- **droid `explore`/`run` (read-only) is now actually permissioned.** The read-only tier passed no
  autonomy flag, so `droid exec` refused with "insufficient permission, re-run with --auto medium". It
  now passes `--auto low` (reads + safe read-only commands, no edits), which is what exploration needs.
- **Free-tier Devin models are no longer misread as blocked by the paid "0%" display — now with a precise
  detector.** glm/swe (and the other plan-included ids) run on Devin's free tier; a paid-ACU "0% remaining"
  figure is a separate balance and does not gate them. Dispatch says so up front, and Devin's stderr is now
  **captured on both dispatch paths** (the non-sandbox path used to discard it). On a free-model failure the
  hint is no longer hedged: if the captured output shows a real quota/ACU/billing refusal it says so
  definitively **and prints Devin's actual wording** (self-resolving telemetry — the exact string surfaces
  the next time it happens); if the failure was unrelated it stays silent instead of waving the free-tier
  flag at the wrong error. Cross-lane fallback is named, never auto-routed (a free→cash switch is your call).
  The matcher is context-anchored (a money/quota noun only counts beside a refusal verb), so it covers the
  canonical wordings (402, payment required, subscription expired, credit limit, usage cap) while a stray
  "billing"/"quota" or a transport "exhausted all retry attempts" is not mislabeled a quota gate.
- **`advise` now folds live limits-left into the recommendation, not just conserve-routing.** A subscription
  lane past the conserve line (cc = Claude 5h, cx = Codex 5h/weekly, whichever is more spent) takes a gentle
  score haircut (linear, ≤10% at fully spent), so a nearly-exhausted lane loses close races to a fresher one
  and the reasoning shows it (`conservation: cc/Claude 5h past conserve line → score x0.91`). Only lanes we
  can actually measure are touched — Devin/Gemini/OpenRouter stay neutral (we never invent a limit we can't
  read). Opt out with `OSRC_ADVISE_CONSERVE=0`; exposed in `--json` as `conservation`.
- **Torture-gauntlet hardening (two MAJOR fixes).** An adversarial fuzz pass found two edge-case
  defects, both now fixed and regression-tested: (1) `sanitize` on a directory silently skipped a file
  whose name contains a newline — directory traversal now walks NUL-delimited (`find -print0` /
  `read -d ''`) so any valid POSIX filename is one path, not two; (2) the Claude footer observer
  fabricated a model family from an ambiguous footer ("Opus Fable" returned `fable`) — it now requires
  exactly one family token in the model field and returns `unknown` otherwise, honoring the never-invent
  guarantee. Valid single-family and ANSI-wrapped footers are unaffected.

## 0.6.1

- **The heartbeat can finally reach an async orchestrator.** The background beacon used to only WRITE a
  status pulse (to a tty or a sink file). A message-driven caller that only takes a turn when input
  arrives (a chat/Slack/Telegram bot, idle between messages) has no polling loop and never reads that
  tty, so a delegated run went silent until the user pinged. New **`OSRC_HEARTBEAT_WAKE`**: export a notifier command and the beacon TRIGGERS it on
  every state change (blocked/dead) and on the periodic digest (still-cooking / landed), passing the
  compact summary as `$1` and the full event JSON on stdin (and `$OSRC_WAKE_EVENT`). The plugin never
  sends anything itself — it only triggers the caller's own sanctioned notifier. Untrusted event text is
  passed as an arg / stdin / env only, never interpolated into the command, so a task summary with shell
  metacharacters cannot inject. Best-effort and time-bounded (`OSRC_HEARTBEAT_WAKE_TIMEOUT`, default 20s):
  a slow or failing notifier never wedges the beacon or gates a wake ack. Suppress just the periodic push
  with `OSRC_HEARTBEAT_WAKE_DIGEST=0`. New suite `test_heartbeat_wake_push`.
- **Async-supervision guard.** A headless `bg`/`fanout` launch (no tty) with no wake and no sink armed now
  prints an **ASYNC SUPERVISION** warning at launch, naming the exact fix, so an async orchestrator can't
  launch work and discover the silence an hour later.
- **Stop re-nagging a remembered org-policy refusal.** When Devin's org policy blocks the sandboxed
  `autonomous` mode that `research` needs, the tool used to re-attempt it and re-print the scary error on
  every run, then suggest `yolo` (which is LESS safe and not the fix). It now DETECTS the refusal once,
  REMEMBERS it (`~/.outsourcerer/lane-posture/devin.autonomous`, 0600, symlink-safe), and preflight-skips
  the doomed attempt with one clean, routable notice (use Codex for sandboxed exec, or run read-only on
  Devin) — never silently downgrading to no-sandbox. New `posture` subcommand (`status`/`reset`) and suite
  `test_devin_org_policy_posture`.

## 0.6.0

- **Human-readable status pulse.** The fleet heartbeat now emits a readable one-line pulse
  (`♥ working=N blocked=N unknown=N landed=N`) instead of a raw dump, so a running fleet is legible at a glance.
- **Status beacon auto-arms by default** (`OSRC_FLEET_SUPERVISION=1`; opt out with `=0`), so supervised work
  is watched from the moment it starts without an explicit arm step.
- **Harden the fleet:** reclaim dead-owner beacon leaders (fix elapsed/caps), and sanitize free-text fields
  in the status pulse so a task summary can't corrupt or inject into the digest. Dropped tracked test scratch.

## 0.5.0

- **Auto-armed heartbeat + `bearings`/`rundown`.** A background fleet heartbeat, plus `bearings` (read the
  last snapshot) and `rundown` (refresh + render), so the orchestrator always has a cheap fleet status read.
- **External-session discovery + safe claimed replies.** Discover Claude/agent sessions outside the tool and
  steer them via a claim-token boundary (`session claim`/`reply`/`release`), with the send gated off by
  default (`OSRC_EXTERNAL_SEND`). Shared session-state, snapshot, and wake-queue primitives underpin it.
- **Active model-pin enforcement** — detect and correct model drift in a managed session.
- **Effort-aware model selection** (`advise`) with Kimi K3 across lanes; **change reasoning effort
  mid-session** (`session effort`); **capability-probed interactive launch** for droid/cursor/hermes.
- **Honest subscription-limit cost disclosure** in receipts (cash vs plan split); **provider provenance +
  a pre-dispatch confirmation gate** (internal continuations skip it).
- **Hardening:** mutation crash-safety, claim identity, election cleanup, gated external send, and a batch
  of adversarial-audit fixes in the mutation and routing paths.
## 0.4.23

- **Watcher now reports on a cadence.** `cmd_watch` emits a periodic `OSRC::PROGRESS` status digest
  (state · last marker · elapsed · next) even when nothing changes, so a long silent-but-healthy run
  no longer looks like a hang and the orchestrator can surface it into the running session without
  being asked. Tunable via `OSRC_WATCH_DIGEST_SECS` (default 420s); a final digest fires on terminal
  state. No new process or state file.
- **Fix a real liveness bug:** `_devin_live_mtime` used a BSD-first `stat -f %m || stat -c %Y` probe
  that returns garbage and exits 0 on GNU/Linux, so a LIVE devin job's heartbeat was ignored and the
  watchdog killed it as `wedged`. Now reuses the hardened, portable `_mtime` helper.
- **Green CI:** fix three failing conformance suites — `test_devin_liveness` (the bug above),
  `test_windows_portability` (same BSD-first `stat` defect in its mode probes), and `test_cloud_gate`
  (the cmd_bg preflight self-exec targeted the test harness under `source`; the test now points
  `SCRIPT_PATH` at the real binary). New `test_watch_digest` locks the digest behavior.

## 0.4.22

- **Hermes now works both ways.** The delegation lane (OUT) is wired for real: `delegate_hermes`
  invokes `hermes -z "<prompt>"` (scripted one-shot: prompt in, final text out), maps the tier to
  Hermes' binary approval model (`--yolo` for mutating verbs, disclosed in the posture banner),
  passes `-m` through to `--model` verbatim, and honors `-w` for an isolated worktree. The 0.4.21
  lane shipped as a stub that died "not yet wired" despite the changelog implying otherwise; this
  entry makes the code match the claim.
- **New reverse bridge: `parity-hermes` (IN).** Hermes discovers SKILL.md-format skills from
  `$HERMES_HOME/skills`, so the bridge is a skill symlink (not an AGENTS.md append like
  codex/droid/cursor). It is idempotent and self-healing (a dangling link from a moved/upgraded
  skill is repointed at the live install, the same guard the Devin parity uses). Once linked, a
  Hermes session can delegate INTO Claude (`run -m fable`, verified), Codex, or GLM. `parity` (the
  Devin sync) also mirrors this one skill into `$HERMES_HOME/skills` as a bonus, alongside the
  Antigravity mirror.
- Harden the recursion-depth *maximum* guard too: `OUTSOURCERER_MAX_DEPTH` is now normalized and
  fails closed on a malformed value, closing a fail-open path where a delegate could poison the
  maximum to escape the recursion limit (the depth was already hardened; the ceiling was not).

## 0.4.21

- Add the Hermes engine delegation lane: `-m` model pass-through, dispatchability preflight that
  fails before minting a job on the foreground, background, and auto-detached paths, and cost
  receipts read read-only from `~/.hermes/state.db` with an honest empty-else-labeled-estimate
  fallback (a partial or non-authoritative receipt never masquerades as a measured cost).
- Harden the recursion-depth guard: depths are normalized as base-10 (leading zeros no longer
  misparse as octal) and any malformed value is refused rather than failing open.
- Add the OpenRouter withdrawn free-model translator: a `:free` model that OpenRouter has stopped
  serving now yields a clear, actionable message naming the paid replacement slug instead of an
  opaque 404 or a silent retry loop.
- Internal comment/label cleanup.
Format follows [Keep a Changelog](https://keepachangelog.com/); versioning is [SemVer](https://semver.org/).

## 0.4.20

- Devin/GLM lane: add a lane-aware stall-kill floor (default 1800s, override `OSRC_DEVIN_STALL_KILL`)
  so the background watchdog no longer reaps a healthy delegate mid-inference during a long
  non-streaming completion, where both liveness signals legitimately go quiet at once. The hard
  timeout remains the backstop for a genuinely wedged run.

## [0.4.19] - 2026-07-22

Windows gets working background delegation.

### Added
- **Background delegation on Windows and Git Bash (#5).** Job directories are now created in a way
  that works on filesystems with no Unix permission bits, so `bg`, `fanout`, and auto-detached runs
  work on Windows the way they do everywhere else. Creation and permission-hardening are separate
  steps with different failure semantics: creation must succeed, hardening is applied wherever the
  filesystem can express it. On Mac and Linux the resulting modes are unchanged. The job directory
  is still claimed atomically, so concurrent fanout workers can never share one.
- **`doctor` reports a missing jq instead of exiting on it (#5).** The version-drift check no longer
  depends on a variable that only exists when jq is installed, so the command that exists to tell you
  what is missing now runs on a machine that is missing it.
- **State and job directories are private from the moment they are created.** Creation runs under a
  restrictive umask, so there is no interval between a directory existing and its permissions being
  applied. Previously the mode was set in the same call that created it; splitting those steps for
  portability would otherwise have opened that interval on shared machines.
- **A permission-hardening failure is reported rather than assumed benign.** Where the filesystem
  cannot express the mode the degradation is expected and silent; anywhere else the tool now says so
  once, because it is about to write consent state, the ledger, and job output into that directory.

### Testing
- New portability suite in the conformance gate. It simulates the no-permission-bits filesystem
  rather than describing it, asserts the atomic claim still admits exactly one of ten concurrent
  racers, and asserts directories are born private under a hostile umask. Each assertion carries a
  control proving it can fail: the race harness is checked against a deliberately non-atomic claim,
  and the jq probe against the reintroduced defect. 53 checks green.

## [0.4.18] - 2026-07-22

Long-running delegation now runs to the finish.

### Added
- **Lane-aware liveness.** The supervisor tracks real delegate activity on lanes that report progress
  out of band rather than streaming it, so long and quiet jobs keep running to completion. Liveness is
  credited only up to the delegate's last confirmed activity, so a genuinely stalled job is still
  reaped on schedule. Tunable with `OSRC_DEVIN_LIVENESS`.
- **Precision denial detection.** Permission and sandbox walls are matched on genuine rejection
  events, anchored to real error results and bounded to the recent tail, so mutating runs stay alive
  through large reads and refactors. Both directions are tested: the suite asserts the guards still
  fire on real devin and Claude rejections.
- **Accurate completion states.** Every job is classified on its real exit.

### Testing
- Two new suites in the conformance gate, both negative-tested. 52 checks green.

## [0.4.17] - 2026-07-22

Two guarantees that were not being kept: which model actually ran, and what actually leaves the machine.

### Fixed
- **A mid-run model fallback was reported as verified.** The native Claude lane proves which model ran
  by reading the run's `modelUsage`, but it only read the FIRST entry. A run that started on the
  requested model and switched part-way through — a silent fallback to the account default — still
  printed a clean `[verified]` receipt naming the requested model. Since that receipt is what gets used
  to label the output, the one case most worth catching was the one it could not see. Every model billed
  by the run is now examined, and a run that drifted reports `[MODEL DRIFT]`, names what it fell back to,
  and returns non-zero. Attribution covers the whole run rather than its opening turn.
- **The cloud disclosure understated its own scope.** The banner listed the delegated working directory
  and any `--with` files as what leaves the machine. Some agent CLIs additionally load "always-on" rule
  files from `$HOME` and prepend them to every session, which is outside that scope, so the banner was
  describing a smaller blast radius than the one that applied. Those files are now named, along with the
  point that matters more than their contents: they are instructions, so a delegate briefed for one
  narrow task also inherits whatever global direction they carry. The banner points at the CLI's own
  command for listing them; Outsourcerer does not perform the injection and does not claim it can
  disable it.

## [0.4.16] - 2026-07-22

Delegations that fail before they start, and completions that cannot be proven, cost more than any
model error. This release targets both.

### Fixed
- **A granted capability silently never arrived.** `--with skills=<name>` resolved only
  `~/.claude/skills/<name>/SKILL.md`, so every skill that ships inside a PLUGIN resolved to "NOT FOUND",
  and the note went into the prompt where only the delegate could read it. Whole sessions of delegations
  ran without the capability the caller believed it had granted. Resolution now covers the user's skills
  dir, the plugin caches (newest version wins, so an upgrade is not shadowed), and the parity dir, and a
  missing skill is reported to the CALLER on stderr, stating the delegate is running without it.
- **Skill injection is now bounded.** A `SKILL.md` can approach 100KB; pasting it verbatim into every
  delegation buys latency and spend, and on a lane that prints nothing until it finishes, a bloated
  prompt is indistinguishable from a hang. Capped at `OSRC_WITH_MAX_BYTES` (default 20000), truncated
  visibly, with the full path so the delegate can read the rest itself.
- **An invalid invocation minted a real job.** `bg` treated anything it did not recognise as a task,
  created the job directory, detached, and printed an id — so the caller received an id, believed work
  had started, and moved on, while the command died later inside the detached child. A caller whose
  quoting is wrong can produce a run of these from a literal, unexpanded variable. An unexpanded shell
  variable, or an invocation with no task text, is now refused in the parent: no job directory, no id,
  non-zero exit, and an error naming the actual mistake.
- **`-m` before the verb is accepted instead of rejected.** It was the second most common caller mistake
  and cost a whole round trip to a usage error. It is unambiguous, so it is now hoisted into place.
- **`done?` was reported for work that finished and said so.** codex-native and claude-native write
  their log as a JSON event stream, so a perfectly good terminal marker sits inside a string field and
  never begins a line. The line-anchored reader missed it, so work that had finished and said so was
  still reported as unverified. A signed marker is now recognised at a line start, a JSON escaped newline, or a
  string boundary. Mid-sentence prose is still refused, and the anti-forgery property is unchanged.
- **A dead model led the default OpenRouter chain.** `tencent/hy3:free` returns HTTP 404
  `model_not_found`, so every OpenRouter delegation opened by calling a model that no longer exists and
  paid a wasted round trip for it. Removed from `OR_CHAIN_DEFAULT`.

## [0.4.15] - 2026-07-22

A loop that stops is no longer a dead end, a check that hangs no longer defeats the bound, and
"installed" stops being reported as "will answer".

### Added
- **Loops resume.** A loop that stopped without converging (`blocked`, `max_turns`, `max_time`) keeps
  its task, its check and the exact failure it ended on, so `loop resume <id>` continues from that
  attempt instead of restarting at one and paying twice for ground already covered. The stall guard is
  restored across the restart, so a loop that was stuck repeating one failure cannot quietly spend a
  second budget repeating it. The task, check, model and verb are fixed by the original run and refused
  on the command line; only the attempt ceiling may be raised, and a loop that already succeeded is
  never re-run. The final line of a stopped loop now names the resume command.
- **Real liveness probes for the native lanes** (`OSRC_DOCTOR_PING=1`). A lane stays installed and
  authenticated while its plan window is exhausted, its token has expired, or its backend has stopped
  answering, and a binary that prints a version proves none of that. codex-native, claude-native and
  devin now send a bounded one-token request and report `READY` or `INSTALLED BUT NOT ANSWERING` with
  the reason (auth rejected, rate-limited, or no answer) and the remedy for that lane. The devin lane
  previously had no real request at all: its readiness came from a login-file check. Without the flag,
  those lanes now say they are installed and authed-looking rather than implying they are ready.
  Bounded by `OSRC_DOCTOR_PING_TIMEOUT` (bare seconds; distinct from agy's suffixed probe timeout).

### Fixed
- **A hung acceptance check could run forever.** The loop's time bound is only consulted between
  attempts, so a `--check` that never returned meant `--max-minutes` never fired and a bounded loop
  ran unbounded. Worse, a check that eventually exited zero after blowing through its entire budget was
  graded a success. The check now runs under a wall-clock cap (`OSRC_CHECK_TIMEOUT`, default 300s and
  further clamped to the time left in `--max-minutes`); a timeout is recorded in the check artifact and
  counted as a failed attempt, never as a pass.
- **Echoing the progress protocol could forge a terminal marker.** Status markers are signed with a
  per-run id so quoted examples are not mistaken for real status, but the injected protocol block
  printed its own example lines carrying the live id. A delegate that quoted the block back emitted a
  valid signed terminal by accident, and the supervisor believed it. The examples now use a literal
  placeholder and the live id is disclosed once as prose, so no copyable line in the prompt is a valid
  marker.
- **`_timeout` killed only the direct child, not its descendants.** A surviving grandchild still
  holding the inherited stdout kept a captured call blocked long after the bound fired, so the timeout
  appeared to work while the caller hung: a bounded call could still block far past its limit. It
  now signals the whole tree, which matters most on macOS, where no `timeout` binary exists and this
  fallback is the only path.
- **A background launch reported the wrong lane.** The launch line printed the default provider as
  though it were the resolved one, so a job dispatched to codex-native by a model alias announced
  itself as devin. Routing is decided after that line prints, so it now names the default as a default
  and points at the record showing the model the job really ran.

## [0.4.14] - 2026-07-22

Loops become steerable, and background work stops being able to run unobserved.

### Added
- **Every launch demands a watcher, and the tool checks.** A detached job nobody is watching is how a
  wedge becomes a lost hour: it accepts the work, goes quiet, and the failure surfaces much later.
  Launching now says so plainly instead of listing poll options, and any later command reports jobs
  that have been running with nobody looking at them, naming the command to start. The warning clears
  as soon as you actually look. A just-launched job gets a grace period so this never cries wolf
  (`OSRC_UNWATCHED_AFTER`).
- **Loops are offered, not memorised.** When a task suits one, the assistant proposes it in plain
  language — what it will do, what counts as done, what stops it — and runs it on your say-so. There
  is no shape name or flag to learn. It will also talk you out of a loop when nothing external can
  verify the result, because that is a model marking its own homework.
- **A time bound for loops** (`--max-minutes`, fractional allowed), checked between attempts so a run
  in progress is never abandoned half-done. Rounds are not equal work, so a lap count alone is a poor
  bound on open-ended tasks. The attempt cap remains as a backstop and now defaults to 6.

### Fixed
- **The stall guard was ineffective on real test output.** It compared the check's output byte for
  byte, so any suite printing a duration, timestamp, temp path or run id — most of them — produced
  different bytes while reporting the identical failure, and the guard never fired. Loops spent their
  whole budget re-reporting the same thing. Comparison now ignores those volatile tokens while keeping
  failure counts intact, so a genuinely repeating failure stops the loop and a shrinking one is still
  allowed to finish.
- **`logs` said "no log" for three unrelated situations** — a job still starting, an id that does not
  exist, and a job that died before writing — while the status file that distinguishes them sat unread
  beside the missing log. Each now says what actually happened and what to do next.

### Changed
- `eval-optimize` is now **`evaluator-optimizer`**, the established name for the pattern.

## [0.4.13] - 2026-07-21

Reliability patch. Every fix below is a case where the tool told you something that was not true: a
job that had died reported as running, a lane advertised as ready that could not answer, a usage
figure from two days ago presented as current, finished work graded as blocked. All are covered by
tests, and each test was watched failing against the old code before it was accepted.

### Fixed
- **A delegate can no longer trip control decisions by quoting them.** Job state was decided by
  scanning the delegate's output for bare `OSRC::` markers, so a delegate that echoed the protocol it
  was handed, printed a log, or read this repo could accidentally flip its own status — completed work
  reported as blocked. Each run now mints an id that its instructions carry, so genuine status lines
  are signed and repeated text is not. Unsigned markers still work when nothing is signed, so existing
  prompts are unaffected.
- **Dead jobs no longer report as running.** `status --json` and the fanout waiter read the recorded
  status without checking whether the process was still alive, so a job whose delegate had been killed
  stayed `running` forever and `fanout wait` could block on it indefinitely. Liveness is now
  reconciled on every read path, including jobs flagged `stalled?`/`exploring?`, and a recycled pid can
  no longer make a dead job look alive.
- **A quiet delegate is no longer mistaken for a hung one.** The stall watchdog measured log growth, so
  a delegate writing files while printing nothing was killed as wedged — including delegates following
  this tool's own advice to write results to a file. Progress now also counts real file activity, and a
  job that truly produced nothing is reported as such with the reason and the fix.
- **Healthy jobs are no longer declared stillborn.** Setting up an isolated worktree on a large repo
  can outlast the launch grace, which looked identical to a worker the environment killed. The setup
  phase now has its own bound and its own message, and remains bounded.
- **A failed task is no longer mistaken for a network problem.** Phrases like `rate limit exceeded`,
  `statusCode: 404`, `invalid api key` and `no endpoints found` were matched anywhere in a delegate's
  output, including inside test output that merely discusses an API or ordinary `kubectl` output, so a
  red test could be silently retried on another model after it had already changed files. Only genuinely
  retryable failures escalate now, and a 400/422 surfaces instead of being retried on every lane.
- **Gemini/Antigravity lane runs again.** `--effort` was never passed, which that CLI now requires and
  refuses to run without, and the accepted levels differ per model. Effort is passed explicitly and
  clamped to a level the chosen model accepts, announced rather than silently changed. A lane that
  accepts a request and never answers is now reported with the cause and the alternatives instead of
  waiting out the timeout in silence.
- **Usage figures say how old they are.** ChatGPT/Codex limits are read from the newest local codex
  session, which can be days old when codex has not run. Usage only rises within a window, so a stale
  reading always overstates what is left. Old readings are now labelled as a floor, and are refused for
  routing decisions rather than sending work to an exhausted lane.
- **`parity` repairs its own links.** Skills are linked into the Devin lane from a versioned plugin
  cache, so upgrading a plugin left every link pointing at a directory that no longer existed. Because
  a broken link still counted as "already linked", re-running parity could not fix it: the skills
  directory stayed full while the delegate silently ran without them. Dead links are now replaced and
  pruned, and the count is reported.
- **Output-token exhaustion is reported as itself**, with the remedy, instead of a generic failure that
  leaves a partial answer looking complete.

### Added
- **Per-lane, per-repo trust for the credential hard-block (#2).** Some cloud lanes are trusted the way
  a local agent is trusted, but only for particular repos. `~/.config/outsourcerer/trusted-lanes.json`
  expresses exactly that: when the current lane is trusted for the current repo, the credential-*file*
  block is skipped and nothing else is. Default empty, so an untouched install is unchanged. The
  disclosure always names the skip. `--trust-lane` covers one-offs and is deliberately not an
  environment variable, so no background job inherits it.
- **`doctor` checks its own installation**: whether a second installed copy is running different code
  (same version, different bytes), whether linked skills still resolve, and whether the keyless Gemini
  lane can actually answer rather than merely being installed.
- **Continuous integration.** The test gate runs on every push and pull request, on macOS and Linux,
  because the two platforms fail differently.

## [0.4.12] - 2026-07-21

Reliability, truthful-accounting, and hardening patch, plus a fix for a false-abort regression in the 0.4.11 print-mode detector. All changes are covered by the test suite.

### Fixed
- **`loop verify` no longer grades work that hasn't happened.** On a slow or cloud lane the loop's delegate inherited auto-detach: it returned a job id immediately, so the acceptance check ran against files the delegate had not written yet. Every attempt saw the same pre-edit failure, the stall guard fired, and the loop reported `blocked` while the real work continued on an unwatched background job — and in the reverse case, a check that happened to pass produced a false `success`. The delegate now always runs in the foreground (the loop is itself the supervisor), and if a delegate detaches anyway the loop refuses to grade rather than emit a verdict. Verified end-to-end against a live model, not only a mock.
- **Output-token exhaustion is reported as itself.** A delegate that runs out of output tokens exits non-zero with a *partial* answer still in the log, which previously surfaced as a generic failure — so a truncated result could be mistaken for a complete one. It is now identified (including a JSON `finish_reason: length`), recorded as `reason: output-token-limit`, and reported with the remedy: split the work into smaller batches, or have the delegate write its findings to a file and print only a summary.
- **A failed task is no longer mistaken for a network problem.** The transport-failure classifier matched phrases like `rate limit exceeded`, `statusCode: 404` and `invalid api key` anywhere in a delegate's output — including inside ordinary test output that merely *discusses* an API. A red test could therefore be read as an infrastructure hiccup and the whole task silently retried on another model, re-running work that may already have mutated files. Those signatures are now matched only when they lead their own diagnostic line, which is how a real CLI emits them; assertion text that embeds them stays a task failure.
- **Print-mode hang abort no longer false-fires on echoed text.** The 0.4.11 detector grepped the whole `out.log` for the bare rejection phrase, so any delegate that merely read or echoed that phrase (e.g. reviewing this repo, grepping a devin log) was wrongly aborted as `permission-blocked`. The trigger is now anchored to devin's actual log-module prefix (`chisel::repl::handler:`) and scanned only in the recent log tail, so an echo of the phrase can't poison the state; a genuine hang still aborts immediately. Opt-out `OSRC_NO_PRINTMODE_ABORT=1` unchanged.
- **Truthful Tab — cash never under-reported.** An unmeasured cash OpenRouter run is now counted as "cost not captured" instead of a false "$0 measured", and is never silently dropped from the ledger. A pay-per-use devin run (nonzero cost) is bucketed as CASH, while a $0 Devin-Pro run is correctly PLAN (subscription spend, not free). A single malformed/interleaved ledger line no longer blanks the whole Tab (bad lines are skipped with a stderr note).

### Added
- **Per-lane, per-repo trust for the credential hard-block (#2).** Some cloud lanes are trusted the way Claude Code is trusted, but only for certain repos. `~/.config/outsourcerer/trusted-lanes.json` (`{"<lane>": ["/abs/repo", ...]}`) lets you say exactly that: when the current lane is trusted for the current repo, the credential-*file* hard-block is skipped and nothing else is. Default is empty, so every install stays fail-closed. The disclosure banner always names the skip — it is never silent. The prompt/`--with` pattern scan and the pasted-secret-value block still run, because trusting the credentials a repo already contains is a different decision from sending a live secret in a prompt. `--trust-lane <lane>` covers one-offs and is deliberately not an environment variable: an exported grant would be inherited by every background job and widen the trusted set well past the repo you were thinking about. Paths are resolved through symlinks and matched on directory boundaries; anything unreadable, malformed, or unresolvable denies.
- **Auto-routing for OpenRouter-only aliases.** `-m hy3` (or any OpenRouter-only model) with a mismatched active provider now auto-routes to the OpenRouter lane instead of erroring, honoring the "alias picks the lane" contract.
- **Cloud gate blocks pasted secret VALUES.** A live secret value (API key / token / private key) in the prompt or a `--with` file now hard-blocks the cloud route by default (opt-out `OSRC_SECRET_ALLOW_VALUE=1`); low-signal keyword hits remain count-only. The value is never printed.
- **Stronger job liveness.** The supervisor persists its own pid so a dead watchdog over a live orphan is detectable; `status` reconciles delegate liveness with a start-time (PID-reuse) guard. `watch` now emits a progress heartbeat during a running job instead of going silent between status changes.
- **`doctor` version-drift check.** Flags when the running script, `plugin.json`, and any second installed skill copy disagree, so a stale copy can't silently run old code.

### Hardening
- Cloud-consent file now written atomically (tmp-then-rename); the ledger is `chmod 600`; the devin-log TLS scan refuses symlinks; removed a dead duplicate `return`.

## [0.4.11] - 2026-07-18

Diagnostics-only patch: when a devin-backed job dies on the sandboxed-proxy TLS mismatch (devin's Rust TLS stack rejecting a local proxy's cert), the failure is now recognizable from outsourcerer's side instead of a bare, generic "Connection error". No retry/routing/fallback behavior change.

### Added
- **Sandboxed-proxy TLS failure diagnostics for the devin lane.** devin prints only a generic "Connection error, send a message to continue retrying" when its `rustls_platform_verifier` rejects a local/sandboxed proxy's peer certificate (Apple Security `OSStatus -<n>` cert-verify code, visible only in devin's own CLI log at `~/.local/share/devin/cli/logs/`), silently retrying with backoff for ~100-160s before giving up. A narrow detector (`_is_sandboxed_proxy_tls_failure`, machine-token + corroborated two-pass, same false-positive discipline as `_is_transport_failure`) now scans devin's newest CLI log tail after a non-zero devin exit and surfaces a one-line hint naming the cause and the fix (disable the sandbox/proxy for that call). The hint flows through `delegate()` (foreground + bg, since the supervisor captures stderr into `out.log`) and is re-emitted by `result`/`logs` for a failed devin job when not already present. `doctor` proactively notes a `*_PROXY` env var when devin is installed. Diagnostics-only — no change to retry, routing, fallback, or transport-vs-task classification.

## [0.4.10] - 2026-07-16

### Changed
- **`session` reframed as live orchestrator supervision, not a spectator mode.** It's the one delegation mode with a real feedback loop: the orchestrator reads the delegate's work as it happens (`session read`) and steers it mid-flight (`session send`), switches its model, or stops it. Headless `run`/`bg`/`fanout` fire-and-forget and only surface progress markers or a final result. SKILL.md + mechanism now guide preferring `session` for long, complex, exploratory, or high-stakes delegations where catching a wrong turn early beats one blind shot (tmux → Mac/Linux; Windows falls back to `bg`+`status`).

## [0.4.9] - 2026-07-16

Docs + contract polish (no code behavior change beyond the model-pick clarification).

### Changed
- The copilot's model choice is now explicitly benchmark-driven in **every** mode: auto-pilot runs `advise` and proceeds on the best-value winner; you-drive/hybrid score the same way then ask first. The mode only decides whether it asks, not whether benchmarks drive the pick.
- SKILL.md trimmed to 80 lines with a ~74-token description and proper progressive disclosure (mechanism detail moved to `references/`; the duplicated advisory section, verb table, and failure table collapsed to pointers).
- README: benefit-led sections for the copilot (driving modes + auto-conservation) and the benchmark model advisory; macOS/Linux/Windows + copilot + advisory badges; roadmap refreshed for the shipped lanes.

## [0.4.8] - 2026-07-16

Copilot + platform-parity release (one small bump from 0.4.7). The skill now greets you each session, shows your live limits, hands you the wheel, conserves tokens on its own when the session runs hot, works on Windows without WSL, and adds Droid/Cursor/claudex lanes. Reviewed by a 5-agent Opus gauntlet before release (0 critical, 0 high).

### Added
- **Session-start handshake (`brief`) + interactive-by-default.** On activation the skill shows ready lanes + live session limits + a conservation recommendation + driving mode, and presents a three-way menu when no mode is set (instead of silently running CLI). Read-only, never prompts — safe in bg/fanout/CI.
- **Driving modes (`mode auto|manual|hybrid`, remembered once).** Auto-pilot (skill picks lane/model + conserves), you-drive (never delegates unless asked), hybrid (agree once which task-types auto-delegate). Persisted atomically, symlink-refused, A/B/C aliases.
- **Live limit awareness + auto-conservation.** Reads the Claude 5h/7d window (via the new universal `tap`, or token-optimizer if present) and the ChatGPT/Codex plan. Crossing the conserve line (default 50%, `OSRC_CONSERVE_THRESHOLD`) routes grind to the cheapest ready lane: local > Devin GLM/SWE > keyless Gemini > Codex Sol/Terra (if headroom) > OpenRouter (if funded). Routing-only — never weakens safety/consent/quality.
- **`tap` — universal limit capture without token-optimizer.** `tap install` wires a passthrough into Claude Code's statusLine, saving live 5h/7d limits; `tap uninstall` restores the original.
- **One-time cloud consent** (`consent status|grant|revoke`) — the disclosure gate asks once, ever; the per-delegation secret-scan hard-block is never skippable.
- **Windows support without WSL** — runs under Git Bash; `outsourcerer.cmd` / `.ps1` launchers; platform-aware doctor; `pgrep`/`ps` fallbacks.
- **Engine lanes**: `--provider droid` (Factory, BYOK customModels), `--provider cursor` (subscription), `--provider claudex` (GPT-5.6 Sol/Terra inside the Claude Code harness via a user-run CLIProxyAPI, detect-only). Reverse bridges `parity-droid` / `parity-cursor`.
- **Devin aliases** swe/swe-1.7/kimi; deepseek is dual-lane and self-heals to Devin when the OpenRouter key is exhausted.

### Fixed
- Flag placement (`--provider`/`--cloud-ack`) accepted anywhere; `bg` no longer requires an explicit verb.
- State-home writability preflight fails fast with the exact fix instead of launching jobs with nowhere to write.

### Hardened (5-agent Opus review)
- `run`/`edit`/`yolo` with no task gave a raw unbound-variable crash on bash 3.2 — now a clean message.
- Codex 5h/weekly windows bucketed by `window_minutes`, not slot position (they were mislabeled).
- `tap`: exempt from the write-preflight so a sandbox can't kill your statusline; whole-object stash/restore; freshness gate fails closed; clears its frozen capture on uninstall; Windows routes through the `.cmd` launcher.
- `brief` caps its Devin/OpenRouter probes with a portable timeout so the handshake can't stall.
- `_descendants` reads PID/PPID by header column (process-tree kill works on MSYS `ps`).
- State home is chmod 700; cloud-consent refuses symlinks; `mode` rejects trailing args; limits render in plain English.

## [0.4.7] - 2026-07-15

Security and reliability hardening: findings from a multi-agent adversarial audit applied. No breaking changes. All 21 conformance tests + 62 advise tests pass.

### Security
- **API keys no longer appear in process arguments.** All curl calls to OpenRouter/Gemini now write bearer tokens to a `chmod 600` temp header file referenced via `@header-file`, not `-H "Authorization: Bearer ..."` on the command line (visible to `ps`/other users).
- **SSRF blocked on local-lane URLs.** `OSRC_LOCAL_URL` / `OLLAMA_HOST` pointing to a non-loopback address is refused; only `127.0.0.1`, `::1`, and `localhost` are accepted.
- **SSRF blocked on image-gen response URLs.** The OpenRouter image lane validates the returned URL scheme/host before fetching.
- **`rm -rf` on JSON-sourced paths is containment-checked.** `cmd_cleanup` refuses to delete a path that does not contain `.outsourcerer/worktrees/`, preventing a poisoned JSON payload from targeting arbitrary directories.
- **`OSRC_PROTECTED_PATHS` word-splitting fixed.** Unquoted expansion that could break on paths with spaces now uses `IFS=:` safe splitting.

### Reliability
- **Portable version sort.** `sort -V` is wrapped in a `vsort` helper that falls back to numeric sort on platforms without it.
- **Atomic `models.json` refresh.** `refresh_models` now writes to a `mktemp` temp file and `mv`s into place, matching the benchmark cache pattern. Prevents partial-write corruption on concurrent refresh or crash.
- **PID reuse protection.** Background supervisor PID files now record a start-time; `status`/`gc` verify the PID is still the same process before trusting it, preventing PID-recycling from reaping an unrelated process.
- **Stale-job reaping in `gc`.** A `running` job whose PID is dead is auto-healed to `interrupted` and becomes eligible for GC.
- **EXIT trap cleans header temp files.** Bearer-token temp files (`.hdr.*`) are now cleaned on exit alongside `with-mcp-$$.json`.
- **`second_opinion` detects upstream failures.** Empty model output (network/key failure) is no longer treated as "consensus on empty string"; both-empty dies, one-empty uses the other, premium-empty dies.
- **`fanout wait`/`collect` return nonzero on failure.** A batch with any failed/blocked/timed-out member now exits nonzero so orchestrators can detect partial failure.
- **Fanout mutating-verb warning.** `fanout --verb edit|research|yolo` without `--worktree` prints a collision warning.
- **tmux session collision check.** `session start` refuses to kill an existing session; it reports the collision and tells the user to stop or reattach.
- **`continue_turn` captures exit code.** A failed continue now propagates nonzero instead of always exiting 0.
- **Test fake CLI `eval` hardened.** The call-counter in test fakes validates `n` is numeric before the indirect `eval`, preventing injection via a poisoned count file.

### Added
- **`--version` / `-V` flag.** Prints `outsourcerer <version>` and exits.
- **Version in `doctor` output.** The doctor banner now includes the version number.
- **`OSRC_VERSION` variable** in the script as the single source of truth for the version.

## [0.4.3] - 2026-07-14

Security + accounting: the cloud gate now covers every off-machine path, and cost accounting stops both double-counting and undercounting. No breaking changes.

### Security
- **`image` and `second-opinion` now run the cloud gate.** Both shipped prompts to a cloud API without the secret-scan hard-block + disclosure that `run`/`bg`/`fanout` enforce; they now gate before any dispatch, so a repo containing a real credential file is refused and every cloud send is disclosed. The `:free` "may train on your data" disclosure now fires for a `:free` model in any position (including a comma-joined `second-opinion` model pair).

### Fixed
- **Cash is no longer double-counted under concurrent `fanout`.** The account-usage delta fallback (which attributed every concurrent job the sum of all in-flight spend) is removed; per-generation cost stays authoritative and, when a lookup is incomplete, the receipt falls to a clearly-labeled `~` estimate instead of a wrong "measured" number.
- **Per-generation cost no longer undercounts on a partial lookup.** A run whose generations only partially resolve now reports the labeled estimate rather than a partial sum masquerading as the exact cost.

## [0.4.2] - 2026-07-14

Truthful cost accounting: the Tab now reports what a run actually cost, on the lane it actually ran. No breaking changes.

### Changed
- **The Tab splits three ways: cash, plan, and free.** A delegation is now bucketed by its *resolved* lane, not the raw provider string. Local/on-your-hardware runs (Ollama, LM Studio, llama.cpp) and keyless work are no longer miscounted as cash spend — they get their own "on your hardware (local): $0 cash AND $0 plan, fully private" line. Subscription lanes (ChatGPT/Claude/Antigravity) stay in the plan bucket; only genuinely cash-billed lanes (OpenRouter, paid APIs) count toward cash.
- **The recorded lane mirrors where a run actually dispatched.** A background run records the effective lane (e.g. `-m glm --provider devin` records the Devin lane, not the OpenRouter default), so `bg`/`fanout` receipts and the Tab stop mislabeling a plan run as cash. Local-prefix models (`ollama:`/`lmstudio:`/`lms:`/`local:`) and `--provider local` always record local; an implicit (no `-m`) run records the provider's default lane.

### Fixed
- **`bg`/`fanout` reject a non-verb in the verb position up front.** `bg -m glm "..."` (a flag where the verb should be) previously ran the full window on the wrong default model before failing; it now fails fast with the correct usage. The verb allowlist is centralized, so `fanout --verb explore` is accepted (it was wrongly rejected).

## [0.4.1] - 2026-07-13

Security transparency: a plain-language "what leaves your machine" page, and the audit numbers refreshed to the current scanner with every finding triaged by name (no suppressions). No behavior changes.

### Docs
- **SECURITY.md — new "Your repo & what leaves the machine" section.** Spells out that local lanes send nothing, cloud lanes are gated by a credential hard-block (root + nested, fails closed), every cloud dispatch is disclosed, and secret values are counted-not-printed. README security section links to it.
- **Audit numbers refreshed, in full.** The "Latest scan" table now reflects the current repo-forensics run with every finding triaged by name and **no `.forensicsignore` suppressions** — the "critical" flags are the localhost inference shim forwarding to your own model (and its test); the rest are background-job supervision, one scoped key read, test fixtures, and localhost references.

### Changed
- Reworded an internal image-generation prompt and one documentation sentence to drop confirmation-bypass / silent-execution phrasings a static scanner flags (no behavior change). Made a secret-scan test fixture obviously fake. Removed transient local `.pyc` bytecode from the working tree (git-ignored, never shipped).

## [0.4.0] - 2026-07-13

Security and reliability hardening for the cloud gate, the transport-vs-task retry classifier, and the parallel job machinery. No breaking changes.

### Security
- **The credential hard-block now runs on every cloud delegation.** The scan that refuses to send a repo containing a real `.env` / `id_rsa` / `credentials` file to a cloud lane now runs *before* any acknowledgement short-circuit, so an inherited `OSRC_CLOUD_ACK`/`ACKED` (e.g. in a detached `bg`/`fanout` child, or a nested invocation) can no longer skip it. The scan also sweeps **nested** credential files (bounded depth, capped, vendored dirs pruned), not just the repo root, and **fails closed** if it cannot complete.
- **`bg`/`fanout` cloud gate is now per-job.** The disclosure/ack is resolved from each job's *effective* lane, so a cloud-routed agent inside an otherwise-local batch is gated correctly (and an all-local batch stays exempt). `--cloud-ack` is honored only as a leading flag — a task string that merely equals `--cloud-ack` (after `--`) can no longer self-ack.
- **Directory-name shell-injection fixed** in `session start`: the working directory is no longer interpolated into a tmux shell command (tmux already opens the pane there). Detected secret values are never printed to stderr/logs — only a redacted count is surfaced.

### Fixed
- **Transport-vs-task retry classification rewritten (two-pass, line-anchored).** The fallback chain now retries only genuine transport/infra failures (connection / HTTP status / rate-limit / auth / timeout), never a failed *task* whose output merely quotes such phrases — so a red test or an assertion string can't trigger an auto-retry of mutating work. Real curl/HTTP/socket diagnostics are still caught, and previously-missed signatures (`could not resolve host`, `operation timed out`, `socket hang up`, `HTTPError: 5xx`) now escalate correctly.
- **Parallel job machinery hardened.** Job directories are claimed **atomically** with more entropy (no silent collision under high-parallel fanout); a launch that can't start (unwritable filesystem, non-executable supervisor) now **fails loudly** instead of emitting a phantom job id, and `fanout` returns nonzero if any job fails to launch.
- **Temp-file and accounting hygiene.** Capture/result temp files are created private (`umask 077` + restrictive perms) with the directory verified writable before use; the cost ledger appends under a bounded-wait lock with a best-effort fallback and a one-time warning instead of silently dropping a record under lock contention.

## [0.3.1] - 2026-07-11

Run any agent library as a routed crew, isolate parallel editors in git worktrees, and a class-wide fix for the headless permission wall. No breaking changes.

### Added
- **Run any agent library as a crew, no file edits required.** `fanout --agents ./crew` runs a folder of role definitions (your own, or a library like [agency-agents](https://github.com/msitarzewski/agency-agents)) as one supervised job each. Route each specialist to its own engine three ways, editing files last: nothing (the whole crew runs on the default lane), a one-line name map `--route 'security-*=glm-5.2, *architect*=sol, *=haiku'`, or per-agent `model:`/`effort:`/`lane:` frontmatter. Precedence is unambiguous: global `-m` > `--route` > frontmatter > default. `--task "..."` drops your task into every role so a pure library of personalities runs against your repo unmodified.
- **Opt-in git-worktree isolation.** `--worktree` (on `bg` or `fanout`) runs each job in its own disposable worktree (`.outsourcerer/worktrees/<job-id>` on branch `outsourcerer/<job-id>`) so parallel **editing** crews never collide. Worktrees are preserved after the run (never auto-deleted); `cleanup <job-id|fanout-gid> [--force]` removes them but **refuses** to bin one with uncommitted or unmerged work unless forced. No auto-merge, you own integration.
- **"Working with orchestrators"** README section: Outsourcerer captains its own crew, and also runs as the dispatch layer under an orchestrator you already have.

### Fixed
- **Headless permission wall removed, as a class, and self-healing.** A delegated `edit` to a file under a harness-protected config dir (`~/.claude`, `~/.codex`) wedged forever, because headless `claude -p --permission-mode acceptEdits` can't answer the interactive permission prompt those "sensitive files" require. Now every `claude -p` lane (OpenRouter, native, local-agentic) **escalates that one run** to `bypassPermissions` on a protected path (with an `OSRC_NO_BYPASS=1` fail-loud switch), and `_supervise` **aborts any lane** (claude/codex/devin/local) that hits repeated permission/sandbox denials with a clear next-step instead of spiraling. `permission-blocked` is now a first-class terminal job state.
- **Agentic-local tool-result ordering.** The shim emitted a tool result *after* companion user text, which OpenAI-compatible servers reject (a `tool` message must immediately follow the assistant `tool_calls`); tool results now precede text, so multi-turn agentic-local stops 400-ing. Also: the shim emits a valid empty text block on a content-less stream.
- **Worktree safety.** A failed `cd` into a worktree no longer runs the job in the wrong directory while pretending to be isolated; `cleanup` re-reads **live** git state (not a stale snapshot) before deleting, so it can't `--force`-wipe edits made after the job.

## [0.3.0] - 2026-07-11

A local inference lane (run on your own machine), a foreground watchdog so nothing hangs unattended, and live tool-call observability. No breaking changes.

### Added
- **Local inference lane, run delegations on your own machine.** Point a delegation at a local model on Ollama or LM Studio (`-m ollama:<model>` / `-m local`, or `--provider local`): keyless, `$0` cash, `$0` plan, nothing leaves the building. `doctor` auto-detects a running local server and offers the private lane; plain `run` streams text with zero setup. An **agentic-local** path (a local model with tool use inside the harness) is included but **experimental**, pending certification against a real Ollama / LM Studio.
- **Foreground watchdog.** `run`/`research`/`edit`/`yolo` are now supervised like `bg`, instead of running unguarded. A marker-aware **teardown deadline** (kicks in once the task emits its `OSRC::DONE`/`BLOCKED` marker) plus the tier **hard cap** kill a wedged delegate and report it, catching the case where a model finishes the work but the process never exits (e.g. codex completes, then an MCP-auth worker dies and a Stop hook loops forever). Recursive tree-kill reaps grandchildren (MCP workers) on macOS, and `INT`/`TERM` traps make Ctrl-C terminate the whole tree. Tunable via `OSRC_FG_TIMEOUT` / `OSRC_FG_TEARDOWN` / `OSRC_FG_GUARD`.
- **Live tool-call observability.** `status` / `fanout status` show an `R# W# B#` (reads / writes / bash) tally so you can see what a job is actually doing, plus an `!exploring(0-writes)` flag for a mutating job that has read for a while without writing a single file. A BUILD DISCIPLINE preamble is auto-injected for mutating verbs (write early, don't spiral on exploration).
- **Machine-readable job state for orchestrators.** `status --json` (a single job or the whole board) and `fanout status --json` emit a versioned (`schema_version:"1"`) envelope, job id, label, terminal state, exit code, provider/model/tier, the read/write/bash tally, last `OSRC::` marker, and result/log paths, so an external orchestrator can run its crew on Outsourcerer and parse structured state instead of scraping text. See the "Working with orchestrators" section in the README.

### Changed
- **Routing steer toward supervised runs.** The skill now tells the orchestrator to prefer `bg` (watchdog + receipt + measured cost) for anything substantial, unattended, on a frontier/reasoning model, or on the codex-native lane (which can wedge on teardown), and to reserve bare foreground for quick, watched one-shots. Live steering still routes to `session`.

### Fixed
- **Recursive process-tree kill.** The watchdog's terminator walked only one level (`pkill -P`), so a hung codex's MCP grandchildren survived a kill. It now discovers the full descendant tree and signals deepest-first (TERM, grace, KILL). Hardens the `bg`/`fanout` supervisor and `cancel` too.

[0.3.0]: https://github.com/alexgreensh/outsourcerer/releases/tag/v0.3.0

## [0.2.0] - 2026-07-11

Parallel multi-agent fan-out, first-class reasoning-effort control, and a capability-vs-price tier model. No breaking changes.

### Added
- **`fanout`, parallel multi-subagent across any provider.** Run N delegations at once (one job per agent-prompt file with `--agents DIR`, one per line with `--tasks FILE`, or inline with `-- "t1" "t2"`), concurrency-capped with `--max`, then `fanout status|wait|collect|list <gid>`. Builds on the supervised background-job machinery (watchdog, tier windows, cost ledger). This is the supported way to run a multi-agent gauntlet (e.g. a multi-agent review skill) through the Outsourcerer, N fast headless jobs, not 16 interactive sessions.
- **`--effort minimal|low|medium|high|xhigh|max`** (alias `--reasoning`), universal reasoning-effort control. Native on codex lanes (`model_reasoning_effort`) and Claude lanes (`MAX_THINKING_TOKENS`); advisory prompt-directive on Gemini. The dispatch banner always states native vs advisory, effort is never silently dropped. Forwards through `bg` and `fanout`.

### Changed
- **Capability tiers decoupled from price.** New `capable` tier for frontier-capability, budget-priced open-weight models (GLM-5.2, Hy3, DeepSeek-v4-pro, ~Opus-4.8 class): they now get the thin, high-autonomy prompt scaffold and generous stall windows of a frontier model instead of the strict budget "worker-drone" work order and tight windows that could stall-kill a reasoning model mid-think. Capability signal (model family) is consulted before price.

### Fixed
- **OpenRouter alias resolution on the `cc`/`codex` lanes.** `-m glm` now resolves to `z-ai/glm-5.2` instead of sending the bare alias (which OpenRouter rejected with `400 glm is not a valid model ID`).
- **Cross-lane tool self-heal.** When a codex→OpenRouter run's upstream provider rejects Codex's native tool types (a `namespace`/custom tool-type 400 in Codex 0.144+), the skill automatically re-runs the same model on the `cc` lane, whose standard tool format every OpenRouter model serves. Tool-using fan-outs stay green regardless of provider.
- **Job classification honors the LAST `OSRC::` marker**, so an agent that ends with `OSRC::DONE` is no longer mislabeled `blocked` just because the protocol text (which contains "OSRC::BLOCKED") appeared earlier in its output.
- **Portable `run-or-model.sh` PATH**, no longer pins a specific Node version; resolves the newest nvm node bin dynamically and preserves the caller's PATH.

[0.2.0]: https://github.com/alexgreensh/outsourcerer/releases/tag/v0.2.0

## [0.1.0] - 2026-07-11

First public release. Converts the Outsourcerer skill into a distributable, cross-harness plugin.

### Added
- **Plugin packaging**: `.claude-plugin/plugin.json` manifest + marketplace entry so users install and receive versioned updates via `/plugin`.
- **Delegation lanes**: OpenRouter via Claude Code (`cc`) and Codex (`codex`); native premium lanes selected by model alias (Sol/Terra/Luna on the Codex/ChatGPT sub; Fable/Opus/Sonnet/Haiku on the Claude sub); Devin.
- **Gemini / Antigravity lane**: `gemini-pro`, `gemini-flash`, `gemini-flash-lite` (text/agentic via the `gemini` CLI headless mode) and `nano-banana` (`gemini-2.5-flash-image`) for image generation via the `image` subcommand. Documented as the recommended lane for visual / UI-UX review.
- **Tier-aware prompt wrapping** (frontier / mid / budget) per backend.
- **Liveness watchdog** with background jobs: `bg`, `status`, `watch`, `result`, `logs`, `cancel`.
- **Cost ledger**: `tab` (real per-generation OpenRouter cost captured on `bg` runs), `estimate`.
- **Live model discovery**: `suggest` lists cheap and free models available per platform right now (OpenRouter free/cheapest via the live catalog, Devin plan models via the CLI), so it tracks the ecosystem as it changes. Ranks by price/availability; pair a cheap pick with `second-opinion`.
- **Consensus-gated second opinion**; per-task capability injection via `--with skills=` / `mcp=`.
- **Interactive sessions** (`session start|send|read|model|stop`) via tmux for ALL providers (Devin, codex sol/terra/luna, claude fable/opus/...), the mode that brings the full workshop (tool exec + skills + MCP) and is watchable; headless `run`/`bg` stays for small tasks.
- **Verified claude-native lane**: reads the model actually used from `modelUsage` and prints a `[verified]`/`[WARNING]` receipt, so it can never mislabel (e.g. an Opus run as Fable). Works from inside Claude Code (strips nested env, OAuth-aware).
- **Self-healing**: codex `code_mode_host` auto-disabled when its host binary is missing (no more file-read hangs); doctor preflights per lane.
- **Real cost Tab**: per-generation OpenRouter cost read back from the provider (the harness's own number ran ~28x high); honest cash vs plan-limit columns.
- **Live model discovery** (`suggest`): cheap and free models available per platform right now, read from each live catalog.
- **Security posture**: single-key extraction from `~/.env` (never `set -a`), recursion-depth guard, escalation gating. repo-forensics audited (0 critical / 18 high / 1 medium, all triaged).

[0.1.0]: https://github.com/alexgreensh/outsourcerer/releases/tag/v0.1.0
