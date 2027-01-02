# Mission Control (`hub`)

One page that shows every project an orchestrator session is running: lanes, progress,
and the decisions waiting on you. Two ways to look at it.

## Choices since you last looked

Open **Choices since you last looked** under Home in local Mission Control.
You see up to eight cards. Choices you cannot undo come first, then open questions,
then other choices. The drawing lists what each card touches by project. Squares block
landing, including choices where nobody knows whether they can be undone.
Use **Next cards** or **Previous cards** to look through the queue.

An import notice blocks landing for the named job. You can still answer other cards.
Check `choice-pending` and `choice-inbox` under `~/.outsourcerer/jobs/<id>/`,
repair the request and reload.

Tap **Fine** on each choice you accept, or **Change it** and write up to 500
characters. Tap the same button again to clear your pick. **Send one reply**
saves only the choices you tapped on this page. Untouched cards and later
arrivals stay open. The next cards appear while the reply waits. You can send
another choice reply once the orchestrator records this one. Flagged choices
still need a person to resolve them. Expand **already flagged** to read them.

Questions show the reason and recommendation when supplied. Pick an option or **Write an answer**,
then use **Send answer** on that card.

If the connection drops or another tab replied, use **Check choices** before sending again.
The tab keeps notes for choices still open until you reload the browser.
Removing a restored flag keeps it off across reloads in the same tab when session storage is available.
If **hub/answers/choices.json** is unreadable, choose **Set damaged reply aside**.
The original stays beside it as `choices.json.damaged-<id>`. Check the list before replying again.
The background server shows **Sent. Waiting to be recorded.**
Use **Check choices** for the result. If the session is gone, use **Cancel pending reply**
and send again. A refusal or cancellation restores notes for choices still open.

One reply can wait at a time across projects. Before sending, refresh if the
server restarted or more than 128 distinct snapshots have been opened.
Saved replies survive restarts.

### For the orchestrator recording a reply

The first registered orchestrator running its own `supervise` receives the saved
reply. Resume with `outsourcerer hub answers --json` in that session. Verify the
person's intent independently. Anyone running as the same user can read the page key.
Only then run `outsourcerer hub answers --relay-choices REPLY_ID`. This passes the
saved token to `choice review --flags-stdin` with one `--answered ID` per tap.
The CLI checks one to eight distinct IDs against the original view after importing
withdrawals. If the view is stale, refresh and choose again. Standard input carries the full JSON
map of choice IDs to notes. The final `--said` argument carries up to 501 characters
of the newline-joined notes to detect truncation, or “Send one reply” without flags.
The CLI receipt keeps the first 500 characters. Each flag retains its full text.
After a 45 second timeout, check the page before retrying the same ID.
If cancellation succeeds, a delayed review cannot record that reply. If review
committed first, cancellation fails. Refresh to see the result.
If an earlier attempt committed, a retry checks its receipts before reporting refusal.
An answer already delivered still wakes the session if another file is busy.
The next wait retries only undelivered answers.

Open a door only in a personal terminal outside managed jobs, lanes and delegates.
The check guards against mistakes. An unsandboxed worker has your user rights.

## Main sessions

Use `outsourcerer fleet show --help` or `-h` for usage without contacting a session.
Use `fleet sent [NAME] --json` for a history array. An empty history prints a hint on stderr.
Without tmux, `fleet sent` shows saved history and leaves delivery states unchanged.
An empty `fleet ls` suggests how to open a session on stderr. The JSON view keeps its empty `items` array.

Use `fleet open` to start a named Claude session with your configured tools, normal
permission prompts and the same plan, cap and spend checks as `session start`.
Choose an exact, unique name. Use the printed tmux command to attach and answer
any startup prompt yourself, such as folder trust. The brief waits behind it and goes
in once the screen is free. Otherwise the launcher verifies that the brief landed.
Logins held back from workers are held back here too, including `SSH_AUTH_SOCK` and
`GH_TOKEN`. Allow the ones you want in `keycards.json`.

```sh
outsourcerer fleet open "🌱 Garden" --dir ./garden --brief HANDOVER.md -m opus
outsourcerer fleet open "Notes" --dir ./notes "Review yesterday's decisions." --as helper
outsourcerer fleet ls
outsourcerer fleet show "🌱 Garden" --json
outsourcerer fleet tell "🌱 Garden" "Summarize the open questions." --as helper
outsourcerer fleet sent "🌱 Garden"
outsourcerer fleet adopt "🌱 Garden"
outsourcerer fleet stop "🌱 Garden"
```

**Source and privacy.** Omit `--as` for a direct message. A named door must already
be open through `hub door open NAME`. The receiver sees the sender and that a door
relays assistant wording without granting personal approval. The secret check runs
before saving. The registry, fleet views and Mission Control lane data include
`main.name`, `main.opener`, `main.opened_at`, `main.purpose` (the first line) and
`main.state`. Keep sensitive details out of names and briefs. Use up to 120 characters
for a name, 24,000 for a brief or message, and 4,096 bytes for the brief's first line.
Use plain text with line breaks and without other terminal controls.

**Delivery.** `fleet tell` can also reach an independent Claude session when its
process start time, ancestry and foreground terminal prove the exact tmux pane.
An ordinary terminal window cannot be steered this way. Busy screens, menus,
permission requests and drafts wait in the composer queue. The heartbeat retries
the queue. Use `fleet supervise` to arm it after an opt-out or restart.
`fleet sent` without a name shows the local history across sessions, including the
full words. A message marked **not delivered** can have an unconfirmed landing.
Check its reason and the pane before resending. An interrupted send is never replayed.

The heartbeat keeps up to 200 finished messages per session for 14 days,
including damaged receipts. Queued and sending messages have no expiry.
`outsourcerer fleet ls` keeps open and opening sessions plus a history of
50 ended main sessions. A reused name keeps its latest opening within that
limit, even if an older session was marked gone later.

