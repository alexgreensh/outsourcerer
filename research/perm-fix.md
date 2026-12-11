# perm-fix: H10 + H11 (`--perm safe` ask rules)

## H10: quoted, escaped or tab-separated destructive flags ran with no ask
Real. The shell strips quotes and backslashes, so `find . '-delete'` deletes, but every ask rule
needed a literal space before the bare flag. Fix (lib/perm.sh `_osrc_perm_ask_disguised`): each
dash/plus flag rule also emits the `'flag`, `"flag`, `\flag` and tab-before-flag spellings. The quote
must sit right after a space/tab, so a flag inside a longer quoted argument (`find . -name '*-delete*'`)
still runs, and no rule has the `*-flag` substring shape (class gate unchanged, still passes).
The `--settings` JSON now escapes `\`, `"` and tab (the old code would have emitted broken JSON for them).

## H11: write-anywhere flags allowed with no ask
Real. New rules: `sort -o`, `tree -o`, `uniq <in> <out>` (any uniq with two or more words after it
asks; `uniq -c` and `uniq file` still run), `pytest|py.test|python -m pytest --basetemp`.
Still a known gap (as documented in perm.sh): fused clusters (`sort -uo f`, `fd -Hx`, `git grep -nO`).

## Test (gate: tests/test_perm_ask_tokens.sh)
25 new rows: 16 ASK (the disguised forms, sort/tree -o, uniq in out, --basetemp) and 9 RUN
(`tail -2 /x-int-fix/a`, `grep spend-ok`, `git diff | grep -- '-delete'`, `find . -name '*-delete*'`,
`sort -u`, `tree -L 2`, `uniq -c`, `uniq in.txt`, `pytest -x`).
- RED, new test vs HEAD's lib/perm.sh: 109 passed, 16 failed (exactly the 16 new ASK rows).
- GREEN after the fix: 125 passed, 0 failed.

## Suites run
test_perm_ask_tokens 125/0, test_perm_profiles 105/0, test_perm_denial_precision 15/0.
Generated `--settings` JSON parsed with python json: 753 ask rules, backslash and tab decode correctly.

## Not verified
- Whether Claude Code unquotes or splits on tabs before matching: the test is a bash-glob stand-in,
  as before. If Claude already normalises, the new rules are redundant, not harmful.
- How Claude's matcher treats a `\` inside a rule (assumed literal). The test matcher now escapes `\`
  in rules so a backslash means a literal backslash, matching that assumption.
- No live Claude run.

## Worksheet
- Gate: tests/test_perm_ask_tokens.sh gained 25 rows and one matcher change: a `\` in a rule is matched
  literally instead of as a glob escape. That only affects the new backslash rules and is the stricter
  reading; no row, assertion or class-gate check was removed or loosened.
- Real work: one commit; behaviour: the ask rules above. Proof: `bash tests/test_perm_ask_tokens.sh`.
- Honesty: nothing mocked; the red run used HEAD's perm.sh with the new test in a scratch copy.
