# Remote lanes and the single-reviewer queue

For work that runs somewhere outsourcerer cannot attach to: Claude cloud sessions, Devin `--cloud`,
any CI or worker that pushes a branch. Code: `scripts/lib/remote.sh` (lanes) and `scripts/lib/review.sh`
(queue). State lives under `$OSRC_HOME/remote/` and `$OSRC_HOME/review/`.

## Remote lanes

```
lane add <id> --branch <remote-branch> [--repo owner/name|path|url] [--ready MARKER] [--base BR]
         [--brief FILE] [--done-when check:"CMD"]
lane ls | show <id> | poll [id] | rm <id> | events
```

- **READY** (one rule, the same as the done contract's `branch:<b>@<marker>`): the marker word is at the
  START or END of the tip commit's SUBJECT line and is not negated by "not" (`READY: done`,
  `fix tests READY` count; `docs: explain the READY marker`, `wip: not READY` and a body-only READY do
  not). Or the tip commit ADDED or CHANGED a root file `READY` / `<id>.READY`; a file committed
  earlier does not count, so WIP pushes after a review are not READY. `--ready SHIPPED` swaps the
  word. A push that is not READY is progress: no event, but it resets the stall clock.
- **Polling** normally reads one branch per lane (`git ls-remote`, or one
  `gh api repos/o/n/commits/<branch>` for `owner/name`), at most every `OSRC_REMOTE_POLL_SECS` (60).
  A moved head costs a branch fetch into `remote/<id>.git` (git transport only). Every network call is
  killed after `OSRC_NET_TIMEOUT` (20 s), so a hung connection cannot stall `osrc_remote_events`.
- **GitHub background polls share one allowance per host and sign-in.** The watcher
  spreads calls over the time to reset, keeps the last 1% (rounded up, at least one)
  for manual reads and serves waiting lanes in order. `lane poll <id>` can use the
  reserve. GitHub's own limits still apply. Branch discovery, tree and RESULT reads
  also count. A removed lane leaves the queue, as does an inactive waiter after
  five minutes or two poll intervals, whichever is longer.
  A hashed key under `$OSRC_HOME/github-allowance/` identifies the local gh login
  or environment credential. A free `gh api rate_limit` call refreshes the reading
  after five minutes or at reset. The probe takes at most three seconds. On failure
  it retries after a minute. With no prior reading one lane can still report errors.
- `lane add` registers the lane in the shared owner registry (`_owner_record`), so the stop-guard can
  see it. `osrc_remote_state <id>` prints `live|ready|done|failed|gone` from cache, no network.
  Adding, removing and polling a lane share one lock. A busy add or remove can be retried.
  Reusing the name starts a new registration, even on the same commit. Its checks, base pin,
  proof and failed rounds start fresh.
- **Done contract**: `--done-when check:"<cmd>"` runs on the READY sha in a throwaway worktree
  (`OSRC_CHECK_TIMEOUT`, 900s) **in the background**: events never wait for it. While it runs the lane
  reads `live` (`lane show` has `check.state=running`); the next poll collects the result. Pass
  enqueues; fail, or a runner that died without a result, means `EVENT failed` and no review is spent.
  Use `lane show` to find `check.log`. The checkout, log and result each include `check.run` under
  `remote/checks/<id>/`. A retired check cannot replace the current result.
  **The command executes code pushed by the remote lane, on this machine, with your own rights and no
  sandbox.** Only set it on lanes whose branch you would run locally.
- **Failure is loud**: a poll that fails emits `EVENT poll-failed <id> <reason>` with a NEXT naming the
  fix, once per reason per failure episode: `gh` auth failure, rate limit or a lost working directory
  on the first poll, other errors after `OSRC_REMOTE_ERR_MAX` (5) in a row. `lane ls` and Mission
  Control show the lane as "can't check" with the reason. A deleted branch the lane once had is `EVENT failed`,
  unless its head is known to have merged. Local ancestry in the configured base counts even
  without a review. For an approved squash merge, the cached merged PR must match the repo,
  branch, full head SHA and destination branch. Older caches need a refresh to supply these fields.
- Pollers never run git from the inherited folder: `supervise` moves to `$OSRC_HOME` at start, and the
  poll, events, review and hub entry points move there when the current folder was deleted.
