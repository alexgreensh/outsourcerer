# limits-x: a session at its plan limit parks its lane and moves the work (WS6, theme 6)

## What already existed (checked, not rebuilt)
- One-shot jobs: `_lane_plan_limit_after_run` -> `_lane_plan_limit_refusal` (per-harness matchers) ->
  `_lane_plan_limit_block` (probe, `_lane_down_mark`) -> `_failover_hop` (ready lane, cash/spend consent,
  handoff note for mutating work). Dispatch already skips a lane with a down marker (`route_delegate`
  LANE-DOWN GATE), so plan tasks and runs route around a parked lane.
- Session panes: `lib/screen.sh _osrc_scr_limit` reads the engine's own limit banner (cc, codex, devin,
  agy) with the stated reset; supervise emitted a `limit` event. **That was all**: the lane stayed up and
  nothing offered to move the stopped session's work.

## What changed
- `lib/limit-park.sh` (new, 168 lines). On the first sighting of a banner in a supervised session:
  1. Parks the lane (`_lane_down_mark`) until the reset the banner states, +60s. No stated reset -> the
     short self-healing window only (`OSRC_LANE_DOWN_TTL`, 300s). One park per banner (a relative "resets
     in 1h 5m" re-read every tick would otherwise slide the park forward forever); a new stop after the
     park expired parks again.
  2. Parks only on a banner the strict screen reader proves (`_osrc_scr_limit`, or agy's own quota/backoff
     screen). Supervise's loose history grep also says `limit` for screens that are not stops; those never
     park (see proof, section 2).
  3. Picks where the work goes with the existing `_failover_pick` (ready, not parked, verb `edit`), so
     cash lanes need `OSRC_FAILOVER_CASH_OK=1` and metered/unproven-billing lanes need `--spend-ok`.
     Supervise has neither, so it never moves work onto a paid lane; the event names the skipped lane and
     the consent switch instead.
  4. Saves the stopped pane's history to `$OSRC_HOME/lanes/handoff/<id>.txt` (600) and builds
     `cd <session cwd> && outsourcerer --provider <p> session start [-m <m>] "[handoff] ... read <file> ...
     continue from the current repo state ..."`.
  5. Driving mode `auto` (and `OSRC_LIMIT_HOP_AUTO` != 0): launches that once per stop (mkdir claim),
     in the session's cwd, owned by the same orchestrator (`CLAUDE_CODE_SESSION_ID`). `manual`, `hybrid`
     or unset: the event's NEXT is the exact command, nothing is launched. A stated reset shorter than
     `OSRC_LIMIT_HOP_MIN` (600s; agy's retry backoff) parks and waits instead of moving.
  6. The stopped session is never killed or typed into.
- `lib/supervise.sh`: the `limit` branch calls `_osrc_limit_session` (2 lines added).
- `tests/test_limit_park.sh` (new), registered in `conformance.sh`. CHANGELOG line under Unreleased.
- `outsourcerer.sh`: untouched.

## Fixtures (no banner text was written)
Every banner the suite reads is an already-committed capture:
- cc: `fixtures/screen/cc-limit-5hour.ansi` (added in 5e6fb66 because the real "5-hour limit reached"
  string read idle). Not used: `cc-limit-usage.ansi`, which the honesty corpus flags as carrying a
  pasted-in banner (H04, 9d43a90).
- codex: `fixtures/screen/cx-limit-usage.ansi`; devin: `fixtures/screen/dv-limit-plan.ansi` (both 9d43a90;
  I found no provenance note saying captured vs constructed for these two, so treat them as "committed
  fixtures", not proven-live captures).
- agy: `fixtures/supervise/agy-quota-reached.txt`, `agy-retry-backoff.txt` (0.17.5); this machine's own
  supervise log has a real `Antigravity quota reached, resets 15:05` event of the same shape.
- cursor: **no pane capture exists in the repo**, so the cursor lane is mapped but has no pane test.
  Per the brief I did not add one.
- Negatives: `cc-tool-multiline-429.txt`, `dv-limit-then-continue.ansi`, `cx-limit-recovered.txt`.

## Proof
`nice -n 10 bash tests/test_limit_park.sh` -> `limit-park: 41 passed, 0 failed` (rc 0)
`nice -n 10 bash tests/test_screen_alerts.sh` -> `=== done: 76 passed, 0 failed ===` (rc 0)
`nice -n 10 bash tests/test_supervise.sh` -> **rc 1: 9 passed, 15 failed** (approval, question, idle, stalled, dead, limit, batch,
order, dedupe..., most with rc=142, an alarm timeout). **Not caused by this change**: the same suite on an
untouched copy of the branch from before my commit (`git archive` of 84e3c58, run from the scratchpad)
fails the identical 15 cases with the same rc=142 (9 passed). Every case times out, including ones the
new hook never reaches, which fits a loaded host or an environment issue in that suite. Not
investigated further; the orchestrator's integration run should show whether it is the host.
`python3 scripts/check_file_size.py` -> `file-size: OK (18 changed file(s) checked, limit 1000).`

Probe that found the gap in supervise's limit signal (strict reader vs supervise, same captures):
```
cc-tool-multiline-429.txt   strict=idle  supervise=limit  ("Error: rate limit exceeded (429) for key demo", a tool's output)
dv-limit-then-continue.ansi strict=idle  supervise=limit  (Devin already continued after the reset)
cx-limit-recovered.txt      strict=idle  supervise=limit  (Codex already recovered)
```
On this Mac, `~/.outsourcerer/lanes/events.jsonl` also holds a `limit` event whose "banner" is a source
line of outsourcerer.sh quoting a cline error: the same loose-grep class. Parking on that would take a
lane out of service, hence rule 2.

## Found, not fixed (pre-existing, outside this lane)
**A Claude Code plan-limit refusal on a one-shot job parks OpenRouter, not Claude Code.**
`_lane_plan_limit_block cc` calls `_lane_down_mark cc`, and `_quota_lane_key cc` folds the bare `cc`
(the --provider value) to `or`. The dispatch gate checks `ccnative` (key `cc`), so Claude stays up while
OpenRouter is blocked. Repro (isolated HOME, `_lane_free_probe` stubbed to `limit-refused`):
```
posture files: or.down or.down-evidence or.down-reason
ccnative(dispatch disp) UP
or DOWN
```
Same fold affects `_failover_pick`/`_failover_lane_ok` when `cc` is a CANDIDATE (`_lane_down_active cc`
reads `or`), so a parked Claude Code lane can still be picked as a target when another lane stops.
My module avoids it by marking the vehicle token `ccnative` (`_osrc_limit_tok`). The proper fix is in
outsourcerer.sh (6 call sites in `_lane_plan_limit_block`) plus `test_lane_plan_limit.sh`, which checks
through the same folded key; it belongs to whoever owns the lane-key layer.

## Not verified
- A real `session start` launched by the auto hop: the suite points `SCRIPT_PATH` at a recorder script
  and checks cwd, owner and argv. The real launch path, and whether the new session's owner record is
  written from `CLAUDE_CODE_SESSION_ID` the way supervise then covers it, were not run.
- A live tmux pane: the handoff uses `tmux capture-pane -S -3000` when tmux answers; the suite has no tmux
  and exercises the fallback (the capture supervise already read).
- The heartbeat beacon path (`_sv_observe_all`) calling the hook: same function, not run separately.
- cursor (no pane capture), warp/droid/cline (no session engine mapping on screen; their job-output
  matchers already exist and are untouched).
- Full conformance: not run, per brief.

## Rest of WS6 (not in this slice)
- Fix the `cc` -> `or` fold above.
- Resume instead of fresh start where the harness supports it (Claude `--resume <cc_session_id>` after
  the reset on the SAME lane) as a third option next to "move" and "wait".
- A per-lane dispatch meter for every plan lane (WS6 "generalize the Devin-plan meter").

## Doctrine worksheet
- Gate: no existing test, check, golden, tolerance or CI file changed. Added one suite and its one-line
  registration in conformance.sh. Inside my new suite I corrected two of my own assertions before the
  first commit (a reason lookup through the folded `cc` key, and a glob that did not account for `%q`
  escaping); I also replaced a +-5s window that failed on this overloaded Mac with an exact bound read on
  both sides of the call (park >= stated reset, <= reset + 60s + elapsed). Product code did not change to
  make any of them pass.
- Real work: `d3b0af1` supervise: a session at its plan limit parks its lane and moves the work. Proof:
  `bash tests/test_limit_park.sh` (41/0) and `bash tests/test_screen_alerts.sh` (76/0). The final READY
  commit adds only this report.
- Honesty: the auto launch is proven against a recorder script, not a real session start (said above).
  Lane readiness in the hop tests comes from fake CLIs on an isolated PATH (fake `claude auth status` with
  plan proof, fake `codex`), the same technique as test_failover_pick. I'd be comfortable with a
  line-by-line re-check; the weakest claim is the dv/cx fixtures' live provenance, stated above.
