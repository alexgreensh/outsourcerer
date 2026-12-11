# install-fix lane: torture H9 (install-cli launcher path quoting)

## Finding H9: real, fixed red to green

`_osrc_launcher_render` quoted the baked script path with `printf %q`, then spliced it in with
`awk -v baked=...`. `awk -v` runs escape processing on its value, so `\ ` became a space and `\$` a
bare `$`. The wrapper line `baked=...` was then unquoted shell: a space split the path (launcher exits
127), and `$(...)` or backticks in the path ran on every launch. A path with `'` or `"` produced a
wrapper sh could not parse at all.

Fix (`lib/launcher.sh`, `_osrc_launcher_render`): quote with POSIX single quotes (`'` becomes
`'\''`), which hold any byte literally, including a newline, and are valid in every sh. Values reach
awk through `ENVIRON`, which does no escape processing, and are spliced with `index`/`substr` (no
`gsub`, so `&` and `\` are literal). Bash 3.2 keeps backslashes in a literal `${x//pat/rep}`
replacement, so the replacement text sits in a variable. Rendering can no longer fail, so the
"characters a shell wrapper cannot hold" refusal was unreachable and is gone. Paths with newlines,
refused before, now install and work.

## Test

`tests/test_first_run.sh` section 2b. For five install paths (`John Smith`, `x$(touch PWNED)y`,
``a`touch PWNED`b``, `it's "q" \ $HOME *`, and one containing a newline), it runs the real
`cmd_install_cli --dir` from that path and checks:
the launcher runs that script with args intact (`go "a b"`), no `PWNED` file appears, install-cli
reports the real path, and the wrapper passes `sh -n`.

## Red to green

- RED on the old code: `first run: 38 passed, 7 failed`. Space: rc=127
  (`line 4: Smith/skills/...: No such file or directory`). `$(...)` and backticks: `path ... was
  executed` (PWNED created) and rc=127. Quotes: rc=2 sh syntax error.
- GREEN: `first run: 49 passed, 0 failed` (45 before the newline case was added, then 49).
- Extra check, not in the suite: the rendered wrapper for all five paths, run under `dash`
  (strict POSIX, what Linux `/bin/sh` usually is): rc=0, `REAL go a b`, nothing executed.

## Suites run

- `tests/test_first_run.sh` (the suite that owns install-cli): 49/0 under /bin/bash 3.2.
- `bash -n lib/launcher.sh`, `shellcheck -s bash lib/launcher.sh` (only pre-existing SC2016 info
  on intentional single-quoted `$PATH` hints).
- `scripts/check_file_size.py`: OK. launcher.sh is 169 lines; outsourcerer.sh untouched.

## Not verified

- The full conformance run (brief says targeted suites only). No other suite references the launcher.
- Linux end to end: only the wrapper was run under dash on macOS; no docker/Linux install-cli run.
- Windows/Git Bash.

## Worksheet

- Gate: changed `tests/test_first_run.sh` only by adding section 2b (new assertions); nothing removed
  or loosened. No CI, golden or profile file touched.
- Real work: one commit. Behaviour: install-cli writes a launcher that works from any install path
  and never evaluates it. Proof: `bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_first_run.sh`.
- Honesty: the first draft of the test set `SCRIPT_PATH` before sourcing, which the engine resets,
  so its first red was the harness, not H9; fixed the harness before taking the RED reading above.
  No mocks of the code under test (the installed target script is a stub that echoes its args).
