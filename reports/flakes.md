# 0.18.1 cloud lane: flakes (flake, then spendflake)

Base: `main` at 9a95053. Host: Linux, bash 5.2.21, tmux 3.4, 4 CPUs.
Bash 3.2.57 could not be built: this environment's network policy refuses ftp.gnu.org and
ftpmirror.gnu.org (proxy 403), so no tarball reached the SHA-256 check. Both mechanisms were found
by reading the code, then shown with deterministic tests that fail on the base and pass after.

## flake: `test_factory_flow` "setup default: t1 --plan su2"

### Mechanism (product)
`_ff_run_land` (factory-flow.sh) decided whether `land` supports `--setup` with

    { declare -f _land_run; declare -f _land_usage; } | grep -q -- '--setup'

With `pipefail` set, this check fails in two ways. `pipefail` is set in the test, and in production
it can come from a caller or an inherited `SHELLOPTS`.
1. `grep -q` exits on its first match. `_land_run`'s body is about 29 KB and mentions `--setup`
   near the top. If `declare -f` is still writing when grep exits, the write gets SIGPIPE (141), and
   `pipefail` reports the pipeline as failed. `plan run --auto-land --setup CMD` then called
   `land` without `--setup`, which matches the Mac failure exactly (`landargs` = `t1 --plan su2`).
   Whether this happens depends on timing and the pipe buffer size, so a smaller pipe buffer or a
   loaded machine makes it more likely.
2. With `_land_usage` undefined, the group's last command returns 1, so `pipefail` fails the
   pipeline whatever grep found. The su3 "older land" check passed on main only because of this.
   `_land_run` (which supports `--setup`) was still defined there.

### Fix
`_ff_run_land` captures both bodies with `$(...)` and matches them with a `case`. There is no pipe,
so there is nothing to SIGPIPE. The su3 test now models a real older land: neither body mentions
`--setup`. A new check builds a `_land_run` of more than 64 KB under `pipefail`, with `_land_usage`
unset, and asserts that `--setup` is passed.

### Before / after
- Unit test of the base `_ff_run_land` with a 90 KB `_land_run`: `--setup` kept 6/10 times with
  `_land_usage` present and 0/10 with it absent. With the fix: 10/10 and 10/10. The older-land case
  is correct before and after.
- `test_factory_flow.sh` (new test) on the base product: **216 passed, 1 failed** (`setup detect
  under pipefail: t1 --plan su3`).
- `test_factory_flow.sh` on the fix, 10 runs back to back, `nice -n 10`: **10/10 clean, 217/217
  each** (387–449 s per run).

## spendflake: `test_spend_attack` "unreadable pick ... selected swe-2-1-high, not swe-1-7-high"

### Mechanism (product)
After a Devin `session model` switch, `_osrc_dv_model_verify` (lib/spend-paths.sh) read the
**last 3 non-blank lines of the pane** for a catalog id, three times, one second apart. The pane
scrolls, so until the TUI has drawn its response to *this* switch, those lines are still the
previous switch's output. In the test that output is `model: swe-2-1-high` (the fuzzy-mismatch step)
and its restore. If the stub's redraw takes longer than the ~3 s verify window under load, the
verifier reads the previous step's footer and reports "selected swe-2-1-high". The pick file was not
stale; the screen was. Both outcomes fail closed (rc 1 and restore), but the reported pick is false.
A real line-mode TUI whose new output holds fewer than 3 lines would leave stale ids in the window
even after it redraws.

### Fix
`_managed_session_model` takes a mark before it sends the switch keys (`_osrc_pane_mark`:
`history_size + cursor_y`, only when the pane is not on the alternate screen). The verifier then
reads only the lines written at or after that mark (`_osrc_pane_since`, `capture-pane -S
<mark - history_now>`). Full-screen (alternate-screen) TUIs redraw in place and keep the
bottom-lines read. If tmux cannot report the formats, the old behaviour is kept. The test stub gains
`$LOG.pickdelay`, and the unreadable-pick step holds its redraw back 6 s, past the verify window, so
the stale footer is always on screen when the verifier reads it.

