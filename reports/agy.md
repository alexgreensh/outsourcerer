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
