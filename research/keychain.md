# Keychain popups on the Mac: sources, fixes, proof

Lane: keychain, 2026-12-11. Scope: every source of macOS Keychain dialogs tied to Chrome or to our
tooling on this Mac. Secrets were never printed; no `security ... -g` or `-w` was run.

## Verdict in one line

The two dialogs in the log window are both Outsourcerer's fault and are fixed on this branch
(commit 2ae7cbb): Antigravity (`agy`) sessions ran on a deleted private HOME, so agy's OAuth token
save asked for a keychain that "could not be found". Nothing launched Chrome without a mock keychain.
One real "Chrome Safe Storage" reader exists (the perplexity skill) and is left for the owner to decide.

## 1. Evidence

### What the log shows (26h, process-indexed scan: SecurityAgent launches + authd keychain rights)

Exactly two SecurityAgent prompts in the retained log: **04:10:44** and **09:17:27**. Same shape both times:

| time | step | process |
|---|---|---|
| 04:10:41.7 / 09:17:26.7 | TLS call (token refresh) | `agy` (pid 53025 / 68130) |
| 04:10:42.6 / 09:17:26.9 | `SecKeychainSearch…`, no match | `/usr/bin/security` (94734 / 43400) |
| 04:10:44.4 / 09:17:27.0 | `SecKeychainItemCreateFromContent` → **-25307 errSecNoDefaultKeychain** | `/usr/bin/security` (95305 / 43422) |
| +0.5s | authd asks SecurityAgent for right `system.keychain.create.loginkc` | authd, client `/usr/bin/security` |
| 09:20:56 | dialog dismissed: "Failed to authorize right 'system.keychain.create.loginkc'… (-60006)" | authd |

