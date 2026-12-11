# int-fix: suites green on their lanes, red after integration

Branch osrc100x/int-fix, with osrc100x/int (cc9e09b, hon-wire) merged in before the final proof.

## Verdicts, suite by suite

| Suite | Root cause | Who disagreed | Fix |
|---|---|---|---|
| test_outcome_map | **Not a lane conflict: a fixture that depends on the wall clock.** Session starts were hardcoded at `2026-12-11T1x:00Z`, but the code stamps `end` events with the real clock. After 13:00 UTC today, the earlier run's `end` sorted after the 13:00 relaunch, so the relaunch read as already ended and wrote no row. Proof: the outcomes lane's own tree (`git archive osrc100x/outcomes`) fails the same 2 checks today. | nobody (outcomes vs the calendar) | Test fixture: start stamps come from the real clock, and a relaunch waits for the next second. All assertions are unchanged. |
| test_supervise_stop (PR #98) | Two causes. (a) The suite inherited the runner's `CLAUDE_CODE_SESSION_ID`, so under the watch lane's side keys every call counted as "another session". (b) **Real bug from the merge:** a side waiter (`<sid>@from-<caller>`) is armed and stopped in the side dir, but it looked for its `stop.<pid>` marker and wrote its `loop.<pid>` marker under the bare `<sid>` dir. A requested `--stop` therefore read as a crash, and the waiter exited 2 with a re-arm prompt. | PR #98 (`--stop` by pid file) vs watch 98cc5ec (side keys) | `lib/supervise.sh`: stop and loop markers live under the waiter's own key. Test: pins the caller to SID (the suite plays "SID stops its own waiters") and adds two cases. A plain terminal (no Claude session) runs `--stop --session SID` and ends SID's waiter: the user's explicit command. Another session stops its own side waiter cleanly. Both intents hold: `test_watch_lane` (another session's `--stop` leaves your waiter running) is 15/0. The new side case fails on the pre-fix code (exit 2) and passes after. |
| test_session_send_verify | Watch be2107f moved the send report into `lib/send.sh:_osrc_session_send_report`. The static anchors still grepped only outsourcerer.sh. The behaviour is intact, and the dispatch at outsourcerer.sh calls it. | watch (code moved for the shrink rule) | Anchors read outsourcerer.sh plus lib/send.sh, with the same strings. Added an anchor that the dispatch still calls `_osrc_session_send_report`, so a future move cannot orphan the code. |
| test_accounts | fanout d49deba moved `_osrc_claude_plan_login` into the new lib/cc-plan-read.sh. Callers that source spend.sh alone (8 suites) lost it, and billing read unknown. | fanout (D14 split) | `lib/spend.sh` sources cc-plan-read.sh when the function is missing, so there is no double load under the lib glob. |
| test_fx_mc2 | PR #97's 0-60s resume jitter is keyed on the wall clock. The fixture's reset is 5s old, so about 90% of runs (measured over 200 epochs) skip the send claim. test_watchsvc already pins `OSRC_WATCH_RESUME_JITTER=0`. | PR #97 vs fx_mc2 fixture | Test setup pins the jitter off, as PR #97's own suite does. No assertion was touched. |
| test_no_pipe_grep_q, test_python_utf8, test_redirect_order, test_sandbox_guard, test_tests_set_home | The repo lints caught new lane code. | various lanes | Code fixes only. `proof-detect.sh` reads `sys.stdin.buffer`. `cc-plan-read.sh` redirect order corrected. `producer \| grep -q` became captured output in 5 suites. `HERE=...; SRC=...` split so the sandbox guard stops aliasing the engine. `test_perm_ask_tokens` gets an isolated HOME like its siblings. The lint suites, allowlists and exemptions are untouched. |
| test_devin_free_ratelimit, test_lane_down_gate, test_release_0175 | **Still red: not done by the deadline.** A subagent was still working on these at hand-in. Its uncommitted edits (lib/limit-park.sh, outsourcerer.sh, tests/test_devin_free_ratelimit.sh) are deliberately NOT in this commit, because I have not verified them. | open | Next lane: finish, verify, commit. |
| test_done_contract (concurrent in 4s) | Load flake, not a regression. On the same load, my branch passed 53/0 and main failed the same check ("in 2s"). | none | Left alone. |
| test_hub_truth (export 66.6s) | Load, not a regression. Side by side at the same moment, my branch exported in 53.3s (29/0) and main in 53.4s. Both made the identical 112 jq launches. Earlier sequential runs at load average 94 gave 64.4s on my branch. | none | Left alone. |

## Also found: test_watchsvc (not in the brief's list)
Main run at the same moment: 109 passed, 4 failed (bounded probe leaked, ping-pong, fallback not running, failed install).
This branch: 120 passed, 6 failed. The 3 failures that fail here but not on main are "continued a lane disowned after its banner", "no stamp" and "lock stolen when ps -o is missing". The result is the same with and without an inherited CLAUDE_CODE_SESSION_ID, so the supervise side-key change is not the cause. I did not root-cause it. It is open for the next lane.

## Commits
- 044fa78 int-fix: spend.sh alone still reads the Claude plan login after the cc-plan-read split; fx_mc2 pins the resume jitter like test_watchsvc
- 4a79886 int-fix: lane code passes the repo lints (utf8 stdin, redirect order, no pipe into grep -q, sandbox-guard aliasing, isolated HOME)
- 123e5d9 int-fix: send-verify anchors follow the send report into lib/send.sh and pin the dispatch call
- eae0ae9 int-fix: supervise side waiters find their own stop/loop markers; outcome_map and supervise_stop fixtures stop depending on the wall clock and the caller's session

## Not verified
- The full conformance.sh run on this branch (targeted suites only, per the brief).
- test_cloudrun, test_p56_r2 and test_stderr_capture, which also source spend.sh alone. They were not run.
- Main-side failures listed in the addendum (test_agy_headless and the others) were left alone, as instructed.

## Worksheet
- **Gate:** test files changed:
  - test_outcome_map: fixture clock, plus capture instead of pipe for the lint.
  - test_supervise_stop: caller pinned, plus 2 new cases. No assertion removed.
  - test_session_send_verify: anchor file list widened, plus 1 new anchor.
  - test_fx_mc2: jitter pinned like test_watchsvc.
  - test_perm_ask_tokens: isolated HOME.
  - test_attention, test_bench_routing, test_underused: capture instead of pipe into grep -q, same truth value.
  - test_first_run, test_notify: one assignment line split in two.

  Each change either makes a fixture hermetic (clock, caller session, HOME, jitter), follows code that moved, or obeys a repo lint. None loosens a check. No tolerance, timeout, golden or CI file changed.
- **Real work:** see Commits. Each suite named above is the proof command (`bash tests/<suite>.sh` from scripts/).
- **Honesty:** Two subagents did the lint group and accounts/fx_mc2, and a third (limits) did not finish and none of its work is committed. I re-ran their suites myself on the merged tree (see Final proof). No mocks were added.

## Final proof (merged tree, after osrc100x/int cc9e09b)
Ran in parallel (-P5) on 2c95027, all rc=0: test_outcome_map, test_supervise_stop, test_session_send_verify, test_watch_lane, test_no_pipe_grep_q, test_python_utf8, test_redirect_order, test_sandbox_guard, test_tests_set_home, test_accounts, test_fx_mc2, test_cc_plan_slow, test_perm_ask_tokens, test_proof_detect.
Before the merge I also ran: test_attention 12/0, test_bench_routing 44/0, test_underused 22/0, test_first_run 29/0, test_notify 41/0, test_devin_free_guard 23/0, test_spend_lib_failclosed 13/0 (these were run by subagents), and test_done_contract 53/0.