### Before / after
- New test against the base product: **68 passed, 1 failed**, with the Mac message word for word:
  `model:unreadable pick left in place (rc=1): ERROR: session model: the Devin picker selected
  swe-2-1-high, not swe-1-7-high`.
- `test_spend_attack.sh` on the fix, 10 runs back to back, `nice -n 10`: see the run table below.
  The first fixed run (before the series) was also 69/69.

## Run counts
| run | rc | seconds | result |
|---|---|---|---|
| base-ff | 1 | 430 | test_factory_flow: 216 passed, 1 failed — FAIL: setup detect under pipefail: t1 --plan su3| |
| fix-ff-1 | 0 | 414 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-2 | 0 | 428 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-3 | 0 | 431 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-4 | 0 | 449 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-5 | 0 | 422 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-6 | 0 | 403 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-7 | 0 | 387 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-8 | 0 | 392 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-9 | 0 | 393 | test_factory_flow: 217 passed, 0 failed |
| fix-ff-10 | 0 | 392 | test_factory_flow: 217 passed, 0 failed |
| fix-sa-1 | 0 | 145 | RESULT: 69 passed, 0 failed |
| fix-sa-2 | 0 | 144 | RESULT: 69 passed, 0 failed |
| fix-sa-3 | 0 | 145 | RESULT: 69 passed, 0 failed |
| fix-sa-4 | 0 | 145 | RESULT: 69 passed, 0 failed |
| fix-sa-5 | 0 | 145 | RESULT: 69 passed, 0 failed |
| fix-sa-6 | 0 | 144 | RESULT: 69 passed, 0 failed |
| fix-sa-7 | 0 | 147 | RESULT: 69 passed, 0 failed |
| fix-sa-8 | 0 | 144 | RESULT: 69 passed, 0 failed |
| fix-sa-9 | 0 | 145 | RESULT: 69 passed, 0 failed |
| fix-sa-10 | 0 | 147 | RESULT: 69 passed, 0 failed |
| fix-reverdict | 0 | 1 | RESULT: 9 passed, 0 failed |

Totals: factory_flow base 0/1 clean (new check fails); fix 10/10 clean. spend_attack base with the new test 0/1 clean (68/1, Mac message); fix 10/10 clean (plus 1 earlier run, 69/69). Suite total: base 216/217 and 68/69; fix 217/217 and 69/69 in every run.

## Other checks
- `python3 scripts/check_file_size.py --base origin/main`: OK. Both changes are line-neutral in the
  files that are already over the limit.
- `bash -n` on every changed script: OK.
- `test_reverdict_residuals.sh` (greps `_managed_session_model`): 9 passed, 0 failed.

## Round 3

### Pane read after a Devin switch: full history and in-place repaint (review r2)

The row mark (`history_size + cursor_y`) stopped following the marked line in two cases, and the
verifier then read nothing and undid a correct switch:
1. The pane's history was full (`history_size` = `history_limit`). The size stops growing while
   lines still scroll, so the start row pointed below the new reply.
2. The TUI repainted its frame on the same rows (cursor up + erase line) with the cursor parked
   under the frame, so the new footer landed above the marked row.