So the dialog was macOS's "Keychain Not Found / create a keychain" prompt, raised by `security
add-generic-password` from a process whose `$HOME` has no `Library/Keychains`.

No log line mentioned "Safe Storage" in the windows read; no Chrome process asked for its key.

### Why agy, and why no keychain

- `agy` and `claude` binaries both contain `add-generic-password` (they shell out to `/usr/bin/security`);
  `devin` does not. In both windows an `agy` process made a network call ~0.5s before the write.
- The live agy processes are Outsourcerer interactive sessions launched with `HOME=~/.outsourcerer/sessions/agy-home-<session>`
  (four running: started Dec 9, Dec 10 x2, today 08:30; all Total Recall eval lanes).
- `security` resolves the default keychain from `$HOME` (checked with the read-only `security default-keychain`):
  real HOME and a staged HOME with a `Library` link both resolve; an empty or deleted HOME gives
  "A default keychain could not be found".
- Reproduced in a sandbox through the real CLI (fake agy, private tmux):
  - a **successful** `session start --provider gemini` deleted the new session's staged HOME when the
    starter exited, while agy kept running inside tmux (the engine EXIT trap cleans `AGY_STAGED_HOME`,
    and session launches set it too);
  - a **refused duplicate** `session start` in the same folder wiped the live session's HOME (and moved
    agy's own files into the real HOME) before the "already exists" check.
  Either leaves agy HOMEless, and its next token save raises the dialog. Bug introduced 2026-11-29
  (ee8b268 / 123b1b7), shipped in 0.18.1.

### Who launches Chrome/Chromium, and with what

| source | finding |
|---|---|
| Outsourcerer repo (main + this branch) | `test_no_real_browser` passes: 389 files, 0 launches without `--use-mock-keychain`. CHANGELOG claim "headless runs never ask for your keychain" still true for browsers. |
| Installed Outsourcerer copies (Claude 0.18.0, 0.18.1, ~/.claude/skills, Codex 0.18.1) | same guard: 0 violations |
| `chrome-devtools-mcp` 1.15.0 (8 instances, spawned by Devin eval sessions, no extra args) | Puppeteer default args include `--password-store=basic --use-mock-keychain`; no `--ignore-default-chrome-arg` in use. Clean. |
| Playwright (`playwright-core` 1.64.1: huashu-design, nano-banana-parallax skills, compound-engineering `pw` MCP) | Playwright's Chromium defaults include `--password-store=basic --use-mock-keychain`. Clean. |
| MCP configs (~/.claude.json, ~/.claude/settings*.json, ~/.config/devin/mcp_config.json, ~/.codex/config.toml, ~/.gemini/settings.json, Claude Desktop) | no chrome-devtools / playwright / puppeteer server with keychain-affecting args |
| Running processes | only the owner's own Chrome, its helpers, native-messaging hosts (Claude, ChatGPT for Chrome) |
| `~/.claude/settings.local.json` lines 312-317 | old allow-rules for `Google Chrome --headless --screenshot` without `--use-mock-keychain`. Real Chrome under the real HOME reads its own key without a prompt, so not a popup source; would become one if run under a test HOME. |

### Who reads Chrome cookies / "Chrome Safe Storage"

| source | finding |
|---|---|
| `~/.claude/skills/perplexity/scripts/cookie.py` | **Reads "Comet Safe Storage" then "Chrome Safe Storage" via `security find-generic-password -w`** to decrypt the Perplexity session cookie. Prompts "security wants to use… Chrome Safe Storage" whenever its 12h token cache is stale and Comet has no cookie. Cache last written 2026-08-19, so not the source today. Needs the owner's real logged-in browser; not touched. |
| yt-dlp config, youtube/reddit/DashayAway MCP servers, ~/.claude/hooks, skills | no `--cookies-from-browser`, browser_cookie3, pycookiecheat, rookiepy |
| Codex `chrome@openai-bundled` / `browser@openai-bundled` plugins | no Safe Storage access in the cached plugin code |
| Total Recall eval (beam-run) | keeps the real HOME; does not touch the keychain itself (not modified) |

## 2. Fix

**Outsourcerer (this branch, 2ae7cbb):** `lib/agy-launch.sh`
- only headless runs set `AGY_STAGED_HOME` (the value the exit trap deletes); a session's HOME is
  removed by `session stop` / failed-launch cleanup, as before;
- a start whose tmux session already exists leaves that session's HOME untouched.
- New suite `tests/test_agy_session_home.sh` (registered in conformance.sh), all through the real CLI:
  refused duplicate keeps the live HOME and files; successful start keeps a HOME with
  `Library/Keychains` after the starter exits; `session stop` still removes it.

**the owner's config outside the repo:** no change made. Nothing needed it: every browser launcher already
uses a mock keychain.

**For the owner to decide (not touched):**
1. perplexity skill cookie reader. Options: (a) leave it; when the prompt shows, "Allow" (not "Always
   Allow", which would trust every caller of `/usr/bin/security`); (b) set `PERPLEXITY_SESSION_TOKEN`
   or write `~/.perplexity-bridge/token` by hand so it never reads the keychain; (c) remove "Chrome"
   from its browser list so only Comet's key is ever asked for.
2. Installed Outsourcerer 0.18.1 still has the bug until this ships. Until then, the four running agy
   sessions have their HOMEs (rebuilt 09:23), but any new `session start --provider gemini` or a repeat
   start in their folders will strip a HOME again. Workaround: start agy sessions with
   `OSRC_SESSION_MCP=full` (no staged HOME) until the release.

## 3. How verified

| claim | command / proof |
|---|---|
| bug reproduced on old code | sandbox repro scripts + new suite on `git archive HEAD`: 3 FAILs (HOME gone after start, live HOME removed by duplicate, files moved out) |
| fixed | `bash tests/test_agy_session_home.sh` → 6 ok, PASS |
| no regressions in neighbours | test_exit_trap_chain 28/0, test_lifecycle_fix 17/0, test_tests_set_home 5/0, test_no_real_browser PASS, file-size OK |
| `test_agy_headless` 20 pass / 4 fail | the same 4 fail on unfixed HEAD at load 356 (headless watchdog timing: A1 leak-after-kill, dead-agy, trust-prompt, CPU-trickle). Pre-existing under load, not this change; left red. |
| no new prompt | `log show --last 3h` (SecurityAgent launches, authd loginkc): none from 10:10 to 13:10. Live watcher (`security`/Chrome launches, parent chain, HOME) ran ~95 min: caught nothing but its own sanity check. |

## Not verified

- **Live relaunch of a real agy session on the fixed code, through a real token refresh.** agy refreshes
  roughly every few hours; I did not start a real agy session (would cost an Antigravity seat and the
  refresh can't be forced). Proof is the sandbox repro plus the absence of prompts since 09:17.
- Parent process of the two `security` calls: the log keeps no ppid. Attribution to agy rests on timing
  (twice), binary strings, the HOME mechanism, and the reproduction.
- Log retention: only ~26h scanned; earlier popups (if any) unseen. Message-text predicates ("Safe
  Storage", "-25307") timed out on this loaded Mac, so the 26h scan matched by process name only.
- What rebuilt the four live session HOMEs at 09:23 (likely repeat `session start` attempts by the eval
  orchestrator on code paths I did not trace).
- Full conformance run: not run (load 100-350); only the suites listed above.

## Worksheet

- **Gate:** added `tests/test_agy_session_home.sh` and one name in `tests/conformance.sh`. No test,
  tolerance or golden loosened. `test_agy_headless` left red as found.
- **Real work:** 2ae7cbb: agy sessions keep their staged HOME while running; a colliding start no longer
  wipes a live one. Proof: `bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/test_agy_session_home.sh`
  (fails on the parent commit, passes here).
- **Honesty:** test uses a fake `agy` and, for the collision case, a fake `tmux`; the success and stop cases
  use a real private tmux server. The end-to-end "no dialog after a real token refresh" is not proven yet.
