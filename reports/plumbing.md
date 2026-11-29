# 0.18.1 lane `plumbing`: Devin headless checks, lane names, multi-task add, current plan per owner

Base: `main` at 9a95053 (v0.18.0). Work was done in a hosted Linux session (GNU bash 5.x), with
fake `devin`, `agy` and `tmux` binaries. No vendor CLI or network service was called.

New suite: `scripts/tests/test_plumbing_lanes_plans.sh` (51 checks, added to `tests/conformance.sh`).
- **After (this branch):** 51 passed, 0 failed (run 3 times while developing; the last 2 runs were clean).
- **Before (the same suite run in a worktree of 9a95053):** 16 passed, 35 failed. Every item has failing
  checks on the base (details below).

## 1. Headless Devin ship tasks can run their own tests

**Mechanism.** `edit` maps to `route_delegate accept-edits`. On the Devin lane, `delegate()` ran
`devin --permission-mode accept-edits -p`. Headless accept-edits auto-accepts file edits only and rejects
every tool call that needs confirmation, so pytest and the task's `--check` never ran. Nothing told the
Devin lane that the job was a plan's ship task: `_task_dispatch` exported `OSRC_TASK_REF`/`OSRC_WORKTREE`,
but not the task shape.

**Change.**
- `_task_dispatch` now exports `OSRC_TASK_SHAPE=<ship|scout>` to the launch (`factory-tasks.sh`).
- New `lib/task-perm.sh`:
  - `_osrc_task_headless_perm` chooses Devin's safe rung from `lib/perm.sh` (`osrc_perm_flags devin safe`,
    i.e. `--permission-mode smart`) when the verb is accept-edits and the job is a ship task.
    `OSRC_TASK_CHECK_PERM=off` keeps accept-edits.
  - `_osrc_dv_headless` runs the devin call and unsets `OSRC_TASK_SHAPE` first, so the worker's own nested
    calls do not inherit the marker. A repo comment and `references/mechanism.md` say headless devin
    once rejected `smart`. If the installed devin refuses the mode with an argument error, this function
    says so in one line and runs once more on accept-edits. Ordinary worker failures are not relaunched.
  - `_osrc_task_check_rung_warn` warns at `task add` and names the fix, for a ship task on a lane that
    cannot run a command: tokenrouter (text only), local without `OSRC_LOCAL_AGENTIC=1`, warp without
    `OSRC_WARP_PROFILE`, and Devin with `OSRC_TASK_CHECK_PERM=off`. The other lanes' headless edit tiers
    already run commands (cc: `--allowedTools ... Bash`; codex: workspace-write; agy: sandbox + auto-approve;
    droid `--auto medium`; cursor `--force`; hermes; cline; pi).
- `outsourcerer.sh`: two lines edited in place (no lines added). One applies the rung; the other routes
  the devin call through `_osrc_dv_headless`.

**Not verified:** whether the real headless devin accepts `-p --permission-mode smart`. The session lane
(`lib/perm.sh`) already uses it. The fallback above covers a devin that refuses it.

**Tests.** The fake devin records the `-p` call's argv: ship -> `smart`; scout and outside-a-plan ->
`accept-edits`; `OSRC_TASK_CHECK_PERM=off` -> `accept-edits`; a devin that refuses `smart` -> 2 calls
(smart, then accept-edits) plus the message; a worker failure -> 1 call; the worker env has no
`OSRC_TASK_SHAPE`; `_task_dispatch` passes `ship`/`scout` to the launcher; the four `task add` warn/no-warn
cases. On base: all of these fail except the plain edit cases and the no-warning cases.

## 2. Every lane name works as --provider (one alias table)

**Mechanism.** Jobs, plans and the hub print lane codes (`gm`, `cx`, `dv`, ...) and dispatch vehicles
(`gmnative`, `cxnative`, `ccnative`, `ccor`, `codexor`). The `--provider` parsers stored the raw word, and
`session start` only knows `devin|dv|codex|cx|...|gemini|gm|cc|claude`. So `--provider gmnative` died with
"not supported for interactive sessions". The lane descriptors already declare the right provider
(`session_provider`, `fallback_provider`, `disp_by_provider`), but no parser read them.

**Change.** New `lib/provider-alias.sh`:
- `_osrc_provider_alias <token>` keeps any value that is already a provider (so `gemini`, `cc`, `codex`
  keep their meaning). It maps any other lane or vehicle name through its descriptor, plus a short static
  list: `dv`->`devin`, `agy`/`antigravity`/`antigravity-agy`/`gmnative`->`gemini`.
- `_osrc_provider_alias_list` prints the whole table.

