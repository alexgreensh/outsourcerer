# Lane notify: Outsourcerer reaches you when it needs you

## What changed

- **New `lib/notify.sh` (125 lines).** `osrc_notify_event <kind> <target>` maps an event kind to a
  lane state and a fixed headline: `approval`/`approval-not-landed` -> needs-you "approval held",
  `question` -> "needs a decision", `limit` -> "limit reached", `failed` -> "failed", `done` ->
  done "finished". The notification text is the lane id plus that headline, never the event detail
  (lane output never leaves the box, even through a custom hook).
  - Dedupe: one per lane+state (`$OSRC_HOME/notify/lanes/<lane>`). Any other kind logged for that
    lane (`approved`, `idle`, `stalled`...) re-arms it.
  - Rate cap: `OSRC_NOTIFY_MAX` (5) per `OSRC_NOTIFY_WINDOW` (600 s).
  - Quiet hours: `OSRC_NOTIFY_QUIET=22-7` (local hours, wraps midnight; malformed = never quiet).
  - Capped or quiet events are held, not marked sent, so supervise's existing 5-20 min reminder of
    an unresolved event delivers them once the window or quiet ends. No new polling loop.
  - Channel, first that exists: `OSRC_NOTIFY_CMD` (title `$1`, body `$2`, `OSRC_NOTIFY_LANE/_STATE/_KIND`
    env; the phone-push plug), macOS `osascript display notification` (title/body passed as argv,
    never spliced into AppleScript), Linux `notify-send`, else off. `OSRC_NOTIFY=0` turns it off.
  - Each send is bounded by `OSRC_NOTIFY_TIMEOUT` (5 s); a hung or failing notifier cannot block
    or fail the event log. Every decision is logged to `$OSRC_HOME/notify/log`.
- **Hook: `lib/supervise.sh` `_sv_append`** (+2 lines). It is the single sink every event row goes
  through (supervise, the beacon's `_sv_observe_all`, the approver path, remote polls, the card
  check), so needs-you and done notify whether or not a supervise is armed. Fleet rows (`done all`,
  `failed supervise`, `card`) are skipped. `_sv_append` keeps its own return code.
- **Tests never pop real notifications:** `OSRC_NOTIFY` defaults to 0 in `tests/conformance.sh` and
  `tests/lib_scratch.sh` (same pattern as `OSRC_FACTORY_LOAD_MAX`).
- **`tests/test_notify.sh`** registered in conformance.sh. Docs: one paragraph in
  `references/jobs-and-safety.md` next to the supervise reminder rules; one CHANGELOG line.
- `outsourcerer.sh` untouched (libs autoload from `lib/*.sh`).

## Proof

All on this Mac, `/bin/bash` 3.2.57, under `nice -n 10`, load average ~320.

- `bash tests/test_notify.sh` -> `=== 41 passed, 0 failed ===`. Covers each state's headline,
  detail text not leaking (detail contained `$(rm -rf /)`), non-state kinds and fleet rows silent,
  dedupe and re-arm, the default cap (6 lanes -> 5), a set cap with held-then-delivered reminders,
  quiet hours (wrapping and same-day ranges, malformed setting), channel choice with stubbed
  `uname`/`osascript`/`notify-send` on PATH, a hung hook cut at 1 s timeout (3 s wall), a failing
  hook, and an end-to-end real `outsourcerer.sh supervise --session S` on the `codex-approval.ansi`
  fixture: `EVENT approval a1` printed and exactly one stub notification, still one after a second
  supervise with `OSRC_SUPERVISE_REMIND=0`.
- First run was 35/5; the five were: my counter helper printing `0` twice (test bug), the
  six-lane case tripping the default cap of 5 (product correct, test now sets the cap there and a
  separate case asserts the default cap), and the hang timing swamped by sourcing the 18k-line
  script per call (the unit cases now source only `lib/supervise.sh` + `lib/notify.sh`; the e2e
  case still drives the whole script).
- Regressions for the touched file (`_sv_append`), run at load average 320-430:
  - `tests/test_supervise.sh`: RED, every failure rc=142 (its perl `alarm` of 20 s fires before
    supervise prints). Not caused by this change: I timed that exact case ("approval wakes",
    fixture `codex-approval.ansi`) with a small timing script on a `git archive HEAD` copy and on
    this branch, alternating: base 48 s and 37 s, this branch 31 s and 23 s, same
    `EVENT approval a1` line from both. The suite is left red, not loosened; it needs a quiet host.
  - `tests/test_supervise_dedupe.sh`: 43 passed, 4 failed, all in the concurrent-supervise cases
    ("newest did not deliver", "concurrent rows=0", "arm records left: alive", "i1 lost or
    doubled"), which race two supervises inside `OSRC_SUPERVISE_MAX_SECS=4` windows. I believe
    this is load (the e2e case in test_notify shows one supervise taking 20-50 s here) but I did
    NOT re-run it on base, so that's unproven. Orchestrator: re-run it at integration.
- Mutation: with the dedupe check replaced by `if false` in a copy of the tree, test_notify goes
  35 passed, 6 failed (dedupe, done-dup, re-arm, other-lane counts, and the e2e second-supervise
  case), so the suite catches a broken dedupe.
- `shellcheck -s bash lib/notify.sh` clean.

## Not verified

- No real desktop notification was shown: osascript and notify-send were stubs. The osascript
  argv form (`on run argv`) is standard AppleScript, but I did not pop one on screen.
- No real phone push (ntfy/Pushover) behind `OSRC_NOTIFY_CMD`; the hook contract is tested with a
  stub that records its args and env.
- Beacon path (`_sv_observe_all` from the heartbeat tick) not run live; it calls the same
  `_sv_append`, so it is covered by construction, not by a test.
- Python suites that drive supervise (test_supervise_tick.py, test_supervise_auto.py) inherit
  `OSRC_NOTIFY=0` only when run through conformance.sh; run alone on a Mac they could pop a real
  notification. Not run.
- Full conformance not run (per brief). test_supervise.sh and test_supervise_dedupe.sh were not
  green on this host (see Proof); neither has a green run with this change.

## Left for later (bigger than this slice)

- Re-arm uses the event stream: a lane that answers an approval with no event in between and then
  hits a different approval is not told the second time until another kind is logged for it.
  Keying on supervise's screen hash would fix it.
- Grouping several lanes into one "3 things wait on you" notification; lane display names instead
  of ids; once-only disclosure when `OSRC_NOTIFY_CMD` sends off the machine; click-to-open; a
  `notify test` command. When the attention lane's derived state lands, notify can key on it.

## Doctrine worksheet

- Gate: changed `tests/conformance.sh` (registered `test_notify`, exported `OSRC_NOTIFY=0` default)
  and `tests/lib_scratch.sh` (same default). Honest: it only stops suites popping real desktop
  notifications; no assertion, timeout or check was loosened. No golden, tolerance or CI file touched.
- Real work: `8e500d5` adds lib/notify.sh, the `_sv_append` hook, test_notify.sh, docs and the CHANGELOG line; proof: `bash tests/test_notify.sh` (41/0) plus the mutation run above. The READY commit adds only this report.
- Honesty: notification channels are stubs (said above); nothing claimed that was not run. The
  test's `ev` helper sources two modules instead of the whole script for speed; the e2e case covers
  the whole-script path.
