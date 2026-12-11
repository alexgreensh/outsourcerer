# Lane mcp-reap (D8): Devin jobs stop leaking MCP servers

Status: **partial slice.** Brief item 1 (lean config home) shipped and proven. Items 2 (reap) and 3
(doctor report) are NOT shipped: the env-token reaper I built did not work on macOS and was cut
before commit (details under Not verified / Next).

## What changed
- `lib/devin-mcp.sh` (new, 206 lines). `_osrc_dv_job` wraps the headless Devin call:
  - Default (lean): builds a private HOME overlay under `$OSRC_HOME/dv-jobs/home.XXXXXX` that
    symlinks the real HOME but shadows every file devin reads MCP servers from. devin's
    `mcp_config.json` gets `{}`, or only the servers named by `--with mcp=a,b`. Other sources get a
    copy with `mcpServers`/`mcp` removed (including `.claude.json` per-project tables).
  - The source list was measured, not guessed. With `HOME=<probe> devin mcp list` on devin
    3000.17.16, these files each produced a server: `.config/devin/mcp_config.json`,
    `.config/devin/config.json`, `.codeium/windsurf/mcp_config.json`,
    `.config/opencode/opencode.json`, `.cursor/mcp.json`, `.claude.json`, `.claude/settings.json`,
    `.mcp.json`. `.gemini/*`, `.vscode/mcp.json`, `.kiro` and Claude Desktop did not.
    `OSRC_DEVIN_MCP_SOURCES` can replace the list for future devin versions.
  - `XDG_CONFIG_HOME` is ignored by devin (tested), so a HOME overlay is the only lever, the same
    one `lib/agy-launch.sh` uses.
  - `--with mcp=` names resolve across devin's own config, windsurf, cursor and claude (devin's own
    config wins on a name clash). An unknown name stops the job before devin starts.
  - `OSRC_SESSION_MCP=full` runs on the real HOME (today's behaviour). Any other value refuses to
    launch.
  - After the job ends (any status), the overlay is taken down. Files the job created are moved back
    into the real HOME, and our shadow copies and symlinks are removed. A `.pid` owner file lets the
    next launch sweep overlays a killed job left behind.
- `outsourcerer.sh` (net -3 lines): `delegate()` calls `_osrc_dv_job` instead of calling
  `_osrc_dv_headless` directly. `_devin_with_prepare` no longer refuses `--with mcp=` on Devin,
  since the grant is now honored. One comment was updated.
- `tests/test_devin_mcp_reap.sh` (new, registered in conformance.sh). `tests/test_skill_bundle.sh`
  had one assertion changed (see the worksheet).
- CHANGELOG: one line under Unreleased.

## Proof
1. Real devin, real HOME, no network spend:
   `_dv_lean_home_build` then `devin mcp list` under the real HOME and under the overlay
   → `real HOME: 14 servers`, `lean overlay: 0 servers` ("No MCP servers configured").
   `HOME=<overlay> devin auth status` → `Logged in (via Devin).` Then `_dv_lean_home_cleanup` →
   `cleanup_rc=0`, and dv-jobs/ was left empty.
2. `nice -n 10 bash tests/test_devin_mcp_reap.sh` (stub devin through the real `delegate()`): `test_devin_mcp_reap: 18 passed, 0 failed`, EXIT=0. It covers: a private HOME, an empty MCP set, all other sources stripped, auth/git/org_id surviving, cleanup, a job write moved back, real configs unchanged, a failing job keeping rc 3, `--with mcp=whatsapp,brightdata` resolving exactly those two, an unknown name refused before launch, full mode on the real HOME, a bogus mode refused, a dead overlay swept with a live one kept, and the delegate wiring.
3. `nice -n 10 bash tests/test_skill_bundle.sh`: `RESULT: 107 passed, 0 failed`, EXIT=0 (2m42s). My first run of it hung. My edited assertion called `_devin_with_prepare` with a new grant set while the previous call still held the skills lock in the same shell; the old code died before taking the lock. Fixed by releasing the lock first, the same pattern the suite already uses two lines later.
4. `/bin/bash -n` (bash 3.2) passes on `lib/devin-mcp.sh`, `outsourcerer.sh` and the new test.
5. Live context for the leak: 858 WhatsApp MCP processes with ppid 1 at the start of this lane, all
   sharing the launching script's process group (`ps -o pgid`). That is why a per-job process
   group is the right reap handle (see Next).

## Not verified
- **Reaping (brief item 2) is not shipped.** My first build marked each job with an
  `OSRC_DV_JOB=<token>` env var and scanned `ps -E`. On this Mac, `ps -E` showed no environment for
  my own test `sleep` (whose output was empty in the parse), so the reap stopped nothing and 9
  test assertions failed. I cut it instead of committing code that claims to reap. I did not
  finish diagnosing why `ps -E` was empty.
- **Doctor orphan report (brief item 3) is not shipped**, because it depended on the same
  attribution.
- No real `devin -p` job was run through the overlay. That needs model quota. Auth surviving was
  shown with `devin auth status`, and an empty MCP set with `devin mcp list`, both on the real
  binary.
- If a user sets devin's `process_model` to `daemon`, MCP servers live in the shared daemon, which
  was started with whatever HOME it had. The overlay would not apply there. Default `-p` runs
  in-process (observed: `devin acp --process-model=in-process` children), and the daemon case was
  not tested.
- Probe calls (`devin -p PONG` in doctor and lane probes, `outsourcerer.sh` ~929/977) and the
  interactive `session` Devin lane still run on the full HOME. Only `delegate()` (run/bg/fanout
  jobs) is lean.
- Project-level MCP files in the job's working directory (for example a repo's `.mcp.json`) are the
  repo's own declaration and are not shadowed.