All nine `--provider` parse sites in `outsourcerer.sh` now go through it (main's global flags,
`parse_model`, `_consume_flags`, bg's capture and own parse, `_factory_global_flags`), as does
`task add --provider`. All are in-place edits. Documented in `references/lanes-and-models.md`
("Lane names as --provider").

**Tests.**
- 14 aliases read through `parse_model`.
- Every name in the table whose lane holds sessions maps into session start's accepted set.
- `task add --provider gmnative` stores `gemini`; a leading `--provider cxnative` reaches task add as `codex`.
- End to end, with fake tmux and agy: `session start --provider gmnative` and `--provider antigravity-agy`
  launch `agy`. On base: `provider 'antigravity-agy' not supported for interactive sessions`.

**Known edge (documented):** `--provider cxnative run` with no `-m` becomes a `codex` run. That uses
`--provider codex`'s existing default route (OpenRouter transport, spend-gated), not native Codex.

## 3. Adding several tasks to a plan at once

**Real message:** `plan start: these lines changed since their tasks were added: 'a' (t1) 'b' (t2)`
(`lib/factory-start.sh`).

**Mechanism.** `cmd_plan_start` records a hash of each line on its task (`start_line`). On a rerun it
compares each line's hash to the record. The recorded hash was computed **after** the loop had consumed
the options field (`while [ -n "$extra" ]; do args+=...; extra="${extra#*"$us"}"; done`), so it always
hashed an empty options field. The rerun hashes the real options. Any line with `shape=`, `verb=`,
`model=`, `provider=`, `check=`, `retries=`, `hold=`, or `files=` (which adds `shape=ship`) therefore
looked edited. Appending new lines to a list and rerunning, the documented way to add tasks, was refused
for every such line.

**Change.**
- The hash is taken before the options are consumed, with a `v2:` prefix.
- Records without the prefix are compared the old way (options field empty), so existing plans are not
  refused.
- A real edit is still refused. The message now gives the rerun command and the one-task
  `task add <key> --plan <plan> --prompt "..."` command.
- Documented in `factory-flow-cli.md`.

**Tests.**
- Appending 2 lines to a 2-line list with options and rerunning gives 4 tasks; `after=` binds to the
  existing task.
- An edited prompt and an edited `check=` are both refused, and the message includes the command that works.
- A legacy-format record is not refused.

On base, the append rerun fails with exactly the reported message.

## 4. `plan new` no longer retargets another session's plain `task ...`

**Mechanism.** One machine-wide `$OSRC_HOME/plans/current`, written unconditionally by `plan new`
(unless `--no-use`) and by `plan use`. A second orchestrator's `plan new` moved every other session's plain
`task add`/`task ls` to its plan.

**Change.** New `lib/plan-current.sh`, replacing `_plan_current` in `factory-tasks.sh`:
- **Owner id.** The owner is `OSRC_PLAN_OWNER`, else `CLAUDE_CODE_SESSION_ID` (the id
  `lib/owner_scope.sh` uses). A session with an owner keeps its own pointer at
  `plans/.current.d/<owner>` and reads it first.
- **Who set the machine-wide plan.** `plans/current` records `owner=<id>` on line 2 when a session
  sets it. Line 1 is unchanged, so old readers keep working.
- **When `plan new`/`plan use` leave it alone.** Neither changes the machine-wide plan when it is a live
  plan someone else set. With an owner, the session gets its own pointer and a one-line note. Without
  an owner (a terminal), `plan new` leaves the current plan, says how to switch, and an explicit
  `plan use` still switches.
- **`plan rm`** drops every pointer to the removed plan.
- **No other owner:** the behaviour is unchanged, and the current file is still one line.

`factory-tasks.sh` loads `plan-current.sh` and `provider-alias.sh` itself, because several suites source
it on its own. Documented in `factory-tasks-cli.md`.

**Tests.**
- With sessions A and B: A's `plan new` sets current. B's `plan new` leaves it, with a message, and each
  session's plain `task add` lands in its own plan.
- A terminal's `plan new` leaves A's plan current and prints the switch command; its explicit `plan use`
  switches. A still lands in its own plan afterwards.
- `plan rm` clears B's pointer. With no other owner, the old one-line behaviour holds.

On base: B's `plan new` moves current, and A's and B's tasks land in the wrong plan.

## Existing suites run (each once, niced, `env -u CLAUDE_CODE_SESSION_ID`)

| Suite | Result |
|---|---|
| test_plumbing_lanes_plans (new) | 51 passed, 0 failed (base 9a95053: 16 passed, 35 failed) |
| test_factory_tasks | 175 passed, 0 failed |
| test_factory_flow | 216 passed, 0 failed (457 s) |
| test_factory_land | 116 passed, 0 failed |
| test_rv_factory | 18 passed, 0 failed |
| test_perm_profiles | 96 passed, 0 failed |
| test_devin_edit_note | 8 passed, 0 failed |
| test_devin_alias_resolution | 6 passed, 0 failed |
| test_devin_launch_gate | 16 passed, 0 failed |
| test_devin_org_policy_posture | 12 passed, 0 failed |
| test_devin_printmode_hang | 12 passed, 0 failed |
| test_cc_devin_selfheal | 9 passed, 0 failed |
| test_no_silent_escalation | 21 passed, 0 failed |
| test_session_capabilities | 12 passed, 0 failed |
| test_interactive_default | 16 passed, 0 failed |
| test_perm_denial_precision | 15 passed, 0 failed |
| test_lock_owner_probe | passed |
| test_lean_launch | OK |
| test_bg_provider_after_verb | 29 passed, 0 failed (after the second commit) |
| test_lane_fallback | 20 passed, 0 failed (after the second commit) |

Two suites failed on the first commit, and the second commit fixes the cause:
- **test_bg_provider_after_verb** (16 failures). It sources a copy of the script that has no `lib/` beside
  it, so `_osrc_provider_alias` was missing and every `--provider` read as empty. Now
  `outsourcerer.sh` defines a pass-through fallback right after its lib loader.
- **test_lane_fallback** (1 failure). It greps for the literal `devin --model ... --permission-mode "$perm"`
  call. The Devin launch now falls back to that exact call when `lib/task-perm.sh` is not loaded,
  which also keeps a lib-less copy from launching devin with an empty mode.

After the fix I re-ran the affected suites: test_bg_provider_after_verb, test_lane_fallback,
test_devin_edit_note, test_devin_alias_resolution and test_plumbing_lanes_plans are all green.
The full conformance suite was not run here; it is left to CI.

## Size and rules

- `outsourcerer.sh` is unchanged at 18828 lines (in-place edits only); `factory-tasks.sh` went from
  1576 to 1568 lines.
- New files are small: `provider-alias.sh` 55 lines, `task-perm.sh` 75, `plan-current.sh` 82, the new
  test about 255.
- No associative arrays, mapfile or `timeout`.

## Round 2

Fixes for the review of 19edf39. Each has a check in `tests/test_plumbing_lanes_plans.sh` that
fails on 19edf39 and passes now. Final suite run: 76 passed, 0 failed (was 51).

- **P1, `$(case ...)` in `lib/task-perm.sh`.** The four patterns inside the command-substituted
  `case` in `_osrc_task_check_rung_warn` now use the `(pattern)` form, like `lib/limits.sh`.
  New section 0 of the suite runs `bash -n` on `task-perm.sh`, `plan-current.sh` and
  `provider-alias.sh` under `bash`, `$OSRC_TEST_BASH` and `/bin/bash` (whichever exist). It also
  runs a static awk check that every pattern inside a `$(case ...)` starts with `(`, which catches
  the 3.2 problem even on Linux where bash 4+ parses the bare form. On 19edf39 the awk check names
  lines 67-70. This was not run under bash 3.2 here (no bash 3.2 in this cloud).
- **P2, the "devin refused the mode" check.** `_osrc_dv_mode_refused <file> <mode> <rc>` now
  returns 0 only when rc is the usage code (2, or 64) **and** a stderr line has `--permission-mode`,
  the mode as a whole word, and an argument-error phrase ("invalid value", "unknown value", ...).
  Test: the four reviewer lines (`unsupported model`, `unknown marker ... strict mode`,
  `permission denied`, `test_smart.py ... invalid literal`) under rc 1 and rc 2 each give exactly
  one devin call (8 checks; on 19edf39 every one matched). The real clap error with rc 2 still
  falls back once; the same error with rc 1 does not.
- **P3, ownerless `plan new`.** A caller without an owner always makes its new plan the
  machine-wide current plan, as on main. A caller with an owner still keeps another owner's
  machine-wide plan and gets its own pointer. Tests: after session A's `plan new pa`, a terminal
  `plan new ph` exits 0, makes `ph` current, and the next plain `task add` reports and lands in
  `ph` with `pa` untouched. A terminal `plan start` also makes its plan current. Session A's next
  plain `task add` still lands in `pa`.
- **P4, `OSRC_TASK_SHAPE` leaking into nested calls.** `run_job` reads `OSRC_TASK_SHAPE`, unsets it
  with the other per-job markers, and passes the value to its job child only, as
  `OSRC_JOB_TASK_SHAPE`. When `lib/task-perm.sh` is sourced in the child, it moves that value into
  `_OSRC_TASK_SHAPE`, which is never exported, and unsets the handoff. It also unsets an exported
  `_OSRC_TASK_SHAPE` inherited from the environment, and keeps the value if the libs are sourced
  again. `_osrc_task_headless_perm` and `_osrc_dv_headless` read only `_OSRC_TASK_SHAPE`. Tests
  (end to end through `bg`/`run_job` with fake CLIs):
  - A droid ship job's worker sees no shape variable.
  - That worker's nested `outsourcerer --provider devin edit` launches devin on accept-edits.
    On 19edf39 the worker saw `ship` and the nested devin got `smart`.
  - A Devin ship job still runs on `smart`, and its nested call keeps accept-edits.
  - A stray `OSRC_TASK_SHAPE=ship` in the environment no longer raises the mode.
  `outsourcerer.sh` stays at 18828 lines.

Seen while testing, not fixed: in a test home, `outsourcerer --provider gemini bg edit ...` (and
`--provider gm`) launched a job that failed with `bg: pinned provider changed; refusing to
dispatch.` (lane gmnative). Not checked on main.

Runs: `tests/test_plumbing_lanes_plans.sh` once per fix (4 runs, all green at the end of each
round), plus ad hoc fake-CLI end-to-end runs. No other suite touched; the full conformance suite
was not run.

## Round 3

**Pinned bg jobs died on every native lane.** `outsourcerer --provider gemini bg edit ...` (and
`gm`, `gmnative`, `agy`, `antigravity`, `antigravity-agy`) failed in the job with `bg: pinned
provider changed; refusing to dispatch.`. So did `bg edit -m sol` (Codex native) and
`bg edit -m opus` (Claude native). Mechanism: the bg parent pins the preflight's vehicle and
launches the child with `--provider <vehicle>` (`gmnative`, `cxnative`, `ccnative`). The child's
argv parse sends that through the round-1 alias table (`gmnative -> gemini`, `cxnative -> codex`,
`ccnative -> cc`). `_osrc_pinned_resolve` then compared the aliased `$PROVIDER` with the raw
`_osrc_pin_provider` output. The other pinned lanes (devin, codexor, ccor, local, claudex and the
engine lanes) map to themselves, so they were not affected.

- **Pre-existing?** No. It came in with this lane's round 1 (efb4070, the alias table). Reproduced
  with fake `agy`/`codex`/`claude` in a test home on 9c24fed: gemini, gm, gmnative, agy,
  antigravity, `-m sol` and `-m opus` all fail. On main (9a95053) gemini, gm, `-m sol` and
  `-m opus` all dispatch. main has no `lib/provider-alias.sh`.
- **Fix** (`lib/bg-pin.sh`, one line plus a guard): compare
  `_osrc_provider_alias "$PROVIDER"` with `_osrc_provider_alias "$(_osrc_pin_provider "$_OSRC_PIN_DISP")"`.
  The same alias table is used on both sides. The dispatch vehicle (`disp`) and the model are
  still pinned exactly, and a pinned route that names no known lane now dies explicitly. Note:
  "same canonical provider" follows the alias table. A pinned `ccnative` child therefore accepts
  `--provider ccor`/`or`/`openrouter`, which the table maps to `cc`. It still dispatches on
  `ccnative`, because `disp` is pinned.
- **Tests** (`tests/test_plumbing_lanes_plans.sh`, section 5):
  - Unit: for each of the 17 pinned lanes, every token in `_osrc_provider_alias_list` that
    canonicalizes to that lane's provider passes `_osrc_pinned_resolve` (parsed through
    `parse_model --provider`) with `disp` unchanged. devin/droid/gemini/codex/cc, when their
    canonical name differs, die with `pinned provider changed`.
  - End to end through `bg` -> `run_job` -> the pinned child: each Gemini alias reaches fake
    `agy -p`, `-m sol` reaches `codex exec`, and `-m opus` reaches `claude -p`.
  - A pinned child given a genuinely different `--provider` is refused before any CLI runs:
    gmnative+devin, and cxnative+cc.
  - Against the old `bg-pin.sh` these new checks fail 9 ways. With the fix the file passes 88/88.

Runs: `tests/test_plumbing_lanes_plans.sh` (88/88; and once with the old lib to confirm the new
checks catch the bug), `tests/test_p56_r2.sh` (the bg pin suite; result below). No conformance
suite. Run on this host's Linux bash only; no bash 3.2 here.
