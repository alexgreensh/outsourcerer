# Lane cashcap: per-job cash cap with a wrap-up note and a resumable park

Branch `osrc100x/cashcap`. Code commit `d676081`.

## What changed

You can now set a dollar cap on a paid-lane background job. At 80% of the cap you get a warning. At 100% the job is asked for a wrap-up note and then parked. A raised cap resumes it.

- **Setting a cap.** `bg --cash-cap 5 ...` works anywhere in argv. `main` strips the flag into an exported `OSRC_CASH_CAP`, so it reaches the bg preflight, the detached job and fanout members through env. A standing default per lane is `lane cash-cap <lane> 5`. `lane cash-cap <lane> --clear` removes it, and a bare `lane cash-cap` lists the defaults. A `--cash-cap` on the command beats the lane default.
- **Foreground runs refuse the flag.** `run`, `edit` and the other foreground verbs, plus `session`, have no watchdog, so a cap there would never be enforced. They refuse with the `bg --cash-cap N <verb> ...` form.
- **Arming the cap.** `_osrc_cashcap_arm` runs at the top of `_supervise` before the delegate starts and writes `<job>/cashcap.json` (cap, source, lane, billing, carry). On subscription or free lanes the cap is recorded as `applied:false` with the reason, because they spend no cash. It also records the user's args (NUL-separated, with `--spend-ok` removed) so `resume` can relaunch them.
- **Reading spend each poll.** `_osrc_cashcap_poll` computes spend as `carry + max(live log figure, OpenRouter per-generation receipts, ledger rows with this run_id)`:
  - The live figure is the highest cumulative `total_cost_usd` or `OSRC::COST <usd>` line in the log. Taking the max means a delegate that prints a lower number cannot lower the reading.
  - On the `or` lane each `gen-…` id is priced once through the existing `_or_gen_cost` and cached in the job's `.cashcap.gens` file, with at most 5 lookups per poll.
- **At 80%:** one `EVENT limit` and one warning line.
- **At 100%:** it writes `<job>/WRAPUP_NOW`. The delegate's prompt now has a CASH CAP block (added in `wrap_prompt`, both raw and tier scaffolds) telling it to check for that file and reply between `OSRC::WRAPUP` and `OSRC::WRAPUP_END` (Done / Left / Resume). The job parks at the first of three things:
  - the note arrives;
  - `OSRC_CASHCAP_GRACE` runs out (90s);
  - spend passes the cap by `OSRC_CASHCAP_OVER_PCT` (10%).

  If the delegate exits on its own after the request, that also counts as a park, not a finish.
- **What a park does.** The delegate is killed. Status becomes `blocked` with reason `cash-cap-parked: spent $X of $Y …` and the exit code is 3. `wrapup.md` and `last.txt` hold the note: the delegate's own, or one built from its progress lines and output, labeled as such. `cashcap.json` gets `parked`, `spent_at_park` and `note_from`. An `EVENT limit` fires with NEXT `result <id>; resume <id> --cash-cap <2x> --spend-ok`. In `supervise`, a park now reads as a cash-cap limit instead of "hit a permission wall".
- **Ledger rows record the cap and the park.** `record_ledger` merges `cash_cap`, `cash_cap_applied`, `parked`, `park_reason`, `cash_spent_at_park` and `resumed_from` from the job's `cashcap.json`. `run_job` passes the job dir to its final ledger call. Uncapped rows are unchanged.
- **Resuming.** `resume <job> --cash-cap M [--spend-ok]` relaunches `bg` with the same verb, provider and args. The new cap is a total across both legs: it refuses an M that doesn't cover what's already spent, and without M it states the least raise. The new job's prompt carries the parked leg's note, inside a block marked as data, not instructions. Earlier consent is never replayed, so `--spend-ok` must be given again.
- **Files touched.** New code is in `lib/cashcap.sh` (348 lines). `outsourcerer.sh` changed 7 existing lines and is still 18,821 lines. There are small hunks in `lib/watchdog.sh` (+6), `lib/supervise.sh`, `lib/remote.sh`, the conformance list, SKILL.md and CHANGELOG (Unreleased).

## Proof

Every suite ran under `nice -n 10` with `/bin/bash` 3.2.57, from `plugins/outsourcerer/skills/outsourcerer/scripts`.

| Command | Result |
|---|---|
| `bash tests/test_cash_cap.sh` | **33 passed, 0 failed**. The stub paid lane reports cumulative `OSRC::COST` under the real `_supervise`, covering: cooperative park with the delegate's note; a delegate that ignores the request, parked by the overshoot bound with a log-built note and its process dead; a delegate that exits after its note; free-lane idle; no cap; lane default and clear; the ledger row; the spend formula (a lower reading can't lower it, ledger rows counted); live OR metering; argv strip, refusals and task text; resume argv, env and refusals; the prompt block (and unchanged prompt when uncapped); supervise kind and NEXT. |
| `bash tests/test_marker_forgery.sh` | 5 passed, 0 failed (wrap_prompt changed) |
| `bash tests/test_noinit_cap.sh` | 6 passed, 0 failed (`_supervise` changed) |
| `bash tests/test_tab_empty_ledger.sh` | 12 passed, 0 failed (record_ledger changed) |
| `bash tests/test_tests_set_home.sh` | 5 passed, 0 failed |
| `bash tests/test_no_pipe_grep_q.sh` | pass (my first draft had 7 `\| grep -q` pipes; all became here-strings) |
| `bash tests/test_vocab_hygiene.sh` | rc 0 |
| `bash tests/test_skill_bundle.sh` | 106 passed, 0 failed (SKILL.md changed) |
| `bash tests/test_supervise_stop.sh` | **fails 2 or 3 of 7, the same way on untouched HEAD 84e3c58** (checked from a `git archive HEAD` copy). The waiter never arms (`armed.<pid>: No such file`) on this overloaded Mac. My supervise.sh change only touches jobs that ended `blocked`. Left red, not touched. |
| `python3 scripts/check_file_size.py --base HEAD~1` | OK, 9 changed files |

