# Lane events: supervise stops crying wolf (wave 2, 2026-12-11)

Branch `osrc100x/events`. Scope: D11, D12, D13 and the background-shell stall from the brief, plus D15
from the orchestrator. D15 was investigated but not fixed (see "Not done"). D14 is listed in PLAN.md for
the fanout/events lanes. I did not touch it.

## What changed

New module `scripts/lib/handin_local.sh` (146 lines). Small hooks were added to `lib/remote.sh` (+13),
`lib/supervise.sh` (+6) and `lib/supervise_watch.sh` (+3). `outsourcerer.sh` is untouched, and so is the
send/delivery code (`_sv_deliver`, lane watch).

| Bug | Before | Now |
|---|---|---|
| D11 | A lane added with `lane add --repo <local clone>` that committed READY without pushing got `EVENT failed … never started: no push after 45m`, because the poll read only the remote. | The poll also reads the clone's `refs/heads/<branch>`. A local tip wins when the remote has no such branch, or when the remote tip is an ancestor of the local one. A local branch that is behind or has diverged is ignored. The lane record gets `head_src: "local"`, and `_osrc_lane_fetch_url` then fetches from the clone, so the READY check, the RESULT rc check, review and proof all run on that commit. A relative `--repo` path is now stored as an absolute path. |
| D12 | A tmux lane that committed READY in its worktree went idle, and 5 minutes later the quiet-stall path autonudged it. | `_sv_target_screen` reads the pane's cwd and HEAD. If the HEAD subject carries READY and the commit was made after the latest working stretch began (or after the session started, when no stretch was seen), the screen reads `done`. The event key is `commit:<sha>`, so it is reported once. Order: running shell, errors, limits and questions still outrank it, and a READY commit from an earlier round with work after it does not count. |
| D13 | Events kept firing for sessions ended by `session stop`. "Approval still held" rows were delivered for menus already answered. | (a) The remote `never started` and `stalled` checks skip a session whose last registry event is a deliberate `end` (a crash-reap still reports). (b) Before delivery, supervise drops rows for a stopped target, except `done`/`unreviewed` hand-ins. It also drops `approval`/`approval-not-landed` rows whose live pane no longer shows an approval prompt. |
| bg | "idle while its background shell still runs" became a stall after 5 minutes of unchanged screen, even while that shell was a test run making progress. | `_sv_tree_cpu` sums CPU across the pane's background shells: shell processes spawned by a non-shell (the engine), plus everything under them. MCP servers and the login shell do not count. Using at least `OSRC_BG_CPU_MIN_CS` (default 200, i.e. 2 CPU-seconds) since the baseline restarts the stall clock. The first reading gives no verdict. A baseline older than 2× the stall window starts over. If the pane's processes cannot be read, the old screen-clock behaviour applies. |

## Proof

All runs were on this Mac with `nice -n 10`, at load average ~400-450 (`uptime`: 453).

- `bash tests/test_supervise_events.sh` → **passed 29, failed 0** (rc 0). It uses real git repos and real
  processes for the CPU reading, and runs the real `supervise --session S` for the delivery path.
- Red run on the unchanged base (`git archive HEAD` before my commit,
  `OSRC_TEST_SRC=<base>/scripts bash tests/test_supervise_events.sh`) → **passed 11, failed 18**. Every bug
  reproduces:
  - `EVENT failed la … never started: no push to lane/a after 46m` (D11)
  - `EVENT failed ls1 … never started` for a stopped session (D13)
  - real supervise prints `EVENT approval st2 … still held, waiting 12m` for a stopped session (D13)
  - `nudges=r1`: the READY-committed lane was autonudged (D12)
  - the busy background shell did not restart the stall clock (bg)
