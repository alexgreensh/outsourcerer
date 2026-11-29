# agy: Antigravity (agy / gmnative) Headless Lane

## Mechanism

1. **Workspace trust prompt hang**: A fresh clone or worktree causes `agy` to prompt `"Trust this folder?"` because the directory is absent from `~/.gemini/antigravity-cli/settings.json`'s `trustedWorkspaces` array. In headless `-p` print mode no user can answer, so the job hangs silently. Probing the installed `agy` CLI (`agy --help` and `agy --settings`) confirmed that `agy` supports `--settings <json>` (session-only, never saved) and validates `trustedWorkspaces` as `string[]` (rejecting other key names and non-array values).
2. **Watchdog false no-init kill**: Headless `agy -p` buffers its response and prints nothing to stdout until completion. In `lib/watchdog.sh`, `_supervise` required `_delegate_has_model_output` to disarm the 150s `no-init` deadline and only had a non-output fallback for the `dv` lane (`_devin_live_mtime`). As a result, any silent `gm` / `gmnative` / `agy` job running longer than `OSRC_NOINIT_SECS` was killed as `no-init: delegate never started`.
3. **Lean MCP launch**: `agy` loads global MCP servers from `$HOME/.gemini/config/mcp_config.json` and has no `--mcp-config` CLI flag, no MCP key in `--settings`, and ignores `GEMINI_DIR`/`XDG_CONFIG_HOME` (verified live with `agy mcp list`). Every `agy` lane therefore booted the user's entire MCP server set, and `delegate_gmnative` also passed `"bundle"` instead of `"bundle+mcp"` to `_with_preamble_render`, blocking `--with mcp=<name>`.

## What Changed