## Orchestrator re-verify fix (load 430: `FAIL: deaf rc=3 el=40 from=log`)

The `deaf` case proved "the overshoot bound parked it" by wall time (`el < 30` against a 40s grace window). At load 430 the poll was slow enough that the grace window fired first. The park itself was correct; the proof depended on the clock.

- **Product change:** every park now records which bound fired, as `park_trigger` in `cashcap.json`: `note`, `overshoot`, `grace` or `exit`. This is useful outside the test too, because it shows whether a park came from the delegate's note or from a timeout.
- **Test changes:** each case now checks the trigger, so none depends on wall time.
  - `deaf`: grace is set to 900s, well past the stub's 60s life, and the assertion is `park_trigger=overshoot`. If the overshoot bound were broken, the job would end with trigger `exit` instead, so the case fails on the condition, with the stub's own life as the deadline.
  - `coop`: grace 900s and hard timeout 600s, asserting `park_trigger=note`. The cooperative stub now checks for the wrap-up request *before* each step, as the prompt tells real delegates. Before, it printed one more cost line first, which let the overshoot bound race the note under load.
  - `quits`: accepts `exit` or `note`. Normally the stub prints its note and exits, so trigger is `exit`. A poll that lands between the printf and the exit parks it through the note path instead (`note`). Both are the same correct park. It still requires `parked` and a note written by the delegate.
- **No bound was widened to hide an overrun:** no assertion kept a time limit. The grace and hard-timeout values were raised only so they can never be the trigger being tested.
- **Three runs after the fix** (`nice -n 10 bash tests/test_cash_cap.sh` ×3, `/bin/bash` 3.2): **33/0, 33/0, 33/0**.
  - Cooperative parks were recorded at $2.50, $3.50 and $3.00 against the $2 cap, always the true spend.
  - Machine load during the runs, as 1/5/15-minute averages: about 26/109/250, 34/94/234 and 60/90/222. The 1-minute load was well under the 430 the orchestrator saw. The fix removes the clock from the assertions, so heavier load should only make the runs slower, but that is reasoning: it was not re-run at 430.

## Not verified

- **Overshoot on the stub.** The stub spends $0.50/s, and on this loaded Mac a watchdog poll took several seconds, so the cooperative stub parked at $3.00 on one run and $4.50 on another against a $2 cap. The true spend was recorded each time. Enforcement happens once per poll (`OSRC_POLL`, 10s by default), so a job can run past the cap by whatever it spends between polls plus the grace window. This is not a pre-flight cap like AgentRun's model proxy.
- **Live metering covers only:**
  - lanes that print cumulative cost (`OSRC::COST` from a wrapper);
  - the `or` lane, via per-generation receipts;
  - ledger rows.

  Metered `cc` (API key) emits `total_cost_usd` only in its final `result`, so on that lane the cap acts at exit. Codex `--json` carries no cost. The next slice is pricing per-message `usage` tokens, or AgentRun's model proxy through `anthropic-openai-shim.py`.
- **No real paid delegate or end-to-end `bg` launch was run**, because that spends money. Not proven:
  - that the env reaches the detached child (`OSRC_CASH_CAP` is exported the same way `OSRC_CAPS` is);
  - that fanout and factory tasks pick it up;
  - that `resume` succeeds through the real `cmd_bg` (tests point `OSRC_CASHCAP_SELF` at a recorder script).
- **Whether real delegates obey `WRAPUP_NOW`.** Headless Claude Code or Codex agents can read the file but may not check it. If they don't, the log-built note is the fallback. Text-only lanes cannot check it at all.
- **`loop` and `crew` attempts** inherit the env cap but were not exercised.
- **Not run:** full conformance (the brief says not to), `test_supervise*.sh` apart from `_stop`, and shellcheck.
- **Possible conflict:** `lib/cashcap.sh` is not on the spend-gate fail-closed list (`_osrc_spend_libs_ok`). If the lib goes missing, `--cash-cap` is left in argv as an unknown flag, and lane defaults stop applying silently.

## Doctrine worksheet

- **Gate.** I added `tests/test_cash_cap.sh` and one line in `tests/conformance.sh` to register it. I changed no existing test, check, golden, tolerance or CI file. Within my own new test, I replaced one assertion I had written ("parked under $2.20") because it encoded a property the design does not have (poll-granular enforcement). The new assertion is the real property: it parked only after reaching the cap and recorded the true highest reported spend. The overshoot is in Not verified above.
- **Real work.**
  - `d676081`: the cash cap (arm, poll, warn, wrap-up request, park, ledger fields, lane default, resume, prompt block, supervise wording). Proof: `bash tests/test_cash_cap.sh` → 33/0.
  - The hand-in commit (this file) contains no behaviour change.
- **Honesty.** Nothing claimed above was left unrun. Mocks: the paid lane is a stub script, by design of the brief. `_or_gen_cost` is stubbed in one test, so no network is used. `resume` execs a recorder instead of the real `bg`. Two things I'd flag in a line-by-line re-check:
  - the overshoot numbers above;
  - `spent` uses the max of the log, OR and ledger readings rather than their sum. That's correct while the in-job ledger rows are suppressed (`OSRC_STREAM=1`). If a future nested path books cash rows under the same run_id and also streams cost into the same out.log, the max would undercount.