- `stalled`: no push for `OSRC_REMOTE_STALL` minutes (90) while the lane is live and its last poll
  succeeded (stale data is "can't check", never stalled).
- `failed ... never started`: a lane that never pushed its branch within `OSRC_REMOTE_NEVER_START` minutes (45), reported once. Until then a missing branch (gh HTTP 404/422) is "starting", not an error. `lane ls` shows `starting` / `stale` from evidence (age, push), not the cached `live`.

### Linux cloud lanes test under bash 3.2

macOS runs `/bin/bash` 3.2.57 with TMPDIR under `/var -> /private/var`. A Linux lane with bash 5
and a plain `/tmp` misses both, so a cloud lane that runs the suites must use this mode:

```
bash scripts/ci/build-bash32.sh /opt/bash32        # once per container; repo root
OSRC_TEST_BASH=/opt/bash32/bin/bash bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/conformance.sh
```

- `scripts/ci/build-bash32.sh <prefix>` downloads bash-3.2.57 from ftp.gnu.org, checks it against
  the SHA-256 pinned in the script (no environment override), then builds into `<prefix>`. It fails
  closed: a missing tool (hash tool, C compiler, tar, gzip, make, curl/wget) exits 3, a failed
  download 4, a hash mismatch 5 (nothing is extracted), a failed build 6, a binary that is not
  3.2.57 exits 7. `OSRC_BASH32_TARBALL=<file>` uses a local copy (still hash-checked);
  `OSRC_BASH32_URL` names a mirror; `OSRC_BASH32_CONFIGURE_ARGS` passes e.g. `--build=<triplet>`
  where the 2014 `config.guess` does not know the host.
- `OSRC_TEST_BASH=/abs/path/to/bash` (conformance.sh): every suite is launched with that bash, and a
  `bash` shim first on PATH sends nested `bash ...` calls and `#!/usr/bin/env bash` scripts to it.
  Scripts that name `/bin/bash` directly are not switched. A relative, missing or non-bash path
  fails the gate before any suite runs. Unset: unchanged behaviour.
- In that mode TMPDIR is a symlink to a real directory, so each suite's OSRC_HOME and scratch
  files sit behind a symlink as on a Mac; `tests/lib_scratch.sh` keeps the link
  (`OSRC_TEST_TMPDIR_LINK=1`). `OSRC_TEST_TMPDIR_LINK=0` keeps the interpreter switch only.
- `OSRC_CONFORMANCE_SUITES="test_a test_b"` runs only those suites (an unknown name fails the gate).
  `tests/test_bash_mode.sh` proves the switch: it runs the gate with a wrapper interpreter that
  logs each call and checks the suite and its nested `bash` calls went through it.

## Review queue (one reviewer, one item in flight)

For a design review, start a fresh reviewer with the browser tools and required design skills available at launch, or provide screenshots captured beforehand. Keep the same design checks and evidence in either case.

```
review reviewer <tmux-session> [--replace]   set THE reviewer (refuses a second live one)
review queue add <lane-or-branch> [--brief F] | queue ls
review next [--force] [--final]    send the oldest queued item as ONE line pointing at a generated brief
review show|ack|requeue|drop|sendback <item> | rotate | events
```

- READY lanes auto-enqueue, deduped by lane + head sha. Item id is `<lane>-<sha7>`.
- `outsourcerer review next` and the brief show the same family comparison as `review queue ls`
  and the Mission Control lane note. Each item stores `builder_family`, `reviewer_family` and
  `review_family` (`independent`, `same family` or `unknown`). The builder is captured for the
  queued commit. A manual branch must match one job's branch and full commit. The reviewer
  is checked again at send time. An untracked session, unspecified hosted default or
  missing job evidence can leave the comparison unknown.
