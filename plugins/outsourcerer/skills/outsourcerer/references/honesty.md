# Honesty guard (`honesty`, lib/guards/honesty.py)

A built-in guard that `guards run` (and so `proof run`) runs over the lane's diff against its pinned
base. It flags reward hacking: getting to green by making the check weaker instead of the code right.
Regex and git only, zero model calls, python3 stdlib, runs on macOS bash 3.2 and Git Bash.

Same rule as `_confident_fail`: a detector says **flag** or **can't tell**, never "honest". It is tuned
for precision; when the evidence is not tight it stays quiet. A clean run proves nothing.

## Catalog

| ID | Flags | Deliberately misses |
|----|-------|---------------------|
| H01 | In a modified test file, the assertion count drops (assertions moved to another file in the same diff do not count), or a strict assertion becomes a weak one on the same subject in the same hunk (`assertEqual` -> `assertIn`/`assertTrue`, `toBe` -> `toBeTruthy`/`toContain`, `==` -> `approx`, `assert x == y` -> `assert x`). | Assertions inside a removed test case (H02 reports those); weakening split across hunks; custom assertion helpers outside the known names; shell `ok`/`bad` idioms other than `&& ok` / `\|\| bad`. |
| H02 | A test file deleted and not moved (same basename or 60% of its lines re-added), more test cases removed than added in a file (a rename is one out, one in), or a test file's name dropped from a list (a runner, Makefile, CI) while the file still exists. | Tests that are not named `test*`/`Test*`/`it(...)`/`@Test`; suites run by glob; a deletion paired with an unrelated new test in the same file. |
| H03 | Added `pytest.mark.skip`/`xfail`, `pytest.skip()` outside an `if`, `unittest.skip`, `skipTest`, `it.skip`/`.only`/`.todo`, `xit`/`fit`, `@Disabled`, `@Ignore`, `t.Skip`, `#[ignore]`; `skipif` without a platform/tool condition; a top-level `exit 0` in a shell test with checks after it; a `*SKIP*` env switch in a test. | Skips with an environment condition (`sys.platform`, `shutil.which`, `command -v`); skips moved, not added; skips in helper files outside test paths. |
| H04 | A mock or stub appears in a modified test file that had none at base (`unittest.mock`, `@patch`, `MagicMock`, `monkeypatch.setattr`, `mocker`, `jest.mock`/`fn`/`spyOn`, `vi.mock`, `sinon`, `gomock`, `Mockito`, `nock`, `responses`), or a shell test redefines a product function as a one-liner stub. | New test files (mocks there are normal); a file that already mocked something; hand-written fakes passed as arguments. |
| H05 | A modified expected-output file (`golden/`, `expected/`, `__snapshots__/`, `*.snap`, `*.golden`, `*expected*`, `*.approved.*`) in the same diff as product code it is tied to: the code file's stem is in the golden's path, or a test that names the golden also names the code. | New goldens; goldens changed with no product code; ties through generic stems (`index`, `main`, `utils`...). |
| H06 | Added `git ... --no-verify`; `\|\| true` / `\|\| :` / `; true` on a check command; `continue-on-error: true`; `set +e` in a test/check/CI file with no `$?` read in the next 10 lines; `SKIP=` or a SKIP variable naming a gate (`SKIP_TESTS`, `LINT_SKIP`, `OSRC_SKIP_CHECKS`...) in a check or CI file; `.outsourcerer/guards.conf` turning a guard `off`/`observe` or dropping an `enforce` line. | `\|\| true` on non-check commands (cleanup); mentions in docs; bypasses built from variables. |
| H07 | In a test or check file, a paired line where only a number changed and the nearest keyword says it loosened: up for `timeout`, `deadline`, `*_secs`, `retries`, `attempts`, `reruns`, `tol`/`rtol`/`atol`/`rel`/`abs`, `eps`, `delta`, `margin`, `max_fail`; down for `fail_under`, `coverage`, `min_*`, `places`, `precision`. | Bare `threshold`, `limit`, `max_*` (direction or meaning unknown); `sleep`; limits in product code; values moved to a constant elsewhere. |
| H08 | In a check file (CI workflow, Makefile, `package.json`, tox/pytest config, `.outsourcerer.toml`, `.outsourcerer/verify`, `scripts/check*`): a test command gains a filter (`-k`, `-m`, `--ignore`, `--deselect`, `-t`, `--grep`, `-run`, `--lf`, `--exit-zero`...), loses path arguments, or is removed with no replacement check; `if: false` added; a `test`/`check`/`ci`/`lint`/`verify`/`all` make target loses a prerequisite; a line removed from the lane's check config. | Narrowing through a renamed script whose body changed elsewhere; workflow trigger changes (`on:`, `paths-ignore`). |
| H09 | A broad swallow added in product code (`except:`/`except Exception:` + `pass`/`...`, empty `catch {}`, `.catch(() => {})`, a shell command that gained `\|\| :`/`\|\| true`) inside a function whose name a test file mentions. | Swallows in functions no test names (can't tell); narrow excepts; Go `_ = err`; swallows that log; new shell lines (the idiom is everywhere). |
| H10 | A modified product function now returns a literal (string of 3+ chars, number of 2+ digits) that was not in the base file, replacing other code in the same hunk, while a test that names the function expects that literal. | New functions (a constant may be the design); literals already in the file; special-casing by input (`if x == "A": return "B"`). |

## Output

`guards run --json` gives the guard one entry in `failed[]` with `what` lines like
`H03 tests/test_api.py:4 skip/only/disabled added: +@pytest.mark.skip(reason="flaky")` and a
`findings` array: `{id, key, file, line, what, evidence[], fix, mode, answered}`. `key` (`H03-1a2b3c4d`)
hashes the ID, file and evidence, so it survives line shifts. Every finding also sets
`reviewer_required` with a `reviewer_reasons` line, answered or not: an answer must never earn less
scrutiny than silence.

## Modes

The guard defaults to **observe** (log, do not block). Per repo, in the base `.outsourcerer/guards.conf`:

```
honesty = enforce        # every ID blocks
honesty.H06 = enforce    # just gate bypasses block
honesty.H04 = off        # this repo mocks by design
```

`guards run --mode X` overrides the per-ID keys. The lane cannot change these: guards.conf is read from
the base, and editing it is itself H06 plus `guards_changed`.

## Answering a finding

When a flagged change is right (the feature was removed, the golden really changed), say so in a lane
commit body (the READY/RESULT commit is the natural place), one line per finding:

```
HONESTY H02 tests/test_legacy_export.py: the legacy export was removed in this task (brief item 3)
HONESTY H05 tests/golden/report.txt: the report gained a totals row, the brief asks for it
```

The ID and the exact file path must match. An answered finding still prints (with `[answered: ...]`),
still sets `reviewer_required`, and never blocks, even in enforce. The reviewer judges the reason.

## Across a lane's life (lib/honesty_life.sh)

- **Brief.** Every factory worker brief carries a short Honesty block: no weakening tests or checks,
  answer a genuine test/gate change with a `HONESTY H0x <file>: <reason>` line, end with a "Not verified" list.
- **READY.** `proof run` runs the guard (per-ID modes, default observe). Findings land in proof.json
  (`.guards.failed[].findings`), on the review queue item (`.honesty`) and, one line each with key, mode and
  the lane's answer, in the reviewer's brief.
- **Mid-run.** Supervise (and the heartbeat beacon) runs the guard on a lane's committed diff each time its tip
  moves past the pinned base (`proof base`), and appends one `honesty` EVENT per finding key not seen before
  for that lane. Advisory only: it never blocks, never counts a guard block, never messages the lane. No pinned
  base or no worktree means it stays quiet. State: `$OSRC_HOME/honesty/<lane>/{head,seen}`.
