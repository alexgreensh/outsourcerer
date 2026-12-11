# Lane naming: hand-in (wave 2, 2026-12-11)

## What changed
Aliases only. Nothing renamed, nothing removed, old names work silently.

| New name | Reaches | Where |
|---|---|---|
| `checkin` | `brief` | lib/naming.sh |
| `spend` | `tab` | lib/naming.sh |
| `advisors` | `second-opinion` | lib/naming.sh |
| `supervise --install` / `--uninstall` | `watcher install` / `uninstall` | lib/naming.sh |
| `connect codex\|droid\|cursor\|hermes` | `parity-<host>` | lib/naming.sh |
| `connect devin` | `parity` | lib/naming.sh |
| `connect` (no host) / `connect <bad>` | usage, exit 0 / refusal naming the hosts | lib/naming.sh |
| `mode autopilot` / `mode ask-first` | `auto` / `manual` (stored value unchanged) | `cmd_mode` in outsourcerer.sh |

- **How:** `_osrc_name_resolve` runs once in `main()`, after the global flags and before `local cmd`.
  It rewrites argv to the canonical verb, so an alias goes through the same dispatch arm *and* the
  same `_state_home_preflight` exemptions and blind-turn tiers as its original. No duplicate arms.
- **--help:** the first line said "delegate ... to Devin CLI models (default GLM-5.2)". Now it says
  what the tool is today, and line 2 names the verbs a person would type. The help ends with a
  "Names to hold" block (one watcher word, three views mc/fleet/tab+spend, the mode names, checkin,
  advisors, connect). The unknown-verb hint lists the new names.
- **One set of mode names everywhere:** the mode menu, `_mode_meaning`, the error text, SKILL.md,
  README (4 spots) and references/model-advisory.md now say autopilot / ask-first / hybrid.
- **outsourcerer.sh:** 18,821 to 18,820 lines (all edits in place, one line net removed).
- CHANGELOG: one line under Unreleased. Conformance: `test_naming_aliases` registered.

## Proof
- `nice -n 10 bash tests/test_naming_aliases.sh` → `naming aliases: 34 passed, 0 failed`, rc=0
  (2m58s wall at load average ~400; 2.1s user CPU). Layer 1 runs the real `main()` with only the
  leaf handlers stubbed and asserts alias and original produce the identical handler + argv for all
  12 pairs; a negative control shows `checkin` is "unknown subcommand" once the resolver is removed;
  a coverage check reads every alias arm from lib/naming.sh and fails if one has no case. Layer 2
  runs the real script: `mode autopilot` writes `auto`, `ask-first` writes `manual`, `auto`/`manual`/`B`
  still accepted (reset between each), the menu teaches the new names, `spend` and `tab` print
  identical output, `connect` usage and refusal, `--help` alias block and new first line, the hint.
- `nice -n 10 bash tests/test_copilot.sh` → rc=0, 27 PASS (mode code touched).
- `python3 scripts/check_file_size.py` → `file-size: OK (18 changed file(s) checked, limit 1000)`.
- `bash -n` on outsourcerer.sh, lib/naming.sh, the test → clean. Ran under /bin/bash 3.2.57.
- The `test_factory_land` #24 hint assertion (`plan|task|land|flow` and `exclude` in the hint):
  checked by grep that the substring is unchanged; the suite itself was not run.

## Not verified
- Full conformance (by brief: the orchestrator runs it at integration). Not run: test_factory_land,
  test_heartbeat_rearm_command, test_lanemsg (they touch the unknown-verb text or `brief` output).
- `connect <host>` end to end against a real host install: the alias is proven to reach
  `parity_codex` etc.; the parity functions themselves were not executed (they write into
  ~/.codex, ~/.factory, ~/.hermes).
- `connect devin` under a non-devin `--provider`/`OSRC_PROVIDER` dies with parity's existing
  "parity syncs into Devin only" message, same as `parity` does. Not changed.
- PowerShell / .cmd wrappers: they forward argv to outsourcerer.sh, not re-checked on Windows.

## Left for later (from the draft, not in this slice)
- Caps under one noun (`caps set|ls|tap`): Medium, three code paths.
- Folding `heartbeat` into `supervise`; hiding `watch`/`heartbeat`/agent-only verbs from help's first screen.
- `plan start --recipe` for flows; README restructure to the three views and four shapes.
- Agent wording "check-in" instead of "brief" in SKILL.md (the agent still runs `brief`; harmless).

## Doctrine worksheet
- **Gate:** added `tests/test_naming_aliases.sh` and one registration line in `tests/conformance.sh`.
  No existing test, check, golden, tolerance or CI file changed. Inside my own new test, two first-run
  failures were test bugs, fixed honestly: the handler stub printed a trailing space when called with
  no args (alias and original matched each other; the expected string lacked the space), and the help
  check demanded substrings in an order the help does not print. Each substring is still required.
  I also tightened one check (reset before each old-mode-name check, so it cannot pass on a leftover value).
- **Real work:** `ce90f97` aliases + mode names + help + docs; proved by the test command above.
  This hand-in commit adds research/naming.md only.
- **Honesty:** leaf handlers are stubbed in layer 1 only, to prove routing; layer 2 runs the real
  script without stubs. Nothing claimed that was not run, beyond the "Not verified" list.
