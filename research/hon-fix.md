# hon-fix: honesty guard hardening (torture H7, M4, M5)

New suite: `tests/test_honesty_hardening.sh` (registered in conformance.sh). Before the fix: **2 passed, 12 failed**.
After: **14 passed, 0 failed**. Only the two baseline checks passed on the old code.

| # | Finding | Test (red on old code) | Fix |
|---|---------|------------------------|-----|
| H7 | `diff.noprefix=true` in the lane's `.git/config` blinds the guard (paths lose 2 chars, `sts/test_api.py`), so H12/H13/H15 never fire at READY | READY with noprefix: old rc=0, no findings. Now the same 2 H12 findings, rc=1. Also covered: the untracked-file `--no-index` leg (old `sts/test_new.py`), mid-run under noprefix, and `diff.suppressBlankEmpty` (old H03 reported at line 5 instead of 9, because blank context lines dropped out) | `lib/guards.sh` `_osrc_guards_rawdiff`: explicit `--src-prefix=a/ --dst-prefix=b/` plus `-c diff.suppressBlankEmpty=false`, used by all 3 diff calls (tracked, untracked, mid-run). `diff.mnemonicPrefix` was already harmless (same 2 chars), and stays covered by a test |
| M4 | Mid-run wrote `head` even after a guard crash or timeout, so that commit was never re-checked. `honesty.py` exited 0 on a missing or unreadable diff | honesty.py with no diff env and with a missing file: old rc 0, now 2. Mid-run with a crashing guard (rc 3), a hanging one (2 s bound), and a bare rc 1 with no `MODE:` line (traceback): old code recorded head every time. Next real pass: event appended, head recorded | honesty.py returns 2 and says why on stderr. `_osrc_honesty_midrun` records head only for rc 0, or rc 1 with the closing `MODE:` line. The crash and timeout cases use a stand-in guard script, because the code under test is the wrapper's rc handling |
| M5 | Mid-run ran without `OSRC_GUARD_MODE_DEFAULT` / `OSRC_GUARD_LANE`, so it said "observe" for IDs that block at READY, and H11 could not find the lane's proof.json | H12 mid-run with no guards.conf: old `observe`, now `enforce` (matches READY). A RESULT claiming rc=0 against a proof.json with ok=false: old code gave no event, now H11 fires | New `_osrc_guards_mode_default` in guards.sh, used by READY and mid-run alike. Mid-run passes `OSRC_GUARD_LANE=<id>` and `OSRC_HOME`, and resolves the mode against the built-in guard path, so the built-in defaults apply |

## Suites run (all green after the fix)
- test_honesty_hardening 14/0 (old code 2/12)
- test_honesty 120/0, test_honesty_wire 10/0, test_honesty_life 20/0, test_guards 72/0
- test_no_pipe_grep_q PASS, scripts/check_file_size.py OK

## Not verified
- Full conformance run: only the suites that own the touched code ran.
- The timeout path uses a 2 s bound against a sleeping stand-in, not a real 120 s hang of honesty.py.
- Other diff-shaping config: `diff.relative` does not matter because guards run from the top level. `diff.context` and `diff.algorithm` only change hunk shape, so I left them out.
- Pre-existing and left open: if a repo overrides `honesty.py` in `.outsourcerer/guards/`, READY runs that override but mid-run still runs the built-in one.

## Worksheet
- Gate: I added one test file and registered it in conformance.sh. I changed no existing test, check, golden or tolerance.
- Real work: one commit. It changes the behaviour above, and `bash tests/test_honesty_hardening.sh` proves it.
- Honesty: the crash and timeout guards in M4 are stand-in scripts. That is deliberate, because what's under test is the mid-run wrapper. Everything else runs the real guard and the real CLI.
