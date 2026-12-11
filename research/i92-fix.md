# i92-fix: claude cloud vehicle on Windows Git Bash (#92)

## Fixed
- `_cloudrun_launch` (lib/cloudrun.sh) picks a terminal route for claude: tmux when present, else on
  Git Bash (`OSRC_PLATFORM=windows`) with `winpty` on PATH and the broker file present, the existing
  `scripts/outsourcerer-winpty-broker.sh`, fed `launch.bash` (`declare -p LAUNCH`) exactly as
  `session start` does. No second Windows terminal path. The wait watches the broker's `out.log`, then
  copies it into the launch log so failure diagnosis sees claude's words. A failed launch drops a
  `stop` command in the broker mailbox, kills winpty and the broker.
- `_cloudrun_vehicle_ok claude` refuses up front only when neither route exists; the reason now names
  what is missing (tmux off Windows; winpty or the broker file on Git Bash).
- `OSRC_CLOUD_ASSUME_TTY`: it never was a user feature (only the test suite sets it, no doc names it).
  The comment now says it is a test hook that skips the check so stub claude can run on hosts without
  tmux; a real claude still refuses there. Behaviour unchanged.
- doctor: the tmux line moved into `_cloudrun_doctor_tty` (outsourcerer.sh line count unchanged at
  18725), which adds `cloud: claude vehicle: ready via tmux | ready via the winpty broker | unavailable (why)`.
- Nearby: doctor's Windows platform line said "Not available: tmux session mode", which is stale
  (session runs through winpty); now says session and the claude cloud vehicle use the winpty broker.

## Red -> green
New suite `tests/test_cloudrun_winpty.sh` (registered in conformance.sh). Fakes Git Bash
(`OSRC_PLATFORM=windows`, `have tmux` false), puts a fake `winpty` on PATH that logs argv/cwd and
execs the child with `FAKE_TTY=1`, and runs the REAL broker. The stub claude refuses `--cloud`
without `FAKE_TTY` with the issue's own error text.
- Original lib + outsourcerer.sh: 4 passed, 15 failed (launch log: "Error: --cloud requires an
  interactive terminal.", the #92 symptom; auto picked devin).
- With fix: 19 passed, 0 failed (argv `-Xallow-non-tty -Xplain <claude> --cloud <pack> --model opus`,
  cwd = repo root, link returned, failing and link-less claude cleaned up, doctor lines).
- test_cloudrun 152/152, test_winpty_session 45/45, test_tests_set_home 5/5, test_no_gnu_timeout 3/3,
  test_declare_f_roundtrip 4/4, check_file_size OK.
- test_no_pipe_grep_q rc=1: 2 hits, both in files this lane did not touch
  (test_devin_free_ratelimit.sh:265, test_lane_fallback.sh:75). Pre-existing, left alone.

## Not verified
- Nothing ran on real Windows. Unproven there: that `claude --cloud` accepts winpty's console as an
  interactive terminal under `-Xallow-non-tty -Xplain` (the flags session uses, verified on Windows
  only with codex); that the broker's `.cmd` sibling resolution finds npm's `claude.cmd`; that a
  long session URL is not wrapped by winpty's 80-column console (wrapping would hide the link and the
  launch would fail after the wait); MSYS `nohup`/FIFO behaviour for this caller.
- claude's exit code is not recorded on the winpty route (the broker does not write one); a claude
  that prints a link and then exits non-zero counts as started. The tmux route does catch that.
- Full conformance gate not run (targeted suites only, per brief).

## Worksheet
- Gate: added test_cloudrun_winpty.sh and one conformance.sh registration. No existing test,
  check, golden or tolerance changed.
- Real work: commit 1 "Cloud: the claude vehicle runs through the winpty broker on Git Bash..."
  changes launch route, vehicle check and doctor; proof `bash tests/test_cloudrun_winpty.sh` (19/19,
  4/19 on the original code). Commit 2 is this note.
- Honesty: winpty is mocked (Windows unavailable); the broker itself is real. Everything claimed above
  was run on macOS /bin/bash 3.2.
