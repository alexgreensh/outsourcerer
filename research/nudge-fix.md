# Lane nudge-fix: H14 (FAN OUT nudge on plain `session start`)

## Finding H14: real, fixed in code (SKILL.md wording sharpened, not reversed)
SKILL.md promises that a brief with several independent deliverables launched as one `session start` prints
`FAN OUT`. Only the bg and auto-detach paths called `_wake_on_finish_hint`, so an interactive lane never nudged.
`session start` takes no task: the brief reaches the lane on `session send`, so the fix checks both
(start only when it was handed text). The promise was right; the code was missing the hook.

Fix:
- `scripts/lib/underused.sh`: new `_osrc_fo_session_nudge <start|send> [args]` runs the existing
  `_osrc_fo_launch_nudge` keyed by the session name. That also writes `$OSRC_HOME/splits/<session>.tasks`, so
  supervise's existing `EVENT underused` (which already checks live tmux lanes) now covers session lanes too.
- `scripts/outsourcerer.sh` `session()`: one call next to the disk gate, before the Windows branch, so tmux and
  winpty both get it. Line count unchanged (appended to an existing line).
- SKILL.md line 45 now names which launches print FAN OUT (`bg`, auto-detached `run`, `session start`/`session send`
  carrying the brief).
- Internal sends (`continue`, the stall autonudge text) are one-liners, so the nudge never fires on them.

## Test (tests/test_underused.sh, section 6b)
Drives the real `session()` dispatcher with tmux, the disk gate and the typing path stubbed:
1. `session send "<4-deliverable brief>"` prints the exact FAN OUT line and writes the split file.
2. `session start -m opus "<brief>"` prints FAN OUT.
3. bare `session start -m opus` and a one-line send: no nudge, no file.
4. `OSRC_FANOUT_NUDGE=0` silences it.

Red on the base code: `underused: 24 passed, 2 failed` (FAIL H14 send, FAIL H14 start; checks 3-4 pass trivially).
Green after the fix: `underused: 26 passed, 0 failed`.

## Suites run (after the fix)
| suite | result |
|---|---|
| test_underused | 26/0 |
| test_fanout | 21/0 |
| test_skill_bundle | 107/0 |
| test_managed_send | 12/0 |
| test_sendq_races | 5/0 |
| test_session_capabilities | 12/0 |
| test_done_contract | 52/1 when run with 8 suites in parallel: `concurrent: 'not-done' 'not-done' in 2s`, a wall-clock bound under load in code this change does not touch. Solo rerun: see below |
| test_disk_policy | killed by my 400 s timeout while 8 suites ran in parallel, no FAIL lines before the kill. Solo rerun: see below |
| `bash -n` outsourcerer.sh, underused.sh; `scripts/check_file_size.py` | OK |

Solo reruns: test_done_contract 53/0 (green). test_disk_policy: NOT PROVEN. Alone it again hit my 560 s timeout (rc 124) with 50 PASS and 0 FAIL lines before the kill. It is a slow suite; whether it finishes green past 560 s is open. My change adds one no-op call in session() for anything but start/send carrying text.

## Not verified
- No live tmux session or real delegate was started: the dispatcher test stubs tmux and the send internals.
- Windows (winpty) path: the call sits before the platform branch, but it was not run on Windows.
- Plain foreground `run` (not auto-detached) still does not nudge. It was outside this finding and was left alone.

## Worksheet
- Gate: no existing test, check, golden or tolerance changed. I only added section 6b to test_underused.sh.
- Real work: one commit. Behaviour change: `session send`/`session start` carrying a multi-deliverable brief print
  FAN OUT and write the split file. Proof: `bash scripts/tests/test_underused.sh` (26/0, was 24/2).
- Honesty: the test stubs tmux, `_osrc_session_send_report`, the cap/model gates and `parse_model`; the nudge,
  the dispatcher and its arg handling are real. test_disk_policy is not proven green (timed out twice, no failures seen).
