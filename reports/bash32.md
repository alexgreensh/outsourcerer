# bash32: cloud lanes run bash 3.2

## Mechanism

Three Mac-only bugs in 0.18.0 passed every Linux cloud lane because those lanes differ from a Mac
in two ways the suites never exercised:

- the interpreter: Linux lanes ran bash 5.x; macOS `/bin/bash` is 3.2.57, whose parser ended a
  `$( ... case ... pat) ... esac ... )` substitution at the first bare `)`;
- the scratch path: a Mac's TMPDIR sits under `/var -> /private/var`, a Linux `/tmp` has no
  symlink, and `tests/lib_scratch.sh` resolved TMPDIR with `pwd -P` in every suite, so the product
  never saw a symlinked path even on a Mac.

## What changed

- `tests/conformance.sh`
  - `OSRC_TEST_BASH=/abs/path/to/bash`: the gate launches every suite with that interpreter, and a
    `bash` shim first on PATH sends nested `bash ...` calls and `#!/usr/bin/env bash` scripts to it.
    Fails closed (gate exits 1 before any suite) for a relative path, a missing or non-executable
    file, or a binary that reports no `BASH_VERSION`. The gate prints `test bash: <path> (BASH_VERSION ...)`.
    Unset: the launch line is the same `bash` as before.
  - In that mode TMPDIR becomes a symlink to a fresh real directory, and `OSRC_TEST_TMPDIR_LINK=1`
    is exported (`OSRC_TEST_TMPDIR_LINK=0` turns the link off, keeps the interpreter switch).
  - `OSRC_CONFORMANCE_SUITES="a b"` runs only those suites (unknown name fails; shard/INT-skip
    filtering still applies).
- `tests/lib_scratch.sh`: keeps a symlinked TMPDIR as given when `OSRC_TEST_TMPDIR_LINK=1`;
  otherwise resolves it as before.
- `scripts/ci/build-bash32.sh <prefix>`: downloads bash-3.2.57 (ftp.gnu.org, `OSRC_BASH32_URL` for
  a mirror, `OSRC_BASH32_TARBALL` for a local copy), checks the SHA-256 pinned in the script (no
  environment override) before extracting, builds with `-std=gnu89 --without-bash-malloc`, and
  checks the result reports 3.2.57. Exit 3 missing tool, 4 download, 5 hash mismatch, 6 build,
  7 wrong version. All tools are checked before any network or disk work.
- `tests/test_bash_mode.sh` (new, in the gate list): inside the gate it checks its own
  `BASH_VERSION`, nested `bash` and the symlinked TMPDIR; standalone it runs the real gate with
  only itself selected under (1) a wrapper interpreter that logs each call, (2) the system bash
  named explicitly, (3) default mode, (4) `OSRC_TEST_TMPDIR_LINK=0`, and (5) bad paths.
- `tests/test_build_bash32.sh` (new, in the gate list): fake gzip tarball (whose `configure` would
  drop a marker) and a junk file via `OSRC_BASH32_TARBALL` and via a `file://` download: rc 5,
  stub tar/make/cc never called, no prefix created. Missing hash tool / cc / make / tar /
  downloader: rc 3. Failed download / missing local file: rc 4. No prefix: rc 2.
- `references/remote-and-review.md`: new "Linux cloud lanes test under bash 3.2" section.

## Before / after

- Before: no way to run the suites under another bash; `OSRC_TEST_BASH` was ignored; TMPDIR was
  always resolved; no bash 3.2 build script.
- After (this Linux container, bash 5.2.21):
  - `bash tests/test_bash_mode.sh`: 19 passed, 0 failed. The wrapper log shows the suite path and
    the nested `osrc-nested-probe` call, so the gate really ran the suite (and its child `bash`)
    through the named interpreter; default mode never touched the wrapper.
  - `bash tests/test_build_bash32.sh`: 16 passed, 0 failed.
  - The mode against 8 real suites: see "Mode run" below.
  - Guard suites on the new files: test_tests_set_home, test_no_pipe_grep_q, test_no_dead_pid_scan,
    test_no_real_browser all green. `check_file_size.py --base origin/main` OK.

## Mode run

`OSRC_TEST_BASH=/bin/bash OSRC_CONFORMANCE_SUITES="test_bash_mode test_build_bash32 test_portable_mtime
test_atomic_mkdir_claim test_lib_symlink_loader test_spend_consent test_disk_policy test_cloud_gate"
bash tests/conformance.sh` (one run, niced, 2m40s): rc=0, `RESULT: 27 passed, 0 failed, 1 skipped`
(the skip is the opt-in live lane matrix). Banner:

```
test bash: /bin/bash (BASH_VERSION 5.2.21(1)-release)
test TMPDIR: /tmp/osrc-conf-tmp.b16LZ5.link -> /tmp/osrc-conf-tmp.b16LZ5
```

All 8 unit suites green end to end under the mode with the symlinked TMPDIR, including
test_spend_consent, test_disk_policy and test_cloud_gate. The full conformance suite was not run.
On this host `/bin/bash` is bash 5.2, so the bash 3.2 parse proof is the Mac run.

## Not done here (for the Mac / orchestrator)

- No real bash 3.2 build: the network policy blocks ftp.gnu.org and every GNU mirror tried (403).
- The pinned SHA-256 (`3fa9daf8...06a4`) is the published value for bash-3.2.57.tar.gz as I know
  it; it could not be checked against a download here. If it is wrong the script fails closed
  (exit 5), never open. Confirm with `shasum -a 256 bash-3.2.57.tar.gz` on the Mac.
- The Mac proof `OSRC_TEST_BASH=/bin/bash` with >= 5 suites: run
  `OSRC_TEST_BASH=/bin/bash OSRC_CONFORMANCE_SUITES="test_bash_mode test_build_bash32 test_portable_mtime test_atomic_mkdir_claim test_lib_symlink_loader test_spend_consent" bash tests/conformance.sh`.
  Suites that compare fixture paths with product-resolved paths may now fail under the symlinked
  TMPDIR; that is the /var case this mode exists to expose (`OSRC_TEST_TMPDIR_LINK=0` isolates
  the interpreter switch).
- Building bash 3.2 on aarch64 Linux may need `OSRC_BASH32_CONFIGURE_ARGS=--build=aarch64-unknown-linux-gnu`
  plus a newer config.sub; untested.

## Round 3

Fixed by the orchestrator on macOS bash 3.2 (the round-3 cloud session did not push).

- Live matrix after teardown: `_conf_tmux_end` removed the bash shim and the linked TMPDIR but left
  PATH and TMPDIR pointing at them, so the live matrix's `mktemp -d` failed and its probes ran in
  the caller's directory under the default bash. The gate now saves PATH and TMPDIR before the
  switch and restores both in the teardown, prints `after teardown: ... stale=none|path|tmpdir`
  and fails on a stale value. The live matrix fails loudly and runs no probe when `mktemp -d`
  fails, and says that live probes use the default bash in OSRC_TEST_BASH mode.
- Nested gates in test_bash_mode passed the caller's `OSRC_CONFORMANCE_LIVE` through, so a live
  conformance run re-ran the live matrix inside them. `run_gate` and the unknown-suite call now set
  `OSRC_CONFORMANCE_LIVE=0`; case 3 runs with `OSRC_CONFORMANCE_LIVE=1` and checks the nested gate
  skipped it.
- Tests: test_bash_mode 21/21 (the teardown check fails on the previous conformance.sh: 20/1);
  OSRC_TEST_BASH=/bin/bash gate over test_bash_mode, test_atomic_mkdir_claim, test_proof: 23 passed.