**Ownership and exit.** Only sessions created by `fleet open` can be adopted or
stopped. Adoption moves just that session. Stop requests `/exit` on an idle screen.
Busy or unsaved work requires a person at a local terminal to use `--force`, which
can discard work. A split session is refused even with force. A missing original
pane marks the session gone and retires queued messages. Reopen the same name for
a fresh session. Workers and jobs cannot control mains. These commands require
tmux. The Windows winpty broker lacks the pane identity checks.

## Artifact mode (inside Claude)

`hub export [--project <slug>]` prints the SCHEMA document (projects + generated_at)
built from live state: owners registry, job dirs, session registry, remote lanes,
done contracts, review verdicts. Nothing is invented — a field with no real source
is omitted. Decisions come from `$OSRC_HOME/hub/decisions/<slug>.json`; card fields
(name/tagline/themes/order/repo/status/pct/eta/flow/extraLinks) and per-lane
overrides (short/note/issues/theme) come from `$OSRC_HOME/hub/projects/<slug>.json`.
`extraLinks` entries are kept only when their `url` starts with `https://`.
Each project also carries `updatedAt` — the ISO time of its newest input file
(owner links, card, decisions). The page turns it into the stale alarm: a live
project untouched for 45+ minutes shows "not updated for N min"; a shipped one
never alarms.

The document also carries a top-level `limits` array — the rows behind the rail's
"Your plans" panel, built from L7's meter sources. A row exists only for a
lane detected for this user: installed AND logged in (the meter artifacts are
themselves login evidence; CLIs are probed with `command -v`, the OpenRouter key
with `OPENROUTER_API_KEY`/`~/.env`). Undetected lanes are simply absent. Gemini
CLI is retired and is never listed.

- `id`, `name` — the lane/window (`claude-5h`, `claude-weekly`, `claude`,
  `chatgpt-5h`, `chatgpt-weekly`, `chatgpt`, `devin`, `agy`, `openrouter`,
  `local`). `id` also drives the row's official harness mark through the page's
  `HICONS`/`HALIAS` (`chatgpt*` → OpenAI, `agy` → Antigravity).
- `state` — `ok` (<50% used), `low` (50–89), `wait` (>=90, the launch-gate
  threshold, with a published reset — "waiting for reset"), `out` (>=90 with no
  reset info), `unknown` (installed but no fresh reading; a stale or missing
  meter is always unknown, never presented as exhausted).
- `left` — human string, e.g. `60% left`, or a disposition like `paid per use`.
- `renews` — `HH:MM` within 36h, else `Fri HH:MM`, from the window's `resets_at`.
- `models` — which model ids draw on that lane.
- `cap` — the cap description when a source publishes one.
- `note` — honest caveat (e.g. "Last reading is stale — treated as not checked").
- `paid` — present and `true` only for per-use billing lanes (OpenRouter);
  the panel shows a `paid` tag on those rows.
- `order` — rail sort order. `updated` — `HH:MM` of the source reading.
- `source` — where the reading came from (`statusline`, `codex rollout`).

Sources, same precedence and freshness gates as L7: `$OSRC_HOME/rate-limits.json`
then `$HOME/.claude/token-optimizer/rate-limits.json` for the Claude windows
(dropped when the reading is over 10 minutes old), and L7's `_session_limits` /
`_codex_rate_limits` when `lib/limits.sh` is loaded for the ChatGPT windows
(`codexage` marks a stale reading — a floor, not a measurement — so the row goes
to `unknown`).

**Your plans** names low and exhausted plans first. Open the other plans to see their
remaining amounts, then open any plan for its windows and reset times. When a cap is set,
the page shows the percentage points still usable before that cap. On a phone, open
**Menu** to reach plans, projects and the theme switch.

`hub limits` prints only these rows
(`{generated_at, limits}`) without building the projects; `hub serve` polls it every `OSRC_HUB_LIMITS_SECS` (15).

Shipped projects fold away. Live work or a newer question brings a project back.
Newer stuck work can also reopen a project unless you marked it done yourself.

When L7's `osrc_limits_summary --json` (lib/spend.sh) is loaded it is the
preferred feed — recomputed on every export so each poll carries fresh rows.
Its ISO `updated` is mirrored into `updatedAt` and trimmed to `HH:MM` for
display. The built-in builder below is the fallback when spend.sh is absent.

## Home, Mark done, Refresh

**Home** shows your decisions, stuck work, changes since you left, live sessions and
projects. The first three questions appear with choices. Irreversible decisions come
first, then the newest questions. Age never closes a question. Choose an option or
write an answer, then press **Send answer**. **No longer needed** asks for confirmation
before sending those words as your answer. **Change** stays available until delivery.
A refused answer leaves your choice and note in place.

Open a project to see its last report, progress and current estimate. Expand a task to
read its model, branch and note or copy its Terminal command. Issues and PRs have
separate links when a repository is known. Browser Back and Forward restore your
place. A project can also be opened directly with `#<slug>`.

**Mark done** sits at the end of the project. Undo is available for 6 seconds.
A user mark is
`{status:"shipped", shippedAt, shippedBy:"user", prevStatus}`.
**Rule for every orchestrator and engine write: never change `status`, `shippedAt`,
`shippedBy` or `prevStatus` on a project whose `shippedBy` is `"user"`.** Read the doc
first and carry those four fields over; only the user's Move back clears them.
- Local mode: `POST /api/projects/<slug>/status` `{"status":"shipped"|"restore"}`
  (same `X-Hub-Token`, loopback Host and same-origin checks as `/api/answers`; the slug
  must pass the hub slug rule AND name a project in the current export, else 400/404).
  It writes `$OSRC_HOME/hub/status/<slug>.json`, which `hub export` merges LAST, so no
  card write in `hub/projects/<slug>.json` can undo it. `restore` writes
  `{restoredBy:"user", restoredAt, prevStatus, cardStatus, cardShippedAt}`, recording
  what the card said about shipping at click time. It holds through any number of card
  rewrites (heartbeats rewrite the whole card) and yields only when the card says
  something new about shipping: a different `status` or `shippedAt`. **Orchestrators
  that ship a project should set `shippedAt` in the card**, or a later genuine "shipped"
  can't be told apart from the one the user moved back. If the re-export after a click
  fails, the reply is still 200 with the override plus `export_error` (the click is
  saved; the next good export shows it).
  Every file the server writes (`hub/status/`, `hub/answers/`, `hub/cards/`, `hub/export.json`) goes
  through one symlink-safe writer: the folder must resolve to exactly
  `<OSRC_HOME>/hub[/sub]` (a symlinked folder is refused), the temp file is created
  exclusively with a random name (mode 600, folder 700), and a symlinked target is
  refused (409). The export never reads an override through a symlinked file or folder.
  Ids are matched with `fullmatch` (no trailing newline).
