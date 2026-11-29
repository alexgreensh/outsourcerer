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
