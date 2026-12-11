# Lane first-run: hand-in (wave 2, 2026-12-11)

## What changed

1. **`outsourcerer install-cli`** (new `scripts/lib/launcher.sh`). This writes a small POSIX-sh launcher to `~/.local/bin/outsourcerer`, or to `--dir DIR`. It also has `install-cli status` and `install-cli remove`.
   - **Picks a copy each time it runs.** Order: `$OUTSOURCERER_SCRIPT` if set. Then the install-time path, but only when it is not inside the plugin cache (a skills install or a checkout the user picked on purpose). Then the plugin-cache copy (`<config>/plugins/cache/*/outsourcerer/<ver>/`) with the highest version number, skipping versions Claude Code has marked `.orphaned_at`. Then any cache copy, the baked path, and `~/.claude/skills`. If none exists it exits 127 with a reinstall hint. A plugin update therefore needs no reinstall.
   - **Never overwrites a file it did not write.** The launcher carries a marker on line 2. install-cli only creates a new file, or replaces a regular file that has the marker. It refuses a foreign file or any symlink, leaves it untouched and exits 1. A new file is placed with `ln`, which cannot overwrite something that appeared after the check. A replacement re-checks the marker right before `mv`. `remove` follows the same rule.
   - **PATH check.** The engine prepends `~/.local/bin` to its own PATH at startup, so a single copy of that entry does not prove the user has it. For that directory the check needs two entries. When the directory is missing from PATH, install-cli prints the exact `export PATH=...` line to add.
2. **One-time hello on the first `brief`** (new `scripts/lib/firstrun.sh`, plus one line in `cmd_brief` in `lib/lanemsg.sh`). The hello prints before the session brief and the mode menu:
   - one line saying what Outsourcerer does;
   - a free, read-only first job ("map this repo") on the best free lane, in this order: keyless Gemini (`gm`), Codex, Devin, local. Each choice is re-checked with `osrc_lane_billing`, so a lane counts as free only when the spend gate's own table says `subscription` or `free`;
   - an `AGENT:` line telling the orchestrator to make this offer before the driving-mode question, the exact `bg --provider X explore "..."` command, and an instruction to arm `supervise`. The command carries no `--spend-ok`, so a lane that would bill cash refuses instead of charging;
   - with no free lane, it names what to install instead of inventing a job;
   - an offer of `install-cli` when no launcher is present.

   It is shown once per state home (marker file `$OSRC_HOME/first-run-shown`). `OSRC_FIRST_RUN=0` turns it off.
3. Wiring:
   - **outsourcerer.sh:** one dispatch line for `install-cli`, and one blank line removed, so the line count is unchanged (18821).
   - **SKILL.md:** a 2-line hunk in the handshake section.
   - **CHANGELOG:** one line under Unreleased.
   - **conformance.sh:** registers `test_first_run`.

## Proof

| Command | Result |
|---|---|
| `nice -n 10 bash tests/test_first_run.sh` | 29 passed, 0 failed. Covers: newest version picked by number; orphaned version skipped; an update picked up without reinstall; the override; exit 127 with a hint when nothing is installed; install, refresh, foreign file refused and left byte-identical, symlink refused, `remove` refuses foreign files, `--dir`, own launcher removed, no temp files left; hello shown once and before the mode question; gm job offered; no job without a free lane; install-cli offer hidden once installed; opt-out works |
| Same command, first attempt | 26/29. The fixture had no Antigravity sign-in, so the billing gate correctly said `unknown` and the hello correctly offered no job. I fixed the fixture (added a token file), not the code |
| `test_no_pipe_grep_q`, `test_tests_set_home`, `test_skill_bundle`, `test_copilot`, `test_lanemsg`, `test_parity_autoheal`, `test_windows_portability`, `test_limit_gate` (all under `nice -n 10`) | All finished with 0 failures. Pass counts in that order: 1, 5, 106, 27, 80, 32, 25, 133 |
| `test_factory_exclude`, `test_opencode_lane` | Still running at hand-in on a Mac at load ~350. So far 55 and 82 passes, 0 failures, including the checks that read `brief` output ("brief prints the active exclusions", "brief advertises opencode=go"). Final rc not seen |
| `/bin/bash -n` (bash 3.2.57) on every changed shell file | ok |
| `python3 scripts/check_file_size.py` | OK (limit 1000) |
| Read-only dry run against this Mac's real plugin cache: launcher baked from the orphaned 0.17.6 path | Resolves to `.../0.18.1/...`, the version `installed_plugins.json` reports as installed |

## Not verified

- No fresh install on a clean machine. Not tested in a real Claude Code session that types `/outsourcerer` and gets the hello relayed.
- I did not check that an agent actually follows the `AGENT:` line and offers the job before the mode question. That is prompt behaviour, not code.
- No first job was run on a real lane. Its "$0 cash" relies on the spend gate refusing paid lanes, which this lane did not re-test.
- Windows (`outsourcerer.cmd` / `.ps1`) gets no launcher. `install-cli` is POSIX only.
- `doctor --fix` does not repair the launcher. Only `install-cli` does, and the hello offers it.
- `install-cli` runs the state-home preflight like other write commands. I did not add it to the sandbox exemption list, to keep my edits to that shared line at zero.
- Final exit codes of `test_factory_exclude` and `test_opencode_lane` (0 failures when I handed in, but not finished).
- Full conformance was not run (the orchestrator runs it at integration).

## Doctrine worksheet

- **Gate:** I changed one test/check file: I added `test_first_run` to the suite list in `conformance.sh` (a new registration, nothing removed). I loosened no test, golden or tolerance. My own new test went red once; I fixed its fixture to match the real sign-in shape the billing gate checks for, and left the gate's code alone.
- **Real work:**
  - The first commit adds `install-cli` and the first-run hello. Proof: `bash tests/test_first_run.sh` (29/29).
  - The READY commit adds this hand-in.
- **Honesty:**
  - I mocked fake plugin-cache copies (one-line `echo` scripts), a fake `agy` binary and a fake Antigravity token file, all inside a throwaway HOME.
  - The real-cache check was a dry run that printed the chosen path. It did not exec anything.
  - Nothing above is claimed without having been run.
