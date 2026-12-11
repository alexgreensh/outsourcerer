# Lane hop-fix: torture H4 and H5 (limit hop ownership)

Both findings were real. One new suite proves both: `tests/test_limit_hop_owner.sh` (registered in
conformance.sh). It drives the real `_osrc_limit_session` (supervise's limit hook) and the real
`_ws_limits` (the installed watcher's auto-continue) in one sourced shell. Only the script they launch
(`SCRIPT_PATH`, a spy that logs `session start` vs `session send continue`), tmux, and
`_ws_continue_ok` (billing + screen re-read, covered in test_watchsvc) are stubbed.

## H4: one stop, many fresh sessions

**Finding.** `_osrc_limit_park` rmdir'd the hop claim `state/<id>.limithop.d` on every re-park. When a
park window lapses (always for a banner with no stated reset: the 300 s self-healing TTL) and the same
banner is still on the pane, the next supervise tick re-parks, the claim is gone, and auto mode
launches another fresh session for the same stop.

**Test.** Auto mode, one codex stop, then 7 ticks each after the park lapsed.
RED (6d46bc8 code): `FAIL: same stop launched 8 sessions`.
GREEN: one launch, detail says "already moved".

**Fix** (`lib/limit-park.sh`). The claim is cleared only when the banner key differs (a new stop).
The same banner re-parked after its window is the same stop, and its owner keeps it.

## H5: limit hop plus watcher continue = two agents in one worktree

**Finding.** The hop launches a fresh agent in the stopped session's cwd. The installed watcher later
types `continue` into the stopped agent after the reset. Neither checked the other, so both agents
edit the same worktree. The reverse order also happened: after the watcher's continue, a lapsed park
re-parked in auto mode and the hop launched beside the continued agent.

**Test.**
- H5a, hop first: RED `watcher continued a stop the hop already moved (1)`. GREEN: no continue, on
  that tick or a later one.
- H5b, watcher first (manual mode offers, watcher continues, then auto mode re-parks): RED
  `hop launched 1 beside the continued agent`. GREEN: no launch, and the detail names the watcher.
  The watcher still gets its continue on a later reset (it owns the stop).

**Fix.** One claim, two entry points. `_osrc_limit_claim <id> hop|watcher` (lib/limit-park.sh): an
atomic `mkdir` of `limithop.d` with an `owner` file. The hop launches only if it takes the claim now.
The watcher takes it (or already holds it) right after its O_EXCL `.sending` claim and before any keys
go in (`lib/watchsvc.sh`). If the hop holds it, the watcher marks that reset done and logs why. A
claim whose owner file is not yet written reads as `hop`, so a racing watcher fails safe.

## Suites run

Run at load average ~50 on the post-fix tree:
- `tests/test_limit_hop_owner.sh`: **12 passed, 0 failed** (pre-fix: 5 passed, 7 failed, quoted above).
- `tests/test_limit_park.sh`: **41 passed, 0 failed** (owns lib/limit-park.sh).
- `tests/test_watchsvc.sh` (owns lib/watchsvc.sh): **rc 1, 2 FAILs, both outside the changed code**:
  `ping-pong: alive a=y b=y c=y; superseded a=0 b=0 c=0` (three full `supervise --loop` starts with
  fixed 2.5 s / 4 s sleeps; at load 50 none had even started) and
  `failed install left: installed=fallback` (systemd install-failure path). My watchsvc change is only
  inside `_ws_limits`; its incident-4 block (one continue per reset) passed in full. Left red, not
  touched. A baseline run of the same suite on the pre-fix libs was started at 21:58; BASELINE

## Fixed / still open

- Fixed: H4, H5 (above).
- Still open from torture.md and not this lane's: H1, H2, H3, H6, M13 (hop says "launched" before
  anything is known; the claim still blocks a retry after a failed launch).

## Not verified

- No real tmux pane, no real claude/codex/devin CLI. The launch and the send go through a spy script.
- The full conformance suite was not run (the orchestrator runs it).
- A watcher continue whose send fails keeps the watcher's claim while it retries with backoff, so the
  hop stands down for that stop. That is deliberate (one owner), not separately tested.
- A human who resumes a hopped session by hand and hits the same banner again gets no second hop until
  the banner changes. Not tested; noted as accepted behaviour.
- The manual NEXT command (`session start ...`) does not check the claim: running it is the user's call.

## Worksheet

- **Gate:** added `tests/test_limit_hop_owner.sh` and one line registering it in `tests/conformance.sh`
  (the runner requires every test_*.sh to be registered). No existing test, check or golden changed.
- **Real work:** one commit. Behaviour: a stop gets at most one fresh session however many times its
  park lapses, and the hop and the watcher's continue never both act on one stop. Proof:
  `bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_limit_hop_owner.sh`.
- **Honesty:** the RED run was against the pre-fix code (the run started before the edit; its section 4
  failed for a test reason, a cc banner left no free hop target, and was rewritten to a devin banner
  before the GREEN run). Stubs are listed above. Nothing else mocked.