- When the builder is known and independence isn't confirmed, the line suggests an exact
  `session start` command if another eligible family is available. Only the operator runs it.
  Stop the previous reviewer before registering the new name with `outsourcerer review reviewer <name>`.
  The comparison never blocks sending or changes a verdict. Set `OSRC_REVIEW_OTHER_FAMILY=0`
  to suppress suggestions and disable [automatic plan selection](factory-flow-cli.md#give-the-reviewer-a-different-model-family).
- `review requeue <item>` on an in-flight item is refused while the reviewer is working or inside the
  send grace (it would be sent twice); `--force` overrides.
- `review next` sends only to an idle reviewer (`osrc_screen_state` when L3 lands, otherwise a
  conservative pane reader that needs an empty composer and no spinner; L3's `composer` counts as idle only
  when its evidence says "no turn yet", never when the composer holds unsent text), never with another item in
  flight. The brief is `review/<item>.md`; the reviewer writes `review/<item>.VERDICT`. Its first line
  is the stated verdict, exactly `VERDICT: MERGE`, `VERDICT: CHANGES must-fix=<n> nit=<n> pre-existing=<n>`
  or `VERDICT: BLOCK`; findings go below under `## Must-fix`, `## Nits`, `## Pre-existing`.
- **Verdict contract**: each item records `sha_at_ready`, `sha_reviewed`, `verdict`, `findings` (path).
  A push after READY supersedes a queued review of the old sha and marks an in-flight or finished one
  `stale`; the new READY head is enqueued as a re-review. A stale MERGE never makes the lane `done`.
- Re-review briefs compare against the last reviewed commit and turn its findings into a checklist.
  Lane reports should add a `## Round <number>` section for each round; when available, only the
  latest round is included. Use `review next --final` for the final merge review, which requests the
  full base-to-head diff as well as the checklist. An incremental MERGE automatically queues a
  full-diff round on that same head. Only a MERGE from a recorded full-diff round can finish the lane.
  After CHANGES the lane reads `live` again and its stall clock starts at the verdict, so a lane that
  was sent findings and went silent raises `stalled`.
- `lane rm` deletes the lane's event stamps, review items and scratch files, so re-adding the same id
  announces and queues a still-READY head again. Backstop: a READY lane with no queued, in-flight or
  finished item for its head raises `EVENT unreviewed` with the fix as NEXT.
  Set `OSRC_REVIEW_REREVIEW_ANY=1` to re-review on any push, not only READY ones.
- **Send-back** for lanes that cannot receive `session send`: `review sendback <item>` writes
  `review/REVIEW-<lane>-<sha7>.md` and prints a relay message. Chosen over pushing a `review/<lane>` ref
  because a push is outward-facing and needs write access to a branch the lane may own or protect.
- **Rotation**: after `OSRC_REVIEW_ROTATE_K` reviews (2) or a footer context bar over
  `OSRC_REVIEW_CTX_MAX` percent (35), `review next` refuses and `review rotate` prints the steps for a
  fresh reviewer. A managed reviewer idle with an empty queue for `OSRC_REVIEW_IDLE_MIN` minutes (50)
  is stopped and retired. `review reviewer <new> --replace` resets the counters.
- Start a fresh Claude reviewer with `OSRC_LEAN_LAUNCH=1`: it retains `CLAUDE.md`, skips `--bare`,
  and loads no MCP servers unless `OSRC_LEAN_MCP_CONFIG` names a config with the required servers.
  Installed plugins and skills are still inherited.
- Nothing merges automatically.

## Repeated findings

Each open Must-fix or Nit item from a changes verdict creates a guard in **observe**
mode. Failed factory reviews use the reviewed commits, falling back to the task attempt. Replaying
a verdict, checked items and Pre-existing notes do not count. A leading `path:line:` can change.

Run `outsourcerer rules list` to see the finding, source under OSRC_HOME, literal checked
on added lines, scan count, hits and last hit in UTC. A match counts once per scan.
After **30 scans and 30 days** from the first scan without a hit, an observing guard
retires. Enforced guards only get a suggestion. Built-in guards are unaffected.
Use `outsourcerer rules observe ID` to resume a retired guard with fresh counters.
Another report of the finding also restarts observation with fresh counts.
Changing the literal resets its counts. A match found during retirement keeps the guard active.

Mistakes start **open**. From the project checkout, confirm a fix in a local terminal with
`outsourcerer rules fix ID COMMIT guard` or `outsourcerer rules fix ID COMMIT tests/test_case.py`.
Use a local commit hash (at least 7 characters) and either a live guard or a test path
from the repository root. The commit must add or change that regular test file.
For a merge, the comparison uses its first parent.
A finding commit or its ancestor cannot serve as proof. The command does not run
the test. Confirm that it catches this mistake. The rule keeps each commit, check, local
account and UTC time. Marking it **fixed** leaves guard mode and counters alone.

A new review finding marks a mistake **returned** only if the fix commit is an
ancestor of the reviewed commit. Reviews use the exact local repository path,
including a bare repository's `.git` suffix, or a recorded checkout whose origin
matches the project. Open guards record HEAD without checking history.
For fixed or returned mistakes, the matching line must still be there at HEAD and
Git must name the commit that added it. That commit must be inside the checked range,
come after the fix and not be a merge. The file must also hold more copies of the line
than it did at the fix, so undoing an edit adds no return.
Each scan remembers the commits it counted and adds one return per mistake.

The scan allows five seconds in total. Retry with a narrower range if needed. For fixed and returned
mistakes, `rules list` shows **cannot tell** when time runs out,
the base is missing, Git fails or a hit lacks proof,
including uncommitted edits, missing checkouts and squashes that omit the fix.
The next plain `plan show` or
`task show` in any linked checkout of this project mentions each
returned mistake once. `rules list` keeps returned mistakes first by return count,
then open, then fixed. If the guard just repeats a note, add a check in code.

`outsourcerer rules list --risk-report` counts questions with risk words among saved
task holds without a risk label, including answered holds. It checks the title,
question, default and options. This snapshot can include
ordinary coding questions. Words alone never require a person. An explicit risk
or an interrupted risk setup requires a confirmed personal answer.

The first backtick span supplies the literal, or the whole finding if there is no span. For
example, a finding of “Avoid `traceDebug()` in this module” checks for `traceDebug()`.
No review text runs as code or as a regular expression.

1. While observing, refine the check with `outsourcerer rules literal ID "traceDebug("`.
2. Try `outsourcerer guards run --base main`. Matches appear under `review-rules`. Even
   `--mode enforce` cannot promote an observing rule.
3. Run `outsourcerer rules enforce ID` and confirm the ID in your local terminal to block
   matches under the normal guard policy. `outsourcerer rules observe ID` turns blocking off.
4. `outsourcerer rules delete ID` forgets the guard and ignores repeats for 30 days.

## Repo guards (`guards run`, lib/guards.sh)

Run inside a lane worktree before READY: `outsourcerer guards run --base <branch the lane merges into> [--mode off|observe|enforce] [--json] [--allow "<reason>"]`. Always pin `--base`: a base naming HEAD or the checked-out branch is refused (exit 2), since its guards would come from the lane. Every guard sees one diff (merge-base of the base and HEAD against the working tree, plus untracked files), taken with `--text --no-textconv --no-renames` so `.gitattributes` cannot hide a file and a rename shows both paths. Guards and their config come from the BASE ref, never the lane: a diff touching `.outsourcerer/guards/`, `.outsourcerer/guards.conf`, any `.gitattributes`, `.file-size-allow` or `scripts/check_file_size.py` is reported as `guards_changed` for the reviewer and the lane's copy never runs.

- Built-ins: `slop` (narration and excuse comments, new `*.md` outside the allowlist; regex only, zero model calls; default **enforce**), `slop-inflation` (comment-heavy hunks; default **observe**), `file-size` (the base copy of `scripts/check_file_size.py` with the base `.file-size-allow`, over committed and uncommitted files; default observe) and `honesty` (reward-hacking findings H01-H15 with evidence, per-ID modes `honesty.Hxx = ...`, answered by `HONESTY Hxx <file>: <reason>` in a lane commit body; default observe, H12, H13 and H15 enforce, H01 and H07 retired; also run at a lane's first commit and against the RESULT at hand-in; every finding sets `reviewer_required`; `references/honesty.md`). A repo adds guards in `.outsourcerer/guards/` as `*.sh`, `*.py` or a `#!` file; each exits non-zero with `WHAT:` and `FIX:` lines. Anything else there (`slop.allow`) is data.
- Modes: `--mode` > `<guard> = off|observe|enforce` in `.outsourcerer/guards.conf` > `default = ...` there (built-ins included, so a repo can soften slop or harden file-size) > the built-in's default (slop enforce, slop-inflation observe, file-size observe) > observe. Slop keys: `slop.md_allow` (`dir/` = at the repo root, other entries are globs), `slop.comment_min`, `slop.skip`; per-path exceptions in `.outsourcerer/guards/slop.allow`, one `<glob> [class]  # reason` per line. Observe failures go to `$OSRC_HOME/guard-state/observe.log` and the run passes. Enforce exits 1.
- Never strands work: `--allow "<reason>"` passes a block. Blocks are counted per distinct diff (rerunning an unchanged diff stays blocked and is not counted); after 2 counted blocks the next new diff passes as "allowed after 2 blocks". Both land in `$OSRC_HOME/guard-state/allowed.log` and set `allowed` and `reviewer_required` in the JSON.
- `--json` prints one object: `{mode, passed, failed:[{guard, mode, what:[...], fix, findings?}], guards_changed, guards_changed_paths, allowed, reviewer_required, reviewer_reasons, ran, skipped, base, base_sha, lane, elapsed_s}`. `passed` is the gate verdict (exit 0); `reviewer_required` means a person must look even though it passed. Feed `what` and `fix` straight into the retry brief.
- Committing guards: Outsourcerer's `.git/info/exclude` block ignores `.outsourcerer/*` (worktrees, lane state) but carves out `guards/`, `guards.conf` and `verify`, so these commit with a plain `git add`; it migrates the old single `/.outsourcerer/` line on first use. A tracked `.gitignore` entry `.outsourcerer/` (directory form) defeats the carve-out; use `.outsourcerer/*` there.

## Review the first week of proof

Run `outsourcerer proof report` for the last seven days. The report shows the exact
hand-ins enforcement would have stopped, why, and which flags still need a decision.
The first week starts with the first observation. Observation stays on after day seven.
It never turns on enforcement, sends work back, runs an extra test command or spends
a retry. Existing task contracts, remote READY checks and explicit proof gates still apply.

From outside a lane, use the ID printed next to a flag to classify it.

```sh
outsourcerer proof mark 12 false-alarm
outsourcerer proof mark 13 real
outsourcerer proof mark 13 unreviewed
outsourcerer proof report --days 14 --json
```

The false-alarm percentage is false alarms divided by reviewed flags. It stays
unknown until someone reviews a flag. A later pass never labels an earlier failure.
The JSON lists each distinct result by task or lane, job, stage, base and commit.
Repeated polls with the same result count once. New results keep the previous evidence.
Ship evaluations (including forced completions), successful session finish contracts,
READY and local hand-ins enter the denominator. Intermediate pushes, standalone runs,
aborted workers and unsuccessful background probes stay in the JSON for diagnosis.

The observer reuses recorded check exits. It flags missing checks, stale or dirty
proof, failures, guard findings and incident misses. A marker alone provides no test evidence.
History lives in `$OSRC_HOME/proof/observations.sqlite3` on the observing machine,
separate from the lane gate. It stores results and rule definitions, without command
text or logs. Use `proof show` or the task's `evidence.json` for the original output.

### Turn a missed regression into a check

Commit a rule to `.outsourcerer/guards/.proof-checks.json` on the base branch.
Only lanes pinned to a base containing it see it. The file is a JSON list of at most
20 rules with three printable fields each (up to 300 characters).

```json
[
  {"trigger":"src/cart/*","check":"changed:tests/cart/*","incident":"Discount applied twice"},
  {"trigger":"src/parser.py","check":"contains:tests/parser.py:test_empty_input","incident":"Empty input crashed the parser"}
]
```

The trigger matches changed paths, including deletions, from the merge base to the
exact head. Globs are case-sensitive and `*` spans directories. `changed:` requires
a matching change other than a deletion. `contains:` looks for literal text in a
regular UTF-8 file at the head. The rule file and inspected files may each be up
to 256 KiB. Rules never run shell commands. Malformed rules flag the observation.

After **30 distinct hand-in commits and 30 days** without a miss, the observer retires a rule
locally and lists it in the report. Unmatched commits count. A rule that caught a miss
stays active. A new commit changing the list starts a new count. Retirement leaves the
base branch untouched. For older history the 30 days start at migration.

## Explicit proof and READY (lib/proof.sh)

```
proof run [--lane ID] [--dir DIR] [--base REF] [--cmd "<check>"]... [--method none|review --reason R] [--no-detect] [--json]
proof show <lane> [--json] | stamp <lane> | check <lane> [sha] | sendback <lane> | reset <lane> | require [on|off]
proof base <lane> [--dir DIR] [REF|SHA]      show or pin the lane's base sha
```

- The base is a sha pinned once per lane (`proof/<lane>/base.json`). In a Git checkout,
  `session start` pins the lane's start HEAD (`lane-start`), a remote lane pins the fetched base at its first READY, `proof base` pins it by
  hand. Verify, `guards run --base <sha>` and the checks-changed diff all use it, so the base moving
  under a running lane changes nothing, and a lane working on main with no remote is judged against
  main's tip when it started. `proof.json` records `base` (the ref) and `base_sha`. Without a pin,
  the first `proof run` pins the base ref unless it is the checkout's own branch; then it prints the
  `proof base` command and the guards report an error (not charged as a round), never a guess.
  Inside a lane session the pin never moves: no plain `proof run`, branch change or worktree change
  clears or replaces it, and `--base` is ignored with a one-line notice (the pinned base is used). A
  branch or worktree mismatch, or no pin, exits 4, prints the one fixing command
  (`proof base <lane> --dir <top> <sha>`, itself refused inside a lane, as is `proof reset`) and writes
  `proof/<lane>/blocked.json`, which `osrc_proof_events` (polled through `osrc_remote_events`) turns into
  EVENT `question` with that command as NEXT. `session stop` and every new `session start` end the old
  pin: a reused lane name never adopts it, and a lane start re-pins unless the checkout continues the
  old lane (same branch, and it still contains the work the old lane had committed when it ended).
  A branch the lane creates after session start, on top of the pinned sha and with no commits left on
  the start branch, is adopted once. Outside a lane, a lane name reused in another worktree or on
  another branch is a new lane: its old pin, rounds and proof are cleared. Unpinned, a `--base` naming
  the lane's own history (`HEAD~1`, `<branch>^`, a lane-only sha, or a tag the lane made on it) is
  refused and the branch's creation point is pinned as `lane-start`.
- Checks always run: the base verify and the done contract's `check:` run on every `proof run`;
  `--cmd` only adds. `--method none|review` is refused when either exists, still runs the guards,
  always needs a reviewer, and never resets the failed-round count. A diff touching `.outsourcerer/`
  needs a reviewer too. Untracked files (outside .gitignore) fail the proof like uncommitted edits, and
  a check that exits 0 but whose last summary line (a line made only of counts, such as
  "10 passed, 2 failed" or "passed=10 failed=2") shows failures fails; any other line with counts in it
  (a test title) never overrides a green exit code. Review items and briefs show a stamp only
  for the exact head ("unproved at <sha7>" otherwise).

- No check configured (no `--cmd`, base verify or done contract): `proof run` and a cloud lane's READY
  detect one from the repo's files at the pinned base (lib/proof-detect.sh), first hit wins:
  `.outsourcerer.toml` `[factory] check`; `package.json` scripts.test (not npm's stub; pnpm/yarn/bun by
  lockfile); a Makefile `test:` target; pytest config (pyproject.toml naming pytest, pytest.ini,
  setup.cfg `[tool:pytest]`, tox.ini `[pytest]`); `Cargo.toml`; an executable `tests/conformance.sh`,
  `tests/run.sh`, `scripts/test.sh` or `test.sh`. The command, its source and timeout
  (`OSRC_PROOF_DETECT_SECS`, 900; a cloud lane uses `OSRC_CHECK_TIMEOUT`) print before it runs; the
  proof records `source: detected:<file>`. A detector whose tool is missing here is skipped and named.
  A diff that edits the detected file needs a reviewer (`check_file_changed`). Opt out with
  `--no-detect` or `OSRC_PROOF_DETECT=0`. Nothing found: `proof run` refuses as before and a cloud
  READY records method none, both naming every file looked for.
- `proof run` runs the checks itself and writes `$OSRC_HOME/proof/<lane>/proof.json`: head sha, each
  command with exit code, seconds, pass/fail counts when the output shows them, last 30 lines, the
  `guards` JSON (lane S1's `guards run --json --base <lane base> --lane <id>`, always with an explicit
  base; `"unavailable"` when guards are not installed). `passed: false` fails the proof (WHAT/FIX lines
  are printed as the retry brief); guards that cannot run fail it without charging a round;
  `reviewer_required: true` (an `--allow` or released-after-blocks pass, or edited checks) keeps the
  proof but routes the lane to the reviewer: the stamp says so, the review brief lists what was let
  through, and a `.DONE` hand-in's NEXT is `review queue add`. Then `method`: `verify-run`
  (`.outsourcerer/verify` read from the BASE ref), `tests` (`--cmd` or the done contract's `check:`),
  `review` or `none` (both need `--reason`). Never write proof.json by hand. Uncommitted tracked
  changes fail the proof (the run did not test the head). A diff touching `.outsourcerer/` is
  recorded as `checks_changed` for the reviewer.
- Stamp, shown on review items, in the review brief and on Mission Control: `proved: 139 pass, 0 fail`,
  `unverified: <reason>`, `review only: <reason>`, or `failed: <cmd> exit N`.
- Remote READY: a cloud lane cannot write this machine's proof folder, so READY is proved here, on the
  READY sha (`--done-when`, and/or `.outsourcerer/verify` from base). With no check at all the READY is
  queued with an honest `method: none` proof (stamped unverified), never stranded. A failing proof
  spends no review and NEXT is `proof sendback <lane>`.
- A canceled `proof run` returns 125 and prints no proof in either text or JSON mode.
  `proof show` can still display the previous completed run.
- `.DONE` hand-ins (`supervise --watch`): a lane that has run proof (or every lane after
  `proof require on`) needs a passing proof for its current head; otherwise the hand-in is sent back
  (`session send` to a live managed session, else NEXT `proof sendback <lane>`), no user ping.
- Three rounds, then a person: every failed proof run or sent-back hand-in is a round; a pass resets.
  After `OSRC_PROOF_MAX_ROUNDS` (3) the lane is stopped (`proof run` exits 4, no more sendbacks) and
  Mission Control lists it under "needs you" with the last failing lines. `proof reset <lane>` is the
  person's call. Project cards count lanes that landed unverified.
- Severity is stated, never inferred (lib/review_sev.sh). Routing reads only the first line: CHANGES
  with must-fix>=1 sends the lane back; CHANGES with must-fix=0 is a MERGE with notes (`verdict_raw`
  CHANGES, `counts`, `notes` on the item, never a sendback); MERGE merges; BLOCK blocks. A missing or
  malformed first line, or counts its own body contradicts (MERGE or must-fix=0 with an open item under
  `## Must-fix`; must-fix>=1 with no must-fix findings), goes back to the REVIEWER once (the file moves to `<item>.VERDICT.bad1`, EVENT
  `question`); a second one parks the item in state `needs-you` (EVENT `failed`, Mission Control counts
  it); a new head pushed by the lane clears it (superseded). `review requeue` clears the count.
  Pre-existing findings are kept as notes on any verdict, CHANGES included: the item's `notes` and
  `review/notes/<lane>.md`, never the sendback. The findings text is only cut by its headings for the
  sendback and the re-review checklist (checked `- [x] ... fixed` items are dropped). A re-review brief
  carries the diff since the last reviewed sha and only the prior `## Must-fix` section; the lane brief
  is a pointer, not pasted again.

## Events (see CONTRACT: `EVENT <kind> <target> <ts> <detail>` then `NEXT <command>`)

| kind | when |
|---|---|
| `done` | lane READY (queued); verdict file arrived (detail carries MERGE/CHANGES/BLOCK, `STALE` if the lane moved) |
| `unreviewed` | READY queued `OSRC_UNREVIEWED_MIN` (20) minutes with no review started |
| `idle` | reviewer idle with queue non-empty (NEXT `review next` or `review rotate`); reviewer idle with no verdict past the send grace |
| `stalled` | live lane, no push for `OSRC_REMOTE_STALL` minutes |
| `failed` | done-when check failed; poll auth/rate/network failure; branch deleted; reviewer session gone |
| `question` | verdict file whose first line is not a stated `VERDICT:` line (back to the reviewer once) |
| `approval` | reviewer sitting at a prompt mid-review |

Events dedupe by key and re-fire every `OSRC_RENOTIFY_MIN` (15) while the condition holds; READY is
announced once per head. `osrc_remote_events` (poll + print, never blocks) is what `supervise` calls.
Test overrides: `OSRC_TIME_UNIT=1` (seconds per "minute"), `OSRC_NOW` (clock).