- Artifact mode: the page updates `projects/<slug>` itself with the fields above.

**Refresh** sits beside the last report time on the project page. Local mode calls
`POST /api/refresh` and says when the build has no newer activity. Artifact mode
writes `refresh/project--<id>` for the session's next five-minute check.

### On the phone (one artifact per user, `hub link`, `EVENT mc-sync`)

One permanent private claude.ai artifact per user is Mission Control on the phone; every
orchestrator in every session writes to that one and never makes a second.

- **The pin.** `$OSRC_HOME/hub/artifact-url` holds its URL (mode 600, symlinks refused). `hub link`
  prints it; `hub link <url>` pins it under a per-user lock and refuses a different URL while one
  is pinned (`--force` switches, `--clear` unpins; `hub link off` or `OSRC_MC_SYNC=0` turns phone
  sync off and keeps the pin, `hub link on` resumes). Only `https://claude.ai/artifact/<id>` and `https://claude.ai/code/artifact/<id>` links
  are accepted. `hub report` and `mc` print `Mission Control on your phone: <url>` when pinned.
- **The wake.** After each supervise tick's export (`lib/supervise.sh` `_sv_tick`,
  `lib/hub-phone.sh`), a session that owns lanes or has a card (an empty one keeps its plain
  `EVENT done all`) and whose tick wins the per-user lock compares the export with the
  last sync. Only when a doc really changed (clock fields such as `*At`, `*_at`, ages and `updated`
  stamps are ignored) and the last sync is older than `OSRC_MC_SYNC_MIN` (5) minutes does it write
  `$OSRC_HOME/hub/mc-sync/payload.json` and append `EVENT mc-sync phone` for that session, NEXT
  naming the payload and the URL. With nothing pinned it instead asks, at most once per
  `OSRC_MC_SYNC_CREATE_HOURS` (24), that one orchestrator create the artifact and `hub link` it.
- **The payload caps.** `{generated_at, full, projects:[changed docs], removed:[ids], limits|null, skipped}`.
  At most `OSRC_MC_SYNC_MAX_DOCS` (40) projects; a doc over `OSRC_MC_SYNC_DOC_MAX` (48000) bytes
  loses `history`, then lanes past 20, then its board, and finally becomes a stub
  `{id,name,status,pct,next,summary,truncated:true}`. `limits` is null when unchanged. Shipped
  projects leave the export after 7 days, so they arrive in `removed`. The first sync after a pin
  (or `--clear`) is `full`. Each payload carries a `sync` id. The baseline moves only when the
  orchestrator confirms it published, with `hub link synced <id>`: until then the tick writes the
  new baseline to `base.pending.json` and every later payload is diffed against the last confirmed
  one (`acked.json`), so it carries every unpublished change and `removed` id. A doc that an
  unconfirmed payload carried is sent again even when it changed back, because that payload may have
  been published without the confirmation. An unconfirmed payload with nothing
  new is not re-announced for `OSRC_MC_SYNC_RENAG_MIN` (30) minutes, then is announced once more.
  An ack naming an older id (a newer payload superseded it) is refused. An `acked.json` that does not
  parse is moved to `acked.json.corrupt` and that tick sends a full sync that says so.
- **The lock.** One `hub/mc-sync/lock` directory per user, born with an `owner` file (pid and a
  unique token). It is taken over only when its owner pid is dead, it has no owner and is older than
  2 minutes, or it is older than `OSRC_MC_LOCK_MAX_MIN` (30); the takeover renames it aside and
  checks it moved the owner it judged stale. Unlock removes it only while it still holds our token.

To publish it as an artifact (on `EVENT mc-sync`, or the first time), the orchestrator:

0. First time only: publish `lib/hub.html` (with its assets) as a private artifact, then
   `hub link <url>`. If `hub link` says another URL is already pinned, use that one and drop yours.
