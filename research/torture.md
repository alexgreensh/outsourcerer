# Torture room on the 0.19.0 release diff (24ac252..osrc100x/int @ d6fe610)

16 torture-room agents ran on the full diff (phases 1-3: checklist, language, security, infra security,
patterns, dependencies, integration, performance, concurrency, data integrity, architecture,
simplicity, plan review, error handling, observability, spec conformance, agent-native).
Concurrency and security were weighted. I verified each finding against the code. A "Verified" entry
names a repro: either an agent's script under its scratch dir, or a test in this branch. Load average
was 50-150 throughout, so wall-clock numbers are inflated.

The orchestrator set a hard stop at 20:20 IST. Four HIGH clusters are fixed, each with a test that
was red before the fix. Everything else is **open**. /simplify was **not run** (see Not verified).

"Agents" counts how many agents found the same thing on their own. Three or more raises the
severity by one level.

## Fixed

| # | Finding | Sev | Agents | Verified how | Fixed in |
|---|---|---|---|---|---|
| F1 | Parallel Devin launch: sibling's `_dv_sweep_dead_homes` harvests an overlay still being built (no `.pid` until after populate). The job then runs on a missing or partial HOME with no auth | HIGH | 10 | Repro dv2.sh and others. New test_devin_mcp_reap §5b went 18/2 → 20/0 | ea455e6 |
| F2 | `osrc_sendq_put` in the same second: shared name and shared `.tmp`, so queued messages are lost and callers still get rc 0 | HIGH | 9 | 12 parallel puts kept 5 files. test_sendq_races 1/4 → 5/0 | 93b97aa |
| F3 | `osrc_sendq_flush` has no claim, so supervise and `session send` both type the same message | HIGH | 8 | Two flushers typed A and B twice each. Now once each (same test) | 93b97aa |
| F4 | A flush whose send meets a menu re-queues the message (send.sh) on top of the copy it kept, so the message is typed twice later | HIGH | 1 (concurrency, r2) | Real `_managed_session_send` with a fake pane left 2 copies queued. Now 1 (same test) | 93b97aa |
| F5 | Unblock deleted the "newest" queue file (`ls -t | head -1`), which could be another sender's message | MED | 3 | Code trace. Now deletes the exact path from `OSRC_SENDQ_LAST` | 93b97aa |
| F6 | A flusher killed mid-send swallowed its claimed message | MED | new (from the fix) | test_sendq_races §4 | 93b97aa |
| F7 | `--perm safe` ask rules lost `ruff --output-file/-o` and `rspec --out/-o` (write to any path, e.g. ~/.zshrc), `ruff/pyright --watch` (hang), and `jq -n env` / `'$ENV'` (dumps every secret) | HIGH (security) | 5 | test_perm_ask_tokens 92/8 → 100/0. test_perm_profiles 105/0 | 5ddf828 |

The flush message for a delivery that is not verified (rc 2) now says "submitted ... not verified"
instead of "delivered" (OBS7). That change rides along in 93b97aa.

## Open: HIGH