Fix (lib/spend-paths.sh only; outsourcerer.sh unchanged):
- `_osrc_pane_mark` now returns the row on line 1 and a copy of the visible pane after it. The row
  is `-` when the history is already full, or when tmux cannot report `#{history_limit}`. An
  alternate-screen pane, or a tmux that lacks the formats, still gets no mark (main's read).
- `_osrc_pane_since` reads from the row only while the history is below its limit; otherwise it
  returns nothing.
- When the row read holds no catalog id, the verifier reads `_osrc_pane_new`: the visible non-blank
  lines that were not on the pane before the keys. Each line in the copy cancels one equal line
  now, so an earlier footer is left out wherever it scrolled. The verifier's id rule is unchanged
  (last 3 non-blank lines, last catalog id wins). It is now a helper, `_osrc_dv_pane_id`.
- Fail-closed behaviour is unchanged: rc 0 only when the id read equals the gated id; an empty read
  restores the recorded model and returns 1.

Known limit, fails closed: if the pick's footer text is identical to a line already on screen
before the keys, and the old copy scrolled off the visible pane during the switch, both reads come
back empty. The switch is then reported UNVERIFIED and undone, never confirmed.

Test: `tests/test_pane_mark.sh` (new, registered in conformance.sh). It runs a private tmux server
with `history-limit 10` and covers a full-history scroll, an in-place repaint to the gated id, an
in-place repaint to another id, a stale footer with no redraw yet (both on a short pane and on a
full history), and no mark.
- Before the fix (ccba639 lib): **3 passed, 5 failed**. Both review inputs read as UNVERIFIED and
  were undone, and the in-place repaint to another id was not named.
- After: **6 passed, 0 failed**, 4 runs in a row.
- `test_spend_attack.sh` after the fix: see the run line below. `test_launch_sites.sh`: 23 passed,
  0 failed. `check_file_size.py --base cloud/osrc0181-flakes`: OK. lib/spend-paths.sh is 271 lines.
- bash 3.2 was not available here; the new code avoids assoc arrays, mapfile, case-in-$( ) and pipes
  into `grep -q`. `awk` does the line diff, and the `$'...'` strings are bash 3.2 syntax.
- Run line: `test_spend_attack.sh` (one run, `nice -n 10`): **69 passed, 0 failed**, rc 0. Its
  unreadable-pick and fuzzy-mismatch cases go through the new reads.

## Round 4

### Pane read fallback: judge footer ids, not changed lines (review r3)

Mechanism: round 3's `_osrc_pane_new` diffed whole lines. A line still naming the old id counted
as new when any other character on it changed, and its id was accepted on the first poll:
- A: an in-place repaint of `model: new-model  ctx 12%` to `ctx 13%` (no pick landed),
- B: the same footer printed again with `ctx 13%` on a full-history pane,
- C: the typed filter (the gated id itself) echoed in the prompt while the footer still showed
  `model: old-model`. A fourth shape, the echo on a prompt drawn below the footer, failed the same way.

Change (lib/spend-paths.sh only; outsourcerer.sh unchanged). The fallback was fixed, not removed.
`_osrc_pane_new <pane> <mark> <ids>` now returns an id, or nothing, by these rules:
1. Only footer lines count: `model: <id>` after any leading border or blank, with the id in the
   catalog. A prompt or search box echoing the typed id is never read as a footer.
2. The candidate is the last footer id on the visible pane now.
3. It is returned only when the mark's copy had a footer AND none of that copy's footers named the
   candidate. The pane must have moved from another model to this one after the mark.
So a footer already on screen, repainted or reprinted with any counter, spinner or clock beside it,
reads as nothing, and the switch is reported UNVERIFIED and undone. A re-assert of the model already
shown also reads as nothing and is undone to the recorded model (fail closed). A failed mark capture
leaves no footer in the copy, so the fallback reads nothing.

Known limit, fails closed: a Devin footer that is not shaped `model: <id>`, or that was not visible
when the mark was taken, never confirms through the fallback. The switch is then undone.
Not changed in this round: the row read (`_osrc_pane_since`) that runs before the fallback.

Evidence (bash 3.2.57, private tmux server, `history-limit 10`, 80x24):
- tests/test_pane_mark.sh has 4 new cases (A, B, C, and C with the echo below the footer). Each must
  return rc 1, name the switch UNVERIFIED and restore old-model.
- 4a8e049 lib + new tests: **6 passed, 4 failed**. A, B, C and the echo-below case all returned
  rc 0 (verified).
- After: **10 passed, 0 failed**, 3 runs in a row. A, B, C and the echo-below case return rc 1 and
  restore old-model. The full-history and in-place positive cases still confirm. The other-model
  repaint is still named and undone.
- test_spend_attack.sh: **69 passed, 0 failed**. test_no_pipe_grep_q.sh: pass.
  test_no_pipe_grep_q_fixtures.sh: **31 passed, 0 failed**. check_file_size.py --base origin/main: OK.
  lib/spend-paths.sh is 281 lines.