- `bash tests/test_lane_status.sh` → 30 pass, 0 fail.
- `bash tests/test_no_pipe_grep_q.sh` → pass. `scripts/check_file_size.py` → OK.
- `bash tests/test_supervise_lifecycle.sh` → 29 pass, 11 fail. Every failure is a `supervise` call under a
  20 s `alarm` that returned empty output. At this load a trivial supervise takes ~27 s; I measured one
  standalone at 27 s. Diagnostics: (1) the same suite on unmodified base, same load → 37 pass, 6 fail,
  the same empty-output shape. (2) A throwaway copy with only the alarm raised to 200 s (never committed,
  deleted after the run) → **42 passed, 1 failed**. Every section that failed at 20 s passes. The one left,
  `look-alike satisfied the guard: []`, also fails on base, so it is pre-existing or load, not this change.
- `bash tests/test_supervise_dedupe.sh` → 36 pass, 6 fail. Five are empty-output timeouts of the same
  shape. One is `done re-delivered: [EVENT done osrc-auto-S3 … hand-in S3.DONE …]`, and I have **not**
  shown that one is load. My delivery filter runs before the ledger and always passes `done` rows, and
  the `_sv_done_fp` fallback is used only when no hand-in file exists (S3 has one). So I see no path from
  this change to it, but no base run of this suite exists yet. Treat it as open until the orchestrator's
  conformance run (or `OSRC_TEST_SRC=<base> bash tests/test_supervise_dedupe.sh` on a quiet machine)
  settles it.

## Not verified

- `test_supervise.sh` did not finish before hand-in. `test_supervise_dedupe.sh`'s `done re-delivered`
  is not proven to be load (above).
- Hand-in time: about 2 h against a 90 min target. Each suite took 9-30 min at load ~450.
- The full conformance run (that belongs to the orchestrator).
- Live tmux and Claude Code panes. Panes are a file-backed fake tmux. The CPU tree, git, registry and
  supervise are real.
- The CPU heuristic on Linux `ps` (`time=` format `[dd-]hh:mm:ss` is parsed, but only macOS was run).
- Whether Claude Code's real background shells always keep a shell process alive. A `bash -c '<one
  command>'` execs the command, so no shell stays, and that lane falls back to the old screen clock. The
  failure mode is the old behaviour, never a hidden stall.

## Not done

- **D15** (3 of 20 parallel `session start` calls returned no session and no error). I read the whole
  tmux start path in `outsourcerer.sh` (`session start` → gates → `_session_create_pane` →
  `_session_launch_finalize` → "Started tmux session"). Every failure branch I found either `die`s with a
  message or returns 4 with a message. The Windows `already exists` branch returns 0, but it is
  winpty-only. I found no silent rc-0 path by reading. The remaining suspects are an external kill
  (SIGKILL/OOM or the caller's own timeout, which no trap can report) and output lost by the caller. A fix
  needs (1) a reproduction: 20 parallel starts on a stub engine, with each call's rc, stdout and stderr
  captured, and (2) an EXIT trap armed at the top of `start` that prints `EVENT failed <name> session
  start exited rc=N before the session was verified` on any non-success exit. (2) needs a hook line in
  `outsourcerer.sh`, which may only shrink, so it has to come paired with a removal there. I did not ship
  a guess.
- D14 (spend gate flips to "bills unknown" on a slow read): not mine per the PLAN line, and untouched.

## Doctrine worksheet

- **Gate:** I changed `tests/conformance.sh` (one line registering `test_supervise_events`) and added
  `tests/test_supervise_events.sh`. No existing test, assertion, timeout or golden was changed. The
  lifecycle diagnostic used a throwaway copy with a longer alarm, deleted after the run and never
  committed.
- **Real work:** `63b6d10`: D11/D12/D13/bg behaviour as in the table. Proof:
  `bash tests/test_supervise_events.sh` (29/0), and the same suite against base (18 failures showing each
  bug). The READY commit adds this hand-in only.
- **Honesty:** Nothing is mocked except tmux, a file-backed fake as in the existing supervise suites. The
  nudge sender is the product's own `OSRC_NUDGE_SEND_CMD` hook. Uncomfortable to re-check: the
  `_sv_tree_cpu` shell/engine split is a heuristic. A noisy MCP server written as a shell script
  would count as progress, and an engine that runs tests without a wrapping shell gets no CPU credit.