| # | Finding | Sev | Agents | Verified how | Why not fixed |
|---|---|---|---|---|---|
| H1 | Cash cap says "capped at $N" but reads $0 live on every metered lane except `or`: nothing prints `OSRC::COST`, and claude's `total_cost_usd` appears only at exit | HIGH (×4 agents) | 4 | Repro: poll returns 0 on a plain out.log. grep finds no emitter | Product decision: refuse `--cash-cap` on non-metered lanes, or relabel it "enforced at exit". Alex's call. Hard stop |
| H2 | Cash cap fails open: lib missing (`_OSRC_LIBEND_CASHCAP` is never checked by `_osrc_spend_libs_ok`), no jq, or a failed write, all silently uncapped | HIGH | 5 | Deleted the lib and got `spend_libs_ok=yes arm=MISSING`. `have(){ return 1; }` arm gives rc 0 | Hard stop |
| H3 | `resume <job>` can run any number of times on one parked job. `.resumed` is written but never read, so spend goes past the total cap (5.2 + 3×4.8 against $10) | HIGH | 4 | concurrency r6, data-integrity r3 | Hard stop. Fix: atomic `mkdir $jd/.resume.claim` |
| H4 | limit-park auto mode starts another fresh session for the same stopped lane every time the TTL expires, because `limithop.d` is rmdir'd when the static banner re-parks | HIGH | 1 (repro) + 1 (trace) | concurrency r4: 3 launches from 8 ticks | Hard stop |
| H5 | Limit hop plus watchsvc auto-continue drive two agents in one worktree | HIGH | 1 | Code trace only | Hard stop |
| H6 | Supervise target lock: the stale break is not atomic and release has no owner check. The mid-run honesty guard runs inside the lock with a 120 s bound, equal to the 120 s stale limit (277-471 s measured on the release diff) | HIGH (×6 agents) | 6 | rep1.sh: 3 holders at once. r7: 26/30 trials had more than one holder | Needs a lock redesign (pid owner) plus moving the guard out of the lock. Too big for the time left |
| H7 | Honesty guard goes blind when `diff.noprefix=true`. `parse_diff` strips 2 chars unconditionally, so a lane can disable H12/H13/H15 at READY through its own `.git/config` | HIGH (security) | 1 | Repro: rc 1 with a finding, rc 0 silent with noprefix | Hard stop. Fix: `--src-prefix=a/ --dst-prefix=b/` on the 3 diff calls |
| H8 | `_osrc_event` (cash-cap park/80%, caps, spend events) never calls notify. Only `_sv_append` does | HIGH | 1 | rep3.sh: 2 rows, 1 notify | Hard stop |
| H9 | install-cli bakes an unquoted path: `awk -v` eats the `%q` escapes, so a space breaks the launcher (rc 127) and `$(...)` in the path runs on every launch | HIGH | 1 | t4b.sh | Hard stop |
| H10 | perm: quoted, escaped or tab-separated destructive flags (`find . '-delete'`, `git diff '--output=..'`) match the allow rule and no ask rule. The old substring rules caught them | HIGH (sec, MED conf) | 3 | Bash-glob stand-in only. Whether Claude Code unquotes before matching is unverified | Needs a design call: the perm lane's test class-gate forbids `*-flag` substring rules by design. Changing it is Alex's call |
| H11 | perm, pre-existing: `sort -o`, `tree -o`, `uniq in out` (write anywhere) and `pytest --basetemp=<dir>` (wipes the dir) are allowed with no ask. `fd -Hx` / `git grep -nO` clusters (known gap, documented in perm.sh) | HIGH (sec, pre-existing) | 3 | Glob matcher | Hard stop |
| H12 | Devin overlay harvest `mv -f`s job-rewritten files over the real HOME. This replaces dotfile symlinks with plain files, overwrites the user's concurrent edits, and drops Devin's own config.json writes (token refresh?) | HIGH (data loss) | 3 | data-integrity r1/t.sh, integration t3.sh | Hard stop. Needs a manifest-based harvest |
| H13 | Release ships red suites: test_release_0175 (agy limit NEXT/epoch contract changed by limits-x), test_lane_down_gate and test_devin_free_ratelimit (stale anchors) | HIGH | 2 | Reproduced 15/1, 84/1, 2 FAIL | int-fix open item. Hard stop |
| H14 | FAN OUT nudge never fires for plain `session start`, although SKILL.md says it does | HIGH (spec) | 1 | grep: only bg/autodetach call it | Hard stop |
| H15 | Honesty H12/H13/H15 enforce by default. The hon-plumb brief said observe for all IDs | HIGH (spec) | 1 | Code trace | Product decision: Alex |
| H16 | Watched hand-in folder costs about 42 ms CPU per file per poll under the target lock (about 600 files goes past the 120 s stale limit). About 0.33 s CPU per lane per pass, repeated by 3 loops | HIGH (perf) | 1 | t12.sh, t11.sh | Hard stop |
| H17 | "MCP reaping" in the intent is not shipped (devin-mcp.sh:9). The CHANGELOG is honest about it | HIGH (spec) | 2 | research/mcp-reap.md | Release-notes fix, not code |

