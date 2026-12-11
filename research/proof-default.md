# Lane proof-default: proofs actually check something

## Why every proof said "none"
All 185 proof.json files in this Mac's proof folder that carry a method say `none | remote | "no check configured: ..."`
(`jq -r '[.method,.source,.reason[0:50]]|@tsv' ~/.outsourcerer/proof/*/proof.json | sort | uniq -c`).
They all come from one place, `osrc_proof_remote_ready`: a cloud lane's READY with no `--done-when`
and no `.outsourcerer/verify` on the base. Locally, `proof run` with no check refused outright. So the fix has
to land on both paths.

## What changed
- **New `lib/proof-detect.sh`** (74 lines). `_osrc_proof_detect <checkout-or-git-dir> <ref>` reads files **at the
  pinned base** (via `git show`, never the lane's worktree). First hit wins:
  `.outsourcerer.toml [factory] check` (same line reader `plan run` uses, never sourced) → `package.json`
  scripts.test (npm's "no test specified" stub skipped; pnpm/yarn/bun chosen by lockfile) → a Makefile `test:`
  target → pytest config (pyproject.toml naming pytest, pytest.ini, setup.cfg `[tool:pytest]`, tox.ini `[pytest]`)
  → `Cargo.toml` → an executable (mode 100755) `tests/conformance.sh`, `tests/run.sh`, `scripts/test.sh` or `test.sh`.
  If the tool a detector needs is missing on this machine (`command -v cargo`, `import pytest`), that detector
  is skipped and named in the why. Otherwise a "command not found" would charge the lane a proof round for
  this machine's setup.
- **`proof run`** (lib/proof.sh `_osrc_proof_run`): with no `--cmd`, base verify or done contract, it detects
  a check. It prints `proof: no check configured; detected \`make test\` from Makefile test target on base
  abc1234. Running it (timeout 900s). Opt out: --no-detect or OSRC_PROOF_DETECT=0.` before running, and
  bounds it with `OSRC_PROOF_DETECT_SECS` (900). The record shows `method tests, source detected:<file>`.
  When nothing is found it refuses as before, and stderr now names every file it looked for.
- **Remote READY** (`osrc_proof_remote_ready` / `osrc_proof_remote_run`): detection runs against the fetched
  base in the lane cache. A hit becomes the lane's check: it runs in the existing throwaway worktree with
  `OSRC_CHECK_TIMEOUT` (900), the check log shows the detected-command line first, and the proof gets
  `source detected:<file>`. A miss records method none as before, and the reason now ends with
  `(looked for .outsourcerer.toml [factory] check, package.json scripts.test, ... at <sha>; found none)`.
- **A lane can't game the check by editing its file**: `_osrc_proof_exec` also diffs the detected file
  base...head. If it changed, then `checks_changed: true`, `check_file_changed: "<file>"` and
  `reviewer_required: true`, and the stamp reads `reviewer must look (the diff edits Makefile)`.
- **Opt out**: `proof run --no-detect`, or `OSRC_PROOF_DETECT=0` (both paths).
- Docs: references/remote-and-review.md (usage line plus one bullet), the CHANGELOG Unreleased line, and
  the proof.sh header and usage. conformance.sh registers `test_proof_detect`.
- File sizes: lib/proof.sh is now 821 lines (was 800; it was not on the shrink-only list), and the new module
  is 74. `python3 scripts/check_file_size.py` → `file-size: OK`.

## Proof (commands + results)
- `nice -n 10 bash tests/test_proof_detect.sh` → **`test_proof_detect: 32 passed, 0 failed`**, rc 0. Fixture repo
  per detector (toml beats package.json and Makefile, npm, pnpm, yarn, npm stub rejected, Makefile, Makefile
  without a test target, each of the 4 pytest configs, Cargo, cargo missing from PATH, runner, non-executable
  runner). End-to-end `proof run` on Makefile (`proved: 4 pass`), toml and runner. `--cmd` stays exclusive.
  A timeout case: `sleep 20` killed at exit 124. `--no-detect` and `OSRC_PROOF_DETECT=0`. A none case that names
  every file plus `--method none` still works. A lane-added package.json is ignored (read from base). A
  lane-edited Makefile triggers reviewer_required with the stamp naming it. Remote: a cloud lane proved by the
  base's `make test` (`proved: 5 pass`), the log shows the command, it gets queued, and the no-check remote
  lane stays method none with "looked for" in its stamp.
  pytest is not installed here, so the 4 pytest cases ran their "skipped, why says so" branch. The "detected"
  branch for pytest was not exercised.
- `nice -n 10 bash tests/test_proof.sh` (still running at hand-in, past the 90-minute deadline): 139+ PASS so far, and 3 FAIL, all in the remote section (`cl2`
  proof.json missing / not queued, `cl3 events`). Load average was 360 to 450. Those tests wait at most 10s
  (`seq 1 50` × 0.2s) for a background check, and rd1 in my own suite needed more than 15s on this box.
  Neither path reaches the new code: cl2 has a base verify and returns before detection, and cl3 has `--done-when`.
  To prove it was timing, I ran test_proof.sh's own remote section verbatim with only the wait stretched to
  600 × 0.5s (scratch copy, not committed): **`remote-slice: 7 passed, 0 failed`**, cl1, cl2 and cl3 all PASS.
  The committed test_proof.sh is unchanged.
- `shellcheck -S warning` on the new lib: clean. On the new test: the same SC1090/SC2034 that test_proof.sh carries.

## Not verified
- The full `test_proof.sh` as a clean green run on this machine. It took more than an hour at load ~400 and
  its 10s remote waits fail under that load (see above). The orchestrator's conformance run is the real check.
- The full conformance suite (forbidden by the brief).
- pytest detection with pytest installed (only the skip branch ran). pnpm, yarn and cargo were checked for
  *selection* only, via stub binaries on PATH. Real `npm test` runs were not exercised end to end
  (detection only), and neither were real `cargo test` runs.
- bash 3.2 is covered: both suites ran as `bash tests/...` with `bash` = `/bin/bash` 3.2.57 (checked with
  `command -v bash; bash --version`). Linux bash was not run.
- Windows (`outsourcerer.ps1`) paths: untouched and unchecked.

## Judgment calls worth a second look
- **A cloud lane's code now runs on this Mac by default** when the base has a package.json/Makefile/etc.
  Before, that only happened with `--done-when` or a committed `.outsourcerer/verify`. The brief asks for it,
  and a base verify already runs lane code by default, so this follows that precedent. It is still a wider
  default. The opt-out is `OSRC_PROOF_DETECT=0`.
- The command is read from the base, but `npm test` / `make test` execute the lane's own copy of
  package.json / Makefile. A lane that rewrites them is caught by `reviewer_required`, not prevented.
- `--method none --reason` is still accepted when a detected check exists (it is a per-run opt-out). Only
  configured checks (verify, done contract) refuse it.

## Doctrine worksheet
- **Gate**: No existing test, check, golden, tolerance or CI file changed. Added: `tests/test_proof_detect.sh`
  plus its line in `tests/conformance.sh`. The stamp text "the diff edits .outsourcerer/" is unchanged when
  .outsourcerer changed, and test_proof's M4 assertion of it is untouched. The 3 test_proof remote FAILs are
  left as they are, not loosened.
- **Real work**: commit 4f252a1, "Proof finds the repo's check by default". The behaviour: `proof run` and
  remote READY detect and run the repo's check. Proof: `bash tests/test_proof_detect.sh` → 32/0. The
  READY commit adds this report.
- **Honesty**: The stubs (pnpm, yarn, cargo) prove only which command gets picked; every "proved" claim
  ran a real command. The remote-slice run was a scratch copy with longer waits, said as such. I'd want a
  re-check of the test_proof timing claim on a calm machine.