- If devin atomically rewrites one of the shadowed config files during a job (for example
  `config.json`), that write is dropped at cleanup rather than merged back.
- Full conformance was not run (orchestrator runs it at integration).

## Next (the rest of D8)
- Reap by process group: start devin in its own pgid (`perl -e 'setpgrp(0,0); exec @ARGV'`,
  since macOS has no setsid). The orphans observed keep their launcher's pgid, so after the job
  ends, `kill -TERM -<pgid>` with a grace period, then KILL, stops exactly that job's leftovers and
  never the caller (whose pgid differs). Record the pgid in the job dir so a killed job is swept
  at the next dispatch, and so `doctor` can count ppid-1 processes in recorded pgids. Ctrl-C has to
  forward to the job's pgid, because it is no longer the terminal's foreground group.
- Route the probe calls and the session lane through the same overlay.

## Doctrine worksheet
- **Gate:** I changed `tests/test_skill_bundle.sh`. One assertion, "mcp= on the Devin lane dies",
  became "passes the skills prepare" plus "an unresolvable mcp= on the Devin lane dies before
  launch". The brief changes that spec on purpose (Devin now honors `--with mcp=`), and the
  test's real intent (a grant is never silently absent) is still asserted, now against the new code
  path. I also added `test_devin_mcp_reap` to conformance.sh. No tolerance, timeout or golden
  changed.
- **Real work:** two commits. bbaf329 is the code, tests and CHANGELOG. The READY commit has this report and the skill_bundle lock-release fix. Devin delegate jobs now see
  no MCP servers unless declared, and `--with mcp=` works on Devin. Proof: proof items 1-3 above.
- **Honesty:** The suite results above are pasted from the logs of the runs that produced them. The bogus-`OSRC_SESSION_MCP` refusal was a real bug the first test run caught (die inside `$(...)`); it was fixed in code, not in the test.
  Nothing is mocked in the overlay proof (real devin binary, real HOME, read-only commands). The
  delegate test uses a stub devin, as the brief asks. I'd be uncomfortable only if someone read the
  test file's name (`_reap`, kept from the brief) as a claim that reaping works. It does not, and the
  file header says so.