## Open: MEDIUM

| # | Finding | Agents | Verified how |
|---|---|---|---|
| M1 | `lane cash-cap` confirmation: `$(case … subscription|free)` with no leading paren is a bash 3.2 syntax error that prints garbage with rc 0 (cashcap.sh:107) | 1 | Live run |
| M2 | `--cash-cap` refusal for session/continue recommends `bg … session …`, which runs a paid delegate on the literal text | 1 | Live run |
| M3 | `--cash-cap` accepted and ignored on second-opinion and image | 1 | Trace |
| M4 | Mid-run honesty writes `head` even on a guard timeout or crash, so that commit is never rechecked. honesty.py returns 0 on an unreadable diff | 7 | Trace |
| M5 | Mid-run guard runs without MODE_DEFAULT / GUARD_LANE, so it reports observe for IDs that block at READY. H11 has no proof path | 2 | Trace |
| M6 | `menu-unsent` is missing from `_sv_approval_closed`, so approval-not-landed rows are dropped while the menu is still open | 2 | repro1.sh |
| M7 | `composer-blocked` is not mapped in notify, so the D21 freeze never notifies. Unmapped kinds re-arm the dedupe | 3 | Trace |
| M8 | Notify marks a message sent before sending and never retries on failure | 3 | `OSRC_NOTIFY_CMD='exit 7'` repro |
| M9 | hub-phone and notify locks use age-based `rm -rf` takeover with no owner (two holders) | 5 | Trace + notify repro |
| M10 | hub-phone advances base.json before publish. Removed ids are never re-sent. A corrupt base.json stops sync silently | 4 | t7.sh |
| M11 | Swarm sibling isolation turns off when one task JSON fails to parse | 1 | t4.sh |
| M12 | One truncated proof.json wipes the attention proof map for every lane | 2 | t6.sh, t9b.sh |
| M13 | Limit-hop reports "launched" before anything is known, and the claim blocks a retry | 3 | Trace |
| M14 | `task retry` on a running task archives a bogus attempt before the guard dies, which shadows the real row | 1 | Trace |
| M15 | Devin lean HOME silently drops a non-JSON config. The MCP source list was probed on one devin version | 2 | Repro (JSONC) |
| M16 | bench cash drops `~est` costs, and one bad ledger line makes it read 0 | 1 | Repro |
| M17 | `lane msg`/`team record` accept `.` and `..` ids | 1 | Repro |
| M18 | `supervise --stop` misses a waiter that is started but not yet armed | 1 | Trace |
| M19 | `ps auxe` / `ps -p 1 -Ew` env dumps are not asked | 2 | Glob matcher |
| M20 | Cash-cap rescans the whole out.log and ledger every 10 s (O(n²)). OR lookups can block for 150 s | 2 | 50 MB timing |
| M21 | Per-line jq in `_state_jsonl_read` on new poll paths (201 jq per call) | 1 | t6.sh |
| M22 | Notify blocks the poll for up to 5 s inside the target lock | 1 | Shims |
| M23 | FAN OUT/underused NEXT never says to cancel the original lane, and drops the brief preamble | 1 | Trace |
| M24 | New event kinds and cash-cap park are missing from references/jobs-and-safety.md | 1 | grep |
| M25 | CHANGELOG omits 6 merged lanes. Version is still 0.18.1 / "Unreleased" | 3 | git diff |
| M26 | `cc` plan limit parks `or` (`_quota_lane_key cc` → or) | 1 | Key probe |
| M27 | D7 (Devin smart mode silent degrade) is owned by no lane | 1 | Brief vs hand-in |
| M28 | Simplify-class: devin-free TTL duplicated, a dead param, the marker literal in 3 places. Guard env copy-pasted 3×. 5 lock implementations | 2 | Read |

