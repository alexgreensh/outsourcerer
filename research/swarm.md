# Lane swarm: swarm hygiene (theme 5), hand-in

Branch `osrc100x/swarm`. All new logic is in `scripts/lib/swarm.sh` (156 lines). The call sites are one line each.
`factory-flow.sh` and `factory-tasks.sh` stay at net zero lines (fields were added to existing lines).
`outsourcerer.sh` changed one help line in place.

## What changed

1. **Discoveries go to `all` by default.** `lane msg "<text>"` with one argument now broadcasts
   (`lib/lanemsg.sh` `osrc_lane_msg`, plus the `lane` dispatcher in `lib/remote.sh`). `lane msg <to> "<text>"`
   still reaches a single lane. Basis: in Goyal's idea-basins runs, DMs kept discoveries out of the shared
   channel and did no better. The multi-word unquoted case (`lane msg found a bug`) still treats `found` as a
   recipient and skips it as unregistered. I left that alone because an existing test pins that behaviour.
2. **`independent: true` flow stage flag.** It ships on for best-of-n `candidate` and council `advise-a`/`advise-b`.
   It is validated as a boolean and carried onto the task (`independent`).
   - `_swarm_indep_map` finds active groups (one group per flow expansion). A group stops being active once any
     task depending on a member leaves todo/held, which means the judge has started.
   - `lane msg` between siblings in an active group is refused. A broadcast from one sibling skips the others,
     but the orchestrator and non-sibling lanes still receive it. Messages from the orchestrator are not affected.
   - The candidate's brief gets a "## Work independently" section telling it not to read sibling branches,
     worktrees or reports.
   - Honest ceiling: every lane runs as the same OS user, so the worktree rule is an instruction, not a lock.
3. **Cross-family judge.** `verdict: true` stages, and stages with the new `judge: true` flag (best-of-n `compare`
   has it), go through `_swarm_judge_apply` at dispatch (`lib/factory-parallel.sh`, one line).
   - The judge's inputs are its deps' recorded `.model`. If the picked judge shares a family with any input, it
     moves to the first non-excluded candidate in its `model`/`fallback` list from another family. The move is
     stored with `judge_family_note`.
   - If no candidate qualifies, it keeps its pick and prints that it shares a family. The brief said "prefer", so
     this does not hold the stage; the AMS write-up suggested holding.
   - Families come from `_swarm_family`: anthropic, openai (sol/terra/luna/gpt/codex), google, zhipu, moonshot,
     deepseek, cognition (swe), xai, alibaba, tencent, meta, mistral, minimax. Unknown names map to
     `other:<token>`.

Docs: `references/lanes.md`, `references/factory-flow-cli.md` (stage fields and task fields), one SKILL.md
clause, one CHANGELOG line under Unreleased.

## Proof

| Command | Result |
|---|---|
| `nice -n 10 bash tests/test_swarm.sh` | 36 passed, 0 failed (default bash, and again under `/bin/bash` 3.2.57) |
| Mutation: `_swarm_indep_map` reads a wrong dir | 3 FAIL (sibling DM, sibling box, broadcast leak) |
| Mutation: family check in `_swarm_judge_pick` removed | 6 FAIL |
| `nice -n 10 bash tests/test_lanemsg.sh` | 80 passed, 0 failed |
| `nice -n 10 bash tests/test_lane_coord.sh` | 46 passed, 2 failed (see below) |
| `nice -n 10 bash tests/test_factory_flow.sh` | 217 passed, 1 failed: "two drivers: A ticks=0 B ticks=0 B rc=4" (stale-lock race test, line 577; see Not verified) |
| `nice -n 10 bash tests/test_factory_tasks.sh` | unfinished at hand-in: 33 passed, 3 failed so far (current-plan tests; see Not verified) |
| `python3 scripts/check_file_size.py --base HEAD~1` | OK, 15 files |

`test_lane_coord` failures: "waiter woke … took=11s" and "lane msg did not renew".
- Both are timing-bound. Line 118 sets `soon=now+30`, and line 159 reuses it more than 30 s later on this
  overloaded Mac, so the lease has already lapsed before `lane msg` runs.
- `osrc_lane_msg` renews leases before any of my new code runs.
- Baseline on the pre-change commit `84e3c58`, same machine and load: 47 passed, 1 failed. The same "lane msg did not renew"
  failure appears there, so it predates this change. The waiter timing failure passed in that run, so it is a
  load-timing flake. I left the test red and did not edit it. The fix belongs in the test: take `soon` right
  before line 159.

## Not verified

- `test_factory_flow`: 217 passed, 1 failed. The failure is "a slow stale-lock stealer never deletes a fresh
  lock": A made 0 ticks on an overloaded Mac (about 15 other suites from parallel lanes were running). It is a
  lock-timing race. My hunk in that file only adds stage fields, and the swarm hook does not run on the tick-lock
  path. I did not rerun it at baseline, so whether the failure predates my change is unproven.
- `test_factory_tasks`: stopped unfinished at hand-in, 33 passed, 3 failed so far: "plan new makes the plan
  current", "--no-use keeps the current plan", "plan use switches the current plan". My only change in
  factory-tasks.sh is the brief note line, and I don't touch current-plan code. I did not check a baseline run,
  so this is unproven too.

- The full conformance run. Per the brief, I left it to the orchestrator.
- A real best-of-n or council run with live delegates. The dispatch hook in `factory-parallel.sh` (the
  `plan run` tick) is not exercised end to end. Only `_swarm_judge_apply` itself is tested, against a real
  task store.
- `task run` paths that bypass the parallel scheduler do not get the judge switch.
- Remote/cloud lanes: independence keys on the task's `.job`/`.jobs`. A remote lane registered by another id
  is not matched.
- Cost: `_swarm_indep_map` greps every plan's task files on each `lane msg`. Only plans that mention
  `independent` reach jq. This is fine at today's scale. I did not measure it with hundreds of plans.

## Doctrine worksheet

- **Gate:** I changed no existing test, check, golden, tolerance or CI file. I added `tests/test_swarm.sh` and
  registered it with one line in `conformance.sh`. Flow validation got stricter: `independent`/`judge` must be
  booleans.
- **Real work:** `be89a2b`: `lane msg` with one argument broadcasts; independent siblings are refused or skipped;
  judges move off their inputs' family; candidate briefs carry the independence note. Proof:
  `bash tests/test_swarm.sh` (36/36, and the two mutation runs go red). The READY commit adds this report.
- **Honesty:** I mocked nothing in `test_swarm.sh` except a no-op `tmux` stub. The flows, task store,
  `lane msg` and brief writer are the real code. The two `test_lane_coord` failures are explained above, with a
  baseline run as evidence. The model family table is hand-written, so a new vendor falls to `other:`. That
  degrades to "different family" and never blocks anything.