- **`plugins/outsourcerer/skills/outsourcerer/scripts/lib/agy-launch.sh`** (new, 206 lines):
  - `_agy_trust_settings_json` / `_agy_trust_flags`: builds `--settings '{"trustedWorkspaces":[...]}'` including both logical and physical (`pwd -P`) workspace paths plus any existing `trustedWorkspaces` entries from the user's `settings.json` without ever modifying the real file.
  - `_agy_launch_prepare` / `_agy_populate_staged_home` / `_agy_write_mcp_config` / `_agy_lean_home_cleanup`: stages a private per-run `HOME` overlay under `$OSRC_HOME` symlinking user home entries and `~/.gemini/antigravity-cli` (auth, settings, state) while isolating only `~/.gemini/config/mcp_config.json` to `{"mcpServers":{}}` by default, `--with mcp=<names>` filtered servers, or `OSRC_LEAN_MCP_CONFIG`, with `OSRC_SESSION_MCP=full` / `OSRC_AGY_USER_CONFIG=1` opting into the full user set (matching Claude's `lib/leanlaunch.sh`).
  - `_session_launch_gm` (moved from `outsourcerer.sh` to keep `outsourcerer.sh` below its baseline line count): wires trust settings and lean MCP staging into interactive `agy` sessions.
- **`plugins/outsourcerer/skills/outsourcerer/scripts/outsourcerer.sh`** (-12 net lines):
  - `delegate_gmnative` now uses `"bundle+mcp"`, prepares trust + lean HOME via `_agy_launch_prepare headless`, passes `${AGY_ENV_ARGS[@]}` and `${AGY_TRUST_FLAGS[@]}` to `agy`, and cleans up the staged HOME on exit.
  - `_session_registry_end` and crash-reap clean up interactive `agy` staged HOME dirs alongside `_session_mcp_copy`.
- **`plugins/outsourcerer/skills/outsourcerer/scripts/lib/watchdog.sh`**:
  - Added `_is_agy_lane`, `_agy_fs_activity` (scans worktree/cwd and non-metadata files in `$jd`), and `_agy_trust_prompt_needle`.
  - Extended `_supervise` `no-init` and stall checks for `gm`/`gmnative`/`agy` to judge liveness by worktree/job-dir file writes or cumulative process-tree CPU progress (using a high-water-mark baseline so slow steady CPU work accumulates while a truly dead 0-CPU job is still caught at `no-init`).
  - Added fast-fail detection if an unconfigured or older `agy` emits a workspace trust prompt (`permission-blocked:agy-trust-prompt`, exit 3).
- **`plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_agy_headless.sh`** (new):
  - End-to-end tests with fake `HOME` and fake `agy` binaries covering trust settings (logical + physical symlinked worktree, existing entries preserved, real `settings.json` untouched), lean launch (default `{}`, `--with mcp=beta`, fail-closed missing server, `OSRC_SESSION_MCP=full`, `OSRC_LEAN_MCP_CONFIG` valid/invalid, interactive session + cleanup), watchdog liveness (CPU-active, worktree-writing, job-dir-writing, truly dead job caught, trust-prompt fast-fail).

## Before / After Tests and Run Counts

- **Before (baseline)**:
  - `tests/test_gemini_lane.sh`: 51 passed, 0 failed (1 run)
  - `tests/test_noinit_cap.sh`: 6 passed, 0 failed (1 run)
  - No headless `agy` trust/watchdog/lean-MCP tests existed; silent CPU/FS-active `gm` jobs were killed by `no-init`, and `agy` launched with full user MCP and no trust settings.
- **After**:
  - `tests/test_agy_headless.sh` (`/bin/bash` 3.2.57): 17 passed, 0 failed (1 run after final edit)
  - `tests/test_gemini_lane.sh` (`/bin/bash` 3.2.57): 51 passed, 0 failed (1 run)
  - `tests/test_noinit_cap.sh` (`/bin/bash` 3.2.57): 6 passed, 0 failed (1 run)
  - `tests/test_lean_launch.py`: 7 passed, 0 failed (1 run)
  - `python3 scripts/check_file_size.py --base origin/main`: checked before commit.

## Round 2

Addressed all three round-1 must-fix findings (A1, A2, A3) and the three weak-test gaps from `0.18.1-r1.md`:

- **A1 (leaked staged HOME on kill)**:
  - `lib/agy-launch.sh`: added `_agy_current_pid`, sibling `${staged}.pid` tracking, `_agy_sweep_stale_homes` (called on headless launch to reap dead-PID / stale overlays), `_agy_cleanup_job_staged_home`, `_agy_delegate_abort`, and an empty-`OSRC_HOME` guard in `_agy_lean_home_cleanup`.
  - `lib/watchdog.sh`: `_supervise` exports `OSRC_JOB_DIR="$jd"` to the delegate and `_agy_fs_activity` ignores `agy-staged-home`.
  - `outsourcerer.sh`: `_kill_job` invokes `_agy_cleanup_job_staged_home "$jd"` synchronously on every kill path (no-init, timeout, stall, trust-prompt abort, cancel, signal); `delegate_gmnative` arms/restores `INT`/`TERM` traps via `_agy_delegate_abort`; `_osrc_engine_exit` cleans up `AGY_STAGED_HOME` on unexpected exit.
- **A2 (writes under overlay thrown away)**:
  - `lib/agy-launch.sh`: replaced `rm -rf` in `_agy_lean_home_cleanup` with `_agy_harvest_dir` + `_agy_move_back` + `rmdir`. Only symlinks and the staged `.gemini/config/mcp_config.json` are deleted; any non-symlink file, directory, or atomically replaced file created under `$staged`, `$staged/.gemini`, or `$staged/.gemini/config` is moved back to real `$HOME`, or refused (left intact with a stderr warning) if moving back fails.
- **A3 (trust-prompt detector kills healthy jobs mentioning the phrase)**:
  - `lib/watchdog.sh`: `_delegate_has_model_output` skips bare pre-init trust-prompt lines so they do not falsely flip `initialized=1`; `_supervise` now checks for the trust prompt only while `initialized=0` and only against the last non-blank ANSI-stripped line of `out.log`.
- **Tests (verified red before fixes, green after fixes, all run under `/bin/bash`)**:
  - Added 5 regression tests to `tests/test_agy_headless.sh`: A1 (killed supervised job cleans up staged HOME), A1b (dead-PID stale overlay swept on next launch), A2 (new HOME file, atomic replace of `~/.gemini/oauth_creds.json`, and new `~/.gemini/newdir/file.txt` preserved while real `mcp_config.json` stays untouched), A2b (refusal to delete unmovable non-symlink entry while still deleting staged `mcp_config.json`), and A3 (healthy job mentioning `"Trust this folder?"` after `OSRC::PROGRESS` survives).
  - `tests/test_agy_headless.sh` (`/bin/bash` 3.2): 22 passed, 0 failed
  - `tests/test_gemini_lane.sh` (`/bin/bash` 3.2): 51 passed, 0 failed
  - `tests/test_noinit_cap.sh` (`/bin/bash` 3.2): 6 passed, 0 failed
  - `tests/test_lean_launch.py`: 7 passed, 0 failed
  - `python3 scripts/check_file_size.py --base origin/main`: OK (5 changed files, limit 1000)

## Round 3

Fixed both must-fix findings from the round-2 review. Not-must-fix notes (the A3 residual) left as they are.

- **AGY-1 (second launch removed a live overlay)**: `lib/agy-launch.sh`. The overlay pid file named a `( ... )` subshell that exited at once, so `_agy_sweep_stale_homes` treated every live overlay as leaked. The launch now records the pid of the shell that runs the delegate, read with `$(exec sh -c 'echo $PPID')` outside any subshell, falling back to `$$`. Removed `_agy_current_pid`.
  - Test A1c: inside a live shell, prepare a headless overlay, run the sweep from a second process, check the overlay (auth symlink, lean `mcp_config.json`) survives and that the pid file names the live shell. Red on 123b1b7 (`me=4802 rec=4815 overlay=gone`), green after.
- **AGY-2 (stall kill no longer fired on any lane)**: `lib/watchdog.sh`. Non-agy lanes go back to the per-poll CPU baseline (refreshed on every poll), as on main. The agy lane keeps the accumulating baseline. `_last_cpu` is now local to each `_supervise` call, so one job's baseline no longer carries into the next job supervised by the same shell.
  - Test 3g: a `cc`-lane job speaks once, then one long-lived process burns about 0.4 s CPU per second (`OSRC_CPU_LIVENESS_MIN=150`, warn 2 s, kill 8 s). Red before (`rc=0 elapsed=23`, ran to completion), green after (stall-killed at about 11 s, reason `stall-kill`).
- Checks (run here on GNU bash 5.2; this host has no bash 3.2, and the code uses no 4.x features):
  - `tests/test_agy_headless.sh`: 24 passed, 0 failed
  - `tests/test_wrapper_liveness.sh`: 22 passed, 0 failed
  - `python3 scripts/check_file_size.py --base origin/main`: OK. `outsourcerer.sh` is unchanged (18821 lines); `lib/agy-launch.sh` 367, `lib/watchdog.sh` 618, `tests/test_agy_headless.sh` 483.