## Open: LOW (one line each)

- agy session HOME rebuilt when two same-name starts race.
- Honesty enforce findings can be cleared by the lane's own commit line (by design).
- Unanchored `tmux -t "$id"` in underused.sh:120 and limit-park.sh:91.
- `lane cash-cap` read-modify-write has no lock.
- outcome_map dedupe is check-then-append.
- `_sv_num` reads a leading zero as octal and kills the shell.
- events.jsonl rotation race.
- notify/log and ledger.jsonl grow unbounded.
- Approver logs nothing when unblock fails.
- Generic "internal error" when supervise setup fails.
- Billing reads "unknown" with no reason given.
- proof-detect runs python3 without `-I`.
- jq is unguarded in 6 libs.
- `claude auth status` schema is an undeclared contract.
- `mode` echoes the old names.
- `lane msg <one-arg>` broadcasts.
- help is missing new verbs.
- About 13 user-facing env knobs are undocumented.
- underused NEXT has an unquoted path.
- bench dry run is slow and silent.
- attempts brief and worktree start commit can diverge.
- launcher sed-rewrites its own line.
- Misfiled functions.
- Compacted one-line branches.
- `created_at` is missing `%M` (outsourcerer.sh:8669, pre-existing).
- Idle waiter re-parses the event log.

## Checked and held (by the agents)

- Supervise `--stop` ancestor and cmdline checks.
- Limit-park hop `%q` quoting and mkdir claim.
- cc-plan-read caches only an epoch.
- Honesty runs `git --no-ext-diff --no-textconv` and `python3 -I`, and MODE-line injection is defeated.
- Devin staged files are 600 in 700 dirs.
- hub_server binds 127.0.0.1 with a 0600 token.
- notify passes argv positionally.
- install-cli refuses to clobber.
- CI actions are SHA-pinned.
- Every changed .sh passes `/bin/bash -n` 3.2.
- No new duplicate functions.
- No file over 1000 lines.

## Not verified

- **/simplify was not run.** The brief asks for it after the torture room. The hard stop came first. The simplicity agent's findings (M28 and the LOW items) are the closest substitute, and none were applied.
- No live Claude Code permission matching. The perm findings use a bash `[[ == ]]` glob stand-in, the same method as test_perm_ask_tokens.
- No real devin, claude or agy CLI and no real tmux pane. All race repros use stubs at the send and tmux seams.
- The full conformance suite was not run (the orchestrator runs it). I ran test_devin_mcp_reap, test_sendq_races, test_composer_menu (24/0), test_perm_ask_tokens and test_perm_profiles.
- Side effect: the observability and performance agents ran without `OSRC_NOTIFY=0` and probably put 2-3 "Outsourcerer: …" desktop notifications on the Mac. Nothing else left the sandbox.

## Worksheet

- **Gate:** I added rows to test_perm_ask_tokens.sh (8 ASK, 4 RUN) and a §5b to test_devin_mcp_reap.sh, created test_sendq_races.sh, and registered it in conformance.sh (the runner requires every test_*.sh to be registered). I loosened nothing: every change adds assertions.
- **Real work:**
  - ea455e6: Devin overlay owns its pid before populating, and the sweep spares fresh pid-less dirs. Proof: `bash tests/test_devin_mcp_reap.sh` 20/0, was 18/2.
  - 93b97aa: sendq unique no-clobber puts, claim-before-type flush, no self-requeue, dead-claim recovery. Proof: `bash tests/test_sendq_races.sh` 5/0, was 1/4. test_composer_menu 24/0.
  - 5ddf828: perm ask rules for ruff, rspec, pyright and jq env. Proof: `bash tests/test_perm_ask_tokens.sh` 100/0, was 92/8.
- **Honesty:** Nothing claimed that I did not run. The send seam is stubbed in tests (documented above). I missed the 20:20 stop by about 35 minutes: the agents took 25-108 min each on the loaded box.
