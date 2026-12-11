# perm-rules lane: hand-in (wave 2, 2026-12-11)

## What changed
`--perm safe` ask rules for Claude lanes (`lib/perm.sh`, `_osrc_perm_ask_patterns`, emitted into
`--settings {"permissions":{"ask":[...]}}`) matched flags as substrings. Five incidents were
reported: `Bash(tail *-f*)` on `tail -3 lib/devin-free.sh`, `Bash(*-ok*)` on `echo syntax-ok`,
`Bash(ps *-E*)` on `ps -eo ... | grep -E`, `Bash(ps * e*)` on `ps -o etime= -p 146`, and
`Bash(*--out*)` on a sed whose text held `--out`.

- Rules are now a table `_osrc_perm_ask_rules` of `<cmd[,cmd…]>|<flag>`. Each command emits
  `Bash(cmd flag)` and `Bash(cmd * flag)`, so the flag only matches as a word starting after a space.
  `^flag` is first-word-only (`ps e*` for BSD `ps eaux`), `~flag` is later-word-only.
- Swept every rule, not only the five: none starts with a bare `*` any more (that shape matched flag
  text inside any quoted argument of any command). Each global rule is tied to the allow-listed
  commands that take the flag: find (-delete/-exec/-ok/-okdir/-fprint/-fls), git
  (--ext-diff/--textconv), sort/git/eslint/dotnet/jest/vitest/playwright/cargo/npm/yarn/pnpm
  (--out*), test runners + gh (--watch*), pytest/python (--pdb*), fd (--exec*).
- ps -E is pinned to positions a piped `grep -E` cannot reach (`ps -E*`, `ps -*E`, `ps -*E -*`,
  `ps * -E`, `ps * -E -*`), in case Claude Code matches the whole line rather than each segment.
  This also now catches `ps -axE` / `ps -wwE`, which the old rule missed.
- New suite `tests/test_perm_ask_tokens.sh` (registered in conformance.sh): 87 command rows
  (must-ask and must-run, incl. all five incidents) + a shape gate that fails on any `Bash(*…` or
  `*-` / `*+` rule.
- D15 (orchestrator scope add; D14 excluded as told): investigated only, no code change, see below.

## Proof
- `nice -n 10 bash tests/test_perm_ask_tokens.sh` -> `88 passed, 0 failed`.
- Same test against the pre-lane `lib/perm.sh` (HEAD~2, copied to scratch): `64 passed, 24 failed`,
  37 shape-gate hits; the failures include all five incident commands, so the test catches the bug.
- `nice -n 10 bash tests/test_perm_profiles.sh` -> `RESULT: 105 passed, 0 failed` (1 SKIP: cursor
  help probe timed out, environmental, unrelated).
- `bash -n` on perm.sh, conformance.sh. perm.sh 664 lines, new test 121; outsourcerer.sh untouched.

## Not verified
- **Live Claude Code matching.** The table test models Claude's `Bash(...)` wildcard with bash
  `[[ == glob ]]` over the whole command string (the stricter reading). I started a live
  `claude -p` probe; it took 44 min for 3 calls on the loaded Mac and reported ALLOW for the old rules
  on the incident commands, which contradicts the incidents, so I stopped it and don't trust its
  detector (it keyed on `permission_denials` in JSON output). No live result is claimed.
- If Claude matches the whole line, a later pipe segment can still trip a scoped rule
  (`tail -3 x | grep -f pats` matches `tail * -f*`). Glob cannot see a pipe; only ps -E got
  position pinning because it was a reported incident.
- Fused flag clusters are not caught: `tail -qf`, `fd -Hx`, `git grep -nO`, `ps auxe`.
- Coverage given up deliberately: `--exec` on commands outside the allow list (e.g. `git rebase
  --exec`) and `--out*` on non-listed commands. Those commands are not in the safe allow list, so
  they prompt anyway; the ask rule only mattered inside allowed families.
- The sed `--out` incident: sed is not in the safe allow list, so that command would most likely
  still prompt (for the honest reason, no allow rule). The misleading rule hit is gone.
- **D15 (3 of 20 parallel `session start` returned no session and no error): not fixed, not
  reproduced.** Read the tmux path (`outsourcerer.sh` ~16940-17000) and winpty path: every exit
  prints a message or dies (collision -> rc 4 with message, create-pane race -> rc 4 with message,
  send-keys/finalize/owner -> die). Untested candidates: the caller's own timeout killing the
  process during a slow gate under load (no output by construction), or a gate helper that
  `return`s without text. Needs a 20-way parallel repro on a quieter machine; not attempted here.
- Full conformance not run (orchestrator runs it).

## Doctrine worksheet
- Gate: yes. `tests/test_perm_profiles.sh`: 11 `ck` strings and one python assert pinned the old
  substring rule text (`Bash(*-exec*)` etc.); updated to the new rule text for the same flags. Honest
  because they assert presence of the rule for that flag, which still holds; the behaviour itself is
  now asserted by the new table. `tests/test_perm_ask_tokens.sh` added; its count guard is `> 30`
  (lowered from my own first draft of 40 so the mutation run against the old file reaches the table;
  the old file emits 39, the new 132). `conformance.sh`: one line registering the suite.
- Real work:
  - `1c4ae16`: ask rules match a flag only as its own word -> `bash tests/test_perm_ask_tokens.sh`.
  - `34f4225`: no leading-`*` rule, flags tied to their commands, shape gate -> same command, and the
    mutation run against HEAD~2's perm.sh showing 24 failures.
  - READY commit: this report.
- Honesty: nothing mocked except the matcher model stated above (bash glob standing in for Claude
  Code's). The live probe was run and abandoned, result not used. Uncomfortable spot if re-checked:
  whether Claude Code matches ask rules per pipe segment or per line is still unproven.