1. Reads the current artifact version first (`db` doc versions), for each doc it will touch.
2. Writes each payload doc as `projects/<id>` (merge, never replacing another session's doc), and
   `limits` only when the payload's `limits` is not null, every write with `if_version` of the
   version just read, in one batch, so a concurrent write is never clobbered. A lost race re-reads
   that doc and retries. Deletes `projects/<id>` for each `removed` id. A project doc with
   `shippedBy:"user"` keeps its status fields (rule above).
3. Reads `answers` and `refresh` on every heartbeat; after acting on a decision, marks
   it done; after re-reading a refresh target, deletes its `refresh/` doc.
4. Publishes every file in `lib/hub-assets` (fonts included) as `assets/<name>` next to the page
   when it publishes `hub.html` itself.
5. After the payload's writes all landed, runs `hub link synced <id>` (the id in the event's NEXT
   and the payload's `sync`). Without it the next payload re-sends these changes.

Answer docs are `<owner-session>--<decision-id>` with `{project: <owner-session>, choice, note, at}`.
The owner is the session that asked: on a card that merges several sessions (one project), each
decision carries its `owner`, and the answer is keyed by that owner, not by the card's id. An
orchestrator reads its answers under its own session id. `choice` may be
empty when the viewer typed their own answer in `note` (one of the two always carries text).
A half-typed answer survives every poll and re-render: the page keeps a per-decision draft
(choice, text, focus, caret) and holds re-renders during IME composition and an in-flight send.

## Reporting and who shows up (MC3)

- **Who is on the page.** A Claude session becomes an orchestrator the first time it uses Outsourcerer (starts a lane, runs `supervise`, `session`, `bg`, `lane`, `review`, `wait`...; or `hub report`). Those commands and the per-turn stop-guard hook touch `$OSRC_HOME/hub/seen/<sid>/.beat`; the project stays listed while a beat, a report or its transcript is newer than `OSRC_HUB_ACTIVE_MIN` (30) minutes, between lanes included. Lanes that left the registry stay listed as finished for `OSRC_HUB_ENDED_HOURS` (12). A session that never touched Outsourcerer never appears; `tap`, `brief`, `limits` and `hub export` never register anyone, and nor do delegates (`OUTSOURCERER_DEPTH` > 0).
- **`hub report`** (run from the orchestrator's own session; keyed by `CLAUDE_CODE_SESSION_ID`): `--status building|review|waiting|shipped`, `--pct 0-100`, `--eta "<text>"`, `--next "<one line>"`, `--name "<what a person calls it>"` (never a path, URL or id), `--ask "<question>" --why "<background>" --rec "<pick and why>" [--option "<choice>"]... [--when "<needed by>"] [--weight Critical|High|Medium|Low]` (adds open decision D<n>; refused without `--why`, and without `--rec` or two `--option`, because a bare one-liner is unreadable from outside the session), `--done-ask D<n>` as soon as it is answered anywhere (a project board, chat), or Mission Control keeps showing a ghost. Fields merge into `hub/projects/<sid>.json` / `hub/decisions/<sid>.json` with an atomic rename; text is cleaned to one line. Call it at milestones: start, each lane landed, review, waiting on you, shipped. `--board <file>` publishes the project board: `tasks[]` each with a human `short`, `status`, `pct`, `theme`, and who did it: `model` and `lane` (required; a track missing either keeps the card nagged and prints a warning), plus `issues`/`prs` (`"#80 #82"`, linked through the board's `repo`), `reviewer`, `branch`, `worktree`, `note`. Supervise's 10-min tick runs the stop guard's card check and logs `EVENT card` (target `card`, owner-scoped, once per `OSRC_CARD_STALE_MIN` window) so an orchestrator that rarely ends a turn still refreshes it.
- **Names.** A card's `--name` wins. Otherwise "<Project> · <title>": the project is the humanized repo or folder; the title is the transcript's last `custom-title` (/rename), else last `ai-title`, else last `agent-name` cleaned of `[cloud]`, `owner/` and id tokens, else the first prompt cut to ~6 words. Only the transcript tail is read.
- **Other sessions** (in the export only, the page does not list them). Other Claude Code sessions (not orchestrators, not lanes) that are working, waiting on you, or wrote their transcript within `OSRC_HUB_ACTIVE_MIN`, from the fleet's peer observation (`_fleet_cc_peer_observations`). Read-only: nothing attaches to or sends to them. Export field `also`; cached `OSRC_HUB_ALSO_TTL` (30) s under `hub serve`.
- **Renewals** read "in 4 days · Thu 19 Nov", "today · 18:40", "tomorrow · 09:10" (local time, 24h clock) in the page, the export and `lane summary`.

## Answer a question from any session

Run `outsourcerer hub waiting` to see local questions, oldest first. Use the
owner, ID and revision on the same row. A person at a terminal or a registered
orchestrator relaying a chat reply can answer. Workers, jobs and CI cannot.

```sh
outsourcerer hub waiting --json
outsourcerer hub answer writer D1 --revision "$rev" --choice "Wait" --said "Wait until Friday."
```

Set `rev` to the listed revision. Use `--note "Friday after lunch"` instead
of `--choice` for a free reply. Always quote the person's actual words in
`--said`. The registry identifies the relay. It cannot verify the quote.
Both the page and CLI check for secrets before clipping. They strip control
characters and keep up to 4,000 characters per field.

Mark a sensitive question when posting it. Use one of `irreversible`, `paid`
or `publish`. The CLI repeats the full marked question with the receipt.
**An answer alone never grants permission to spend, publish or take action.**

```sh
outsourcerer hub report --ask "Publish the minutes?" --risk publish \
  --why "The meeting notes include a draft that is still under review." \
  --rec "Wait for review." --option Publish --option Wait
outsourcerer supervise
outsourcerer hub answers --json
outsourcerer hub report --done-ask D1
```

Run these commands in the **asking session**. Supervise checks before each
refresh, even with no lanes. It prints `EVENT answer` and a `NEXT` line
with the reply as a comment. Read it as data. The shared log holds a receipt
without the words. Side watchers and `--all` cannot consume it.

**Saved, not yet seen** means the owner's waiter has yet to print the answer.
If the owner is gone, resume that session and run `outsourcerer supervise`.
A stop or crash before printing leaves the answer available for the next poll.
Delivery means a successful print, not proof that anyone read it. A crash
between printing and recording that print can cause a repeat.

Retrying the same reply changes nothing. Before delivery a correction replaces
the reply and keeps the old one in the same file's `history`. After delivery
ask the owner to repost the question for a new revision. A stale revision
shows the current question. A closed question refuses replies.

### Let your own chat assistant pass answers on

A chat assistant's background service is not a coding session, so its replies are
refused until you open a door for it. Run this once in a terminal:

```sh
outsourcerer hub door open my-assistant
```

The assistant then sets `OSRC_DOOR=my-assistant` when it runs `hub answer`. Answers
are recorded as `door.my-assistant`. Doors never work inside workers, jobs or CI.
A door is a permission, not a secret: any program running as you could use its name,
so the assistant must check who wrote each message. `hub door ls` lists open doors,
`hub door close my-assistant` shuts one.

### JSON for chat assistants

`hub waiting --json` returns an array ordered by `askedAt`, owner and ID.
It keeps sessions separate, omits snoozed questions and includes saved replies
awaiting delivery. Ask a person only about rows with `state` equal to `asked`.

```json
[
  {
    "project": "Team notes", "owner": "writer", "id": "D1",
    "revision": "82a7db3f4859414f9b45b3cc909c90e8",
    "question": "Publish the minutes?",
    "why": "The meeting notes include a draft that is still under review.",
    "recommendation": "Wait for review.", "options": ["Publish", "Wait"],
    "risk": "publish", "askedAt": "2026-12-29T10:15:00Z",
    "state": "asked", "session": "idle", "waiter": false
  }
]
```

`revision` is an opaque string even on a first question. `risk` is null
when unmarked. Missing text is empty, including unknown dates on old cards.
`options` is an array of strings. `session` is `alive`, `idle` or `gone`
from Mission Control's session evidence. `waiter` independently reports live
supervise coverage. `state` is `asked` or `answered` (saved, awaiting print).

`hub answers --json` returns only this session's delivered, unhandled replies,
oldest delivery first. Each object has `owner`, `id`, `revision`, `question`,
`risk`, `choice`, `note`, `said`, `relayed_by` (session ID, `terminal` or
`page`), `at` (save time) and `deliveredAt`. Times are ISO 8601 strings.
Reading keeps the reply available until `--done-ask` or a new revision.

## Question history, snooze and feedback

Open a question in Home or on the project page served by `outsourcerer hub serve`.
**Snooze or give feedback** leaves it unanswered. **Earlier versions** shows the
wording and answers that came before. On the command line, use the owner and ID
from the first command below.

```sh
outsourcerer hub cards list
outsourcerer hub cards snooze writer D1 2030-06-01T09:00:00-04:00
outsourcerer hub cards snooze writer D1 report
outsourcerer hub cards wake writer D1
outsourcerer hub cards feedback writer D1 "shorter"
outsourcerer hub cards preferences
```

**Repeats.** A new `hub report --ask` reuses the ID of an open question or one
closed within **5 minutes** in that session. Only filler words ("can I", "now",
"please") may differ: another name, place, number or a "not" makes it a separate
question, so one decision never hides another. A new revision needs its own answer, even for
identical text. Compare both the question and revision before using a saved answer.
For a merged project, the local page and `cards list` group similar questions
under the newest open copy. A snoozed copy keeps the group asleep until it
wakes. The raw `hub export` keeps every owner's record.

**Reminders.** Pick a local date and time or the author's next `hub report`,
with a **24-hour** fallback for the event. The CLI accepts ISO times, local
unless an offset is given. Snoozed questions stay in **Snoozed**, outside
the waiting count. Choose **Bring back now** to cancel. The page and CLI check
deadlines on read, even after a restart. Closing a question ends its reminder.

**Feedback.** Type up to **500 characters**, such as “explain”, “shorter” or
“less often”. The reporting session gets its writing preferences on each
`hub report` and can read them with `hub cards preferences`. Supervise sends
that owner a card event for unread feedback. The feedback itself stays in
`hub/cards/<owner>.json` alongside reminders and never answers a question.
The local page uses `POST /api/cards`. The separate hosted artifact has no
connection to this local endpoint.

## Reading a Mission Control export

The session decides, never the last report. `life` is `live` (a session or a running job is behind the card), `closed`
(its session ended less than a day ago), `left` (longer ago: listed under Shipped and ended, dropped after a week)
or empty when nothing is known about its session. Move back restarts the retention period (`OSRC_HUB_SHIPPED_DAYS`, default 7).
An ended card stays `closed` while a human approval waits, even behind a board.
When a new session starts after shipment, its card takes only its own workers. Each board keeps its job count.
A decision marked `ended` needs a known last sign of life at least a day ago. Missing history alone never ends it.
The first typed reply after the latest ask, confirmation or reminder starts a one-hour clock. Later messages
leave that clock alone. Once the hour passes, the decision is marked `talked`. Neither mark counts as waiting.
Shipping clears prompts open through the shipping time, even if another job starts. Move back undoes that cutoff.
A finished job counts as news only until its session
was active after the job ended. The rules live in `lib/hub_life.py`; `docs/STATE-MACHINES.md` maps them.

Use project `counts` for both the list and the totals. `decide`, `stuck` and `working`
describe decisions, stopped work and live sessions. Board progress uses a separate
count of displayed tracks. `total` sums `inProgress` (including review), `notStarted`
and `finished`. Stopped tasks shown separately do not count twice.

Each lane or waiting job carries `ask` (`owner` or `lead`), a short `why` and `since`
in epoch seconds. Movement falls back to the last report when no finer time exists.
Only a clear match gives an `also` session a `projectId`. A working session or live
lane sets `active`. A shipped project gets a `reopened` reason for live work or a
new owner question. Newer stuck work can also reopen a session shipment. Mark done
clears older stall alerts in the view and takes precedence over later stalls.

`etaSaid` is the report time in epoch seconds. `etaPast` becomes true after the
reported duration, or after 24 hours for an unreadable estimate. A known GitHub
origin supplies `repo` as `owner/name` on the project and its tracks.
Both export and `hub limits` give `usable` in percentage points. The tightest
measured window wins. A binding cap is numeric in `cap`, with the original
window rule in `capSpec`.

Finished decisions keep `answer` and `answeredAt` when known. `closedBy: "session"`
means no answer was recorded. Repeats with the same question collapse without
losing distinct choices. A refused answer returns `error` and a readable `reason`.

## Attention

Each export gives every lane one `attention` value, from signals it already has (the page counts open
questions itself). The order, most urgent first:

1. `approval`: the lane's screen holds a permission prompt.
2. `question`: the lane asks a question, or its job stopped as blocked and says why.
3. `proof`: the lane is stopped after its failed proof rounds.
4. `review`: the review of the lane has no readable verdict.
5. `stalled`: the lane stalled and the nudge did not help.
6. `limit`: the lane hit a usage limit.
7. `ready`: handed in, finished without a done marker, or unverified: nobody has checked it.
8. `failed`: the lane failed.
9. `working`: the lane is working.
10. `waiting`: nobody is on it: idle, queued, planned, parked, paused or blocked on something that is not you.
11. `finished`: done, merged or canceled.

Boards write statuses in their own words. Case never matters, and a word followed by a comma counts
("Merged, main green"), so `done`, `Landed` and `Checked and merged` are all finished. `error` and `timed out`
are failed, `stopped` is finished, "blocked by ..." and "waiting for ..." are `waiting`.

**Decide** counts open, readable owner questions and held approvals with text and an action.
Read-only prompts, snoozed questions, notes and answers already sent stay out of the count. Age alone
never closes a question. Answers match the owner, ID, question and revision; a new revision needs a new answer.

**Stuck** covers stalled work, limits, stopped checks, reviews without a verdict, failed work and runs
asking the launching session for help. **Working** requires live activity: a planned task alone cannot
make a project live. A job that a project's board does not name goes to its track, or into `jobsWaiting`
when no track names it, so it is never hidden. A project whose record cannot be read carries
`exportError` and says so.

Each lane also gets `attentionState`, the words `fleet ls` prints plus `waiting` (lib/attention.sh):
`needs-you` (actionable 1), `stuck` (other 1, 2 to 6, 8), `working` (9), `waiting` (10), and for 7 and 11 `done-verified` when a
passing proof ran real checks (method not none or review), the review said MERGE, or it merged, else
`done-unchecked`. `attention` stays as the reason.

**The state map.** One word travels from the job to the page, and each step has one owner:

| Step | Words | Owner |
|---|---|---|
| Job status on disk | launching, running, done, done?, blocked, failed, wedged, interrupted, canceled... | `lib/job_state.sh` |
| Lane category | working, waiting, idle, blocked, ready, done, merged, failed, canceled | `dcat` in `lib/hub-truth.sh` |
| What it asks of you | the 11 `attention` values above | `lattn` in `lib/hub-truth.sh` |
| Rollup | needs-you, stuck, working, waiting, done-verified, done-unchecked | `attn_hub` in `lib/attention.sh` |
| Group on the page | work, review, wait, failed, done | `stage()` in `lib/hub-assets/hub-work.js` |

Only `working` counts as an agent working now (`dnow`, `sessionsNow`). One track differs on purpose: one being
fixed after review is `working` in the export and stays with the reviews on the page.
`tests/test_hub_states.sh` runs every status word through both sides and fails when they disagree.

**Since you left** shows up to four changes after 30 minutes away. New questions,
failures and stalls come before completions. The summary stays in this browser
until you press **Got it**.

The tab counts the same questions as Home. Press `?` for keys and optional background
notifications, then Escape to close. Notifications contain project names only.
Outside text fields, `n` and `p` reach the next and previous questions, including
folded questions. Press `1` through `9` to choose and Enter on the focused card to
send after it has been steady on screen for a second.

## Local mode (any browser)

`outsourcerer hub serve [--port N] [--new-token]` runs the same page on
`127.0.0.1` only, behind a token in the URL, and opens it (`--no-open` /
`OSRC_HUB_NO_OPEN=1` to skip). The token is created once into
`$OSRC_HOME/hub/token` under a `0700` `hub/` dir: exactly 32 hex chars,
`0600` re-enforced on every start, short or padded contents re-minted, and a
symlinked file refused outright. It is reused on every later launch, so the
printed URL stays bookmarkable across restarts; `--new-token` is the only
rotation and kills old bookmarks. `GET /` itself is a static shell served
with no credential at all — a reload (the page strips `?t=` from the address
bar) or a bare link still renders, and with no token the page says to open
the link `hub serve` printed rather than polling into 403s. The default port
is fixed at `8788`; if it is
taken the server slides to the next free port (up to 8798) and prints a notice —
an explicit `--port` never slides.

The server re-exports at most every `OSRC_HUB_REFRESH_SECS` (default 30s), and
only when it is worth it: the export is skipped when no file under `jobs`,
`hub`, `owners`, `remote`, or `rate-limits.json` changed since the last run,
and the loop stops entirely once no page has polled for `OSRC_HUB_IDLE_SECS`
(default 5 minutes — an idle dashboard costs no CPU). The page polls every 15s.
Answers POST to `$OSRC_HOME/hub/answers/<owner-session>--<id>.json` (the session that asked the
decision, which on a merged card is not the card's slug) — the same files
artifact mode writes, so an orchestrator reading that directory sees local-mode
answers too.

Endpoints: `GET /api/projects`, `GET /api/answers`, `POST /api/answers`, `POST /api/cards`,
`POST /api/refresh`, `POST /api/projects/<slug>/status`. API routes and POSTs need the `X-Hub-Token` header plus a
loopback `Host` header (`127.0.0.1`/`localhost`/`[::1]`). `?t=` authenticates
nothing — the page's own script reads it into `sessionStorage` and sends it
back as the header, so the token never sits in an API URL, and it is stripped
from the address bar and from server logs. No
cookie is set or accepted. `hub serve` dies rather than run with a fallback
token if `/dev/urandom` is unreadable.

**Never looks dead (0.17, `lib/hub-assets/hub-alive.js`, `lib/mc_alive.sh`).** A strip at the top always
says whether the page is live: `Live · updated 12s ago`, or the reason a call failed with the age of the
last good data, or `Waiting for Mission Control (11s)` past 10 s, or `Not live: export failing since
14:05` (the hub answers but its exports fail: it sends `export_error` and `export_error_since`), or
`Starting: showing the last saved state` (a restarted hub serving its last `export.json`, `warming`),
or `Not live: this tab's key is from an older Mission Control`. In that last case the main pane explains it and carries a **Reopen** button, which
POSTs the tab's old key to `/reopen`. The hub keeps salted SHA-256 hashes of the keys it served in
`hub/keys.json` (0600, newest 5, a retired key is honoured for 12 hours, and only to a same-origin browser request) and answers with the current page
URL only for a key it retired; no key, an unknown key or the current key gets 403 and the "run outsourcerer
mc" text. `GET /reopen` is always 403. Only project reads affect the strip. A lost connection replaces the
headline with the time of the last snapshot and offers a retry. The hub writes `hub/serve.json` (pid, port) and stamps `hub/tab.seen` on every data call
with the current key. `session start`, a delegation or `fleet` prints the page's link in the terminal once per hub process
when no tab fetched data in 2 minutes, starting a hub (without a tab) if none runs. `OSRC_MC_AUTO_OPEN=1`
opens the browser instead, `OSRC_MC_AUTO_OPEN=0` does neither (never in CI or
over SSH, on Linux without a display, on macOS when the console user is someone else, from a delegate, or
under a HOME that is not the account's own). `mc` always opens it.

Local mode makes **zero third-party requests**: Poppins (latin) and Noto Sans
Hebrew are vendored as woff2 under `lib/hub-assets/fonts/` (provenance and OFL
texts in `SOURCES.md` there) and served token-free from `/assets/`; all icons
are inlined SVG (`ICONS`/`HICONS`); the GitHub star count is fetched in
artifact mode only.
The served page carries a strict CSP (`default-src 'self'`; the one inline
script is whitelisted by `sha256` hash, `style-src` keeps `'unsafe-inline'`
for `style=` attributes), `X-Content-Type-Options: nosniff`, and
`Referrer-Policy: no-referrer`,
and it renders fully with the network off. CJK stays on system fonts.

## Cleanup manifest, SAFE/ASK rules, disk gate (`cleanup`, lib/cleanup.sh)

For build folder lifetimes, see [Give a folder an end date](jobs-and-safety.md#give-a-folder-an-end-date).
`disk claim`, `disk check` and `disk release` leave the contents and this manifest alone.
The separate [disk sweep](jobs-and-safety.md#preview-and-enable-the-disk-sweep)
starts off. Preview it with `outsourcerer disk sweep`. A missing directory or
switch keeps it off. Existing settings survive upgrades. Confirm `disk sweep own`
to enable or return to automatic job output and allocated build folders.
Hand claims require typed `disk sweep on`. At normal free space a finished worktree needs seven
days and the same merged-lane proof as pressure reclaim. Its branch stays.

Use [disk scan](jobs-and-safety.md#see-disk-use-without-removing-anything) to
include watched projects and claims without changing the manifest. Mission
Control's `hub export` includes the `disk` line from `disk status` with free
space, measured gains this week, decisions waiting and fastest growth. Export
uses the last scan and a fresh free-space reading. It never starts a scan.

The manifest records what Outsourcerer leaves behind: jobs, background worktrees and branches,
fanouts, loops and autodetach logs, one line each in `$OSRC_HOME/created.jsonl`
(`{"path","kind","session","repo","ts"}`). `cleanup` with no target is a DRY RUN over that manifest:
each item gets a verdict, SAFE or ASK (with a reason), and directories also get their `du` size;
file entries such as autodetach `.log`/`.rc` are not sized and show `0KB`. `cleanup --apply` deletes SAFE
items only and logs each deletion to `$OSRC_HOME/cleanup.log`. `cleanup --ack` records that the user
has seen the current ASK list. `cleanup <job-id|fanout-gid> [--force]` keeps its old meaning: remove
that target's git worktree(s). Auto-isolated cloud-gate copies are not in the manifest: a run that
the gate moved into `$OSRC_HOME/isolated/<run-id>/` (receipt `worktree.json`) plus its repo worktree
at `<repo>/.outsourcerer/worktrees/<id>` on branch `outsourcerer/<id>` is invisible to `cleanup`
with no target and to the disk gate. Bring the delegate's edits back first (the cloud-gate banner
prints the `git diff ... | git apply` command), and only then remove it with `cleanup <id> --force`:
`--force` deletes the worktree and branch even with uncommitted or unmerged work, so use it only
after the result is saved or you have decided to discard it.

SAFE requires ALL of: owning session done or gone, older than 1h, no process has a file open under
it, path under the manifest's recorded root (the age and open-file checks do not apply to `branch`
entries, which instead need a valid branch name and a resolvable repo). Worktrees additionally need a
clean git status (untracked files count) and no ignored files other than a top-level
`node_modules`, `.venv` or `__pycache__`; a branch must not be checked out in any worktree;
a worktree's `git status` must succeed (a failing one is ASK, never "clean"); worktrees and branches
are SAFE only when a remote or a merged PR really holds their commits: a remote-tracking ref
(`refs/remotes/*`) contains the branch tip, or a merged PR's head is exactly that tip (a `gh pr list`
that does not answer within `OSRC_CLEANUP_GH_TIMEOUT`, 15s, proves nothing).
If only the branch's own remote-tracking ref contains the tip, `git ls-remote`
must confirm the exact commit within the same timeout. Another local branch or
a tag is not enough, because it can be deleted the same way. The open-file check needs proof that
`lsof` ran; when it cannot be proven (no `lsof`, a timeout, an unwritable `$OSRC_HOME`) the item is
ASK. `cleanup <id>`, which the user types for one lane, refuses a branch whose tip no other ref at
all (branch, remote or tag) holds without `--force`, and also refuses a worktree whose live `HEAD` is
not the recorded branch (for example detached after its branch was deleted). Fanout entries need
every member finished. A loop requires `success` and a collected result at any age.
Jobs and autodetach logs require a collected result after a clean finish.
Other finishes keep their evidence for 3 days. `gc` also keeps open jobs and
uncollected results at any age. Anything failing a check is ASK, shown, never
deleted; `lib/cleanup.sh` is the authority when this summary and the code disagree.

Disk gate (full rules: `jobs-and-safety.md`, "Disk pressure policy"): the launch floor scales with
the disk, max(10GB, 5% of the volume holding `$OSRC_HOME`, capped at a quarter of a small volume),
unless `OSRC_DISK_MIN_GB` (env for one command, else `$OSRC_HOME/disk-policy/settings`) sets it. Below it, new lane launches
(`bg`, routed delegations, `session start`, `session model`, `session control relaunch`, `session
effort`) are refused unless there are ASK items and the current ASK list has been acknowledged
(`cleanup --ack`), or the command carries the one-use code the refusal printed
(`OSRC_DISK_OK=<code> <same command>`). Under the critical floor (0.5% of the volume, 1 to 4GB)
nothing launches, not even with an ack or a code; a free-space reading that cannot be read also
refuses (only the one-use code admits). While lanes run, a separate pause floor SIGSTOPs them
instead of letting them fill the disk. The gate decides from a live scan of the manifest, never from
`cleanup/state.json`: it still tries to refresh that file for the tick and other readers, but a
failed write (disk full, unwritable directory) changes nothing, and the ack must match the ASK
hash of the list as it is now. Any failed scan (including no `jq`) refuses with "the cleanup scan did not finish". With no ASK items it still refuses, and says whether SAFE items can be applied or the
space is held outside Outsourcerer. `OSRC_DISK_MIN_GB=0` in the settings file turns the launch
floor off; the critical floor stays.

When lanes clean up: a finished lane's worktree and branch are never deleted on its own finish.
They go (1) automatically, only while free space is under the pause floor: the disk monitor
reclaims up to `OSRC_DISK_RECLAIM_MAX` (10) lanes per pressure episode that are proven merged and
clean; (2) on `cleanup --apply`, every SAFE item; (3) for one lane, `cleanup <id>`. Remote lanes'
branches are never deleted here: `cleanup` prints the exact `git push --delete` command, and `lane
rm` untracks the lane.

## Hub export: the `team` field (L12)

`outsourcerer hub export` (L9's Mission Control surface) embeds the team score in each project
document under the key `team`. The schema is the project document in
`sessions/2026-11-13-autonomy/hub/SCHEMA.md` — project objects are extensible, `team` is an
optional object, absent when the scope has no lanes.

### Shape

`_osrc_team_export_json <scope>` (lib/lanemsg.sh) produces exactly the object `team score --json`
emits per scope:

```json
{
  "scope": "fleet:<sid> | plan:<name> | lane:<id>",
  "lanes": [{"id": "…", "kind": "task|job|remote|session", "state": "…",
             "handed_in": true, "run_id": "…",
             "sha": "…", "tests_passed": 12, "tests_total": 12,
             "tokens_spent": 4200}],
  "tests":  {"passed": 34, "unknown": 0, "pending": 1},
  "tokens": {"spent": 41200, "unknown": 0, "budgeted": 80000},
  "lambda": 0.25,
  "penalty": 0.1287,          // null when budgeted is null/0 or any lane's spend unknown
  "score": 33.87,             // null whenever any input is missing — never fabricated
  "missing": ["budget:fleet:x not declared", "tokens:t2", "tests:t3"]
}
```

Contract: `score`/`penalty` are `null` (and `missing` names the gap) whenever a part is unknown —
an absent budget or an unmeasured lane is reported, never zeroed.

### Integration (one line in `_osrc_hub_build_project`)

```bash
# L12: embed the team score when the lane-messages lib is loaded and the scope has lanes.
local _team; _team="$(type _osrc_team_export_json >/dev/null 2>&1 && _osrc_team_export_json "fleet:${owner:-$sid}" 2>/dev/null || _osrc_team_export_json "plan:${plan:-}" 2>/dev/null)"
… + (if "${_team:-}" == "" then {} else {team: ($_team | fromjson)} end)
```

`type` guard keeps hub working when lanemsg.sh is absent; the `|| plan:` fallthrough covers
fleet-less plan runs. Hub layout/visuals are L9's — this doc specifies only the data field.

## Exports on a busy machine

One export of each kind (the whole page, or one project) runs at a time per state home and version; a second
caller waits and prints the same result.

| Setting | Default | What it does |
|---|---|---|
| `OSRC_HUB_EXPORT_WAIT` | 180 s (supervise tick: 20 s) | How long a caller waits. Then it exits 75 with no data and never starts a second export. Try again later. |
| `OSRC_HUB_EXPORT_MAX` | 600 s | An export over this is ended with all its child processes. |
| `OSRC_HUB_EXPORT_REUSE` | off (supervise tick: a fifth of its interval) | Accept a finished export up to this many seconds old. |

A killed caller's export ends within seconds, and so does the export of a killed server. Other `hub export`
lines in `ps` can be its short detached workers (screen reads, plan limits, project history); each kind runs one
at a time. The server rests twice as long as an export took before the next one (10 min at most), a page request
starts one only when it can finish inside the request, and a page that finds the turn taken keeps its last good
copy. It reports a failure when an export fails, or after 15 min without a turn.

**Two installed versions share one server.** Only a strictly newer version replaces a running server; an equal or
newer one is reused (`lib/mc_alive.sh`). The server is started with `--state-home`, which 0.19 does not know, so
an older session finds the server through its token and never stops it.

**Runs nobody owns** share one card: all that run or, however old, wait on a person, plus the newest `OSRC_HUB_UNOWNED_ENDED`
(20) that ended in the last day. The rest are a number in its tagline.

## Background checks

The live strip and `outsourcerer brief` show up to five failed or overdue checks.
A healthy, disabled or stopped check adds no text. A missing owner or unknown boot
also stays quiet. Mission Control releases its lock on exit, including Ctrl-C and
SIGTERM. A crash can look like a clean exit and go unreported.

Read `$OSRC_HOME/heartbeat/check-<name>.json` or a plan's `quiet.json` for the
last start, finish, result, interval, time limit, boot and count. A missing finish
means the run has yet to report completion. Starting another pass does not extend
the deadline. Allow the interval plus the time limit after the last completion,
owner restart or boot, whichever came last. Sleep does not count against a run.
The heartbeat names failed steps together. Busy exports and fleet locks can wait
until the next pass. Reading a receipt never triggers a retry.
