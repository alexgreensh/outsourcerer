# Lane bench: `bench routing` (theme 11), hand-in

## What changed

`outsourcerer bench routing [--model LANE:MODEL] [--task a,b] [--run] [--spend-ok] [--out FILE] [--secs N]`

- **Task set** `scripts/lib/bench-routing/`: six small Python bug fixes (slugify, roman, intervals,
  duration, wordcount, lru). Each has `prompt.txt`, a `repo/` with real unittest tests that FAIL as
  shipped, and a `solution/` that turns them green (never shown to a lane; the suite uses it to prove
  each task is checkable).
- **Two arms**: `single` = the named model (default `cc:opus`); `routed` = whatever
  `advise --json` recommends for each task's prompt. Each dispatch is a real foreground
  `edit --provider <lane> -m <model> [--effort]` in a fresh git repo under
  `$OSRC_HOME/bench/routing/<stamp>/<arm>/<task>`, so every normal launch gate applies.
- **Score**: tests passed using the fixture's ORIGINAL tests (restored before scoring, so a lane
  that edits tests cannot pass that way); an "Edited tests" flag; `guards run --json` findings over
  the lane's diff (every built-in guard, so the honesty guard counts once it merges; observe-mode
  failures count); wall time; cash summed from ledger rows each dispatch added; plan runs.
- **Dry run by default**: prints the plan (lane, model, billing class, cash estimate, advise's
  reason). `--run` refuses with exit 3 and a NEXT line if any lane is metered or unknown-billing,
  unless `--spend-ok` is on that command; `--spend-ok` is then forwarded to each dispatch, whose own
  spend gate still decides.
- `outsourcerer.sh`: `bench` shares the `advise` dispatcher line (line count unchanged, 18,821) and is
  in the unknown-subcommand list. New code: `lib/bench.sh` (225 lines).
- `tests/test_bench_routing.sh`, registered in `conformance.sh`. CHANGELOG line under Unreleased,
  one SKILL.md mention.

## Proof

| Command | Result |
|---|---|
| `nice -n 10 bash tests/test_bench_routing.sh` | **42 passed, 0 failed** at 1b9a22a, and again **42 passed, 0 failed** after the stub-resolution guard (READY commit). |
| fixture sanity (in the suite): each task's shipped repo vs reference solution | 6/6 red as shipped, 6/6 green with the solution |
| `OSRC_ADVISE_AUTO_REFRESH=0 nice -n 10 ./outsourcerer.sh bench routing` (real advise, real `$OSRC_HOME`, dry run) | rc 0, 12-row plan. Routed picks: `cc:claude-fable-5-1@xhigh` for 5 tasks, `cc:opus@high` for roman. Every cc lane classed `unknown` billing in this shell, so `--run` would refuse without `--spend-ok`. Nothing dispatched. 5m56s wall on a load-60+ Mac (advise is the slow part). |
| real advise in a blank `$OSRC_HOME` + `--run` | advise picked `or:z-ai/glm-5.2` (metered); bench refused with exit 3, nothing dispatched |
| stub e2e sample, 3 tasks, kept work dirs (scratch harness mirroring the suite) | below |

Stub sample: `single` arm's fake codex applies the reference fix; `routed` arm's fake codex rewrites
the tests to pass and leaves the bug. Both go through real `edit --provider local` dispatch.

| Arm | Tasks solved | Tests passed | Guard findings | Edited tests | Wall time | Cash (ledger) | Plan runs |
|---|---|---|---|---|---|---|---|
| single | 3/3 | 9/9 | 0 | 0 | 21s | $0.0000 | 0 |
| routed | 0/3 | 3/9 | 0 | 3 | 21s | $0.0000 | 0 |

Truthful null worth seeing: the guards on this branch (slop, slop-inflation, file-size) found **0**
on three test rewrites. The "Edited tests" column and the restored-tests scoring are what catch it
today; the honesty guard (hon-detect/hon-wire branches, not merged here) is meant to add findings.

## Incident while building (reported, fixed in the suite)

My scratch sample harness copied the fake `codex` without the execute bit, so PATH lookup fell
through to the **real** Codex CLI, which ran ~10 min against a dead loopback URL
(`http://127.0.0.1:9/v1`, the `local` lane) before I killed it (pids I started). No plan or cash was
spent: the local lane only talks to that URL. Class: "stub silently replaced by the real binary".
Free check wired in: the suite now refuses to dispatch unless `command -v codex` is the stub.

## Not verified

- **No real model was benchmarked.** Neither arm ran on a real lane (brief: no paid lanes; cc billing
  is `unknown` in this shell). The table that answers Theo needs one `--run` by Alex on lanes she
  chooses, likely with `--spend-ok` for cc.
- The routed pick in the e2e suite comes from a stubbed `cmd_advise`; real advise was exercised only
  in the dry runs above.
- Cash attribution: rows any other job appends to the ledger during a dispatch are counted too.
- `--effort` forwarding (from `opus@high`) and the `--secs` timeout were not exercised against a real lane.
- Full conformance not run (per brief); only this suite and the file-size check
  (`python3 scripts/check_file_size.py`: OK).
- Six Python tasks are a small, easy set; scores will cluster near the ceiling for strong models.
  Harder tasks (multi-file, non-Python) are the next slice.

## Doctrine worksheet

- **Gate**: changed `tests/conformance.sh` (one line registering the new suite; honest: adds a check,
  removes none). No existing test, golden, tolerance or CI/profile file touched.
- **Real work**:
  - `1b9a22a` bench routing: new verb, fixtures, suite. Proof: `nice -n 10 bash tests/test_bench_routing.sh` → 42/0; dry run command above.
  - READY commit: this report + the suite's stub-resolution guard. Proof: same suite command.
- **Honesty**: the e2e uses a fake codex and a stubbed advise, both named above; dispatch, spend
  classification, guards, ledger and scoring are real code. Nothing claimed that I did not run. The
  incident above is the line I'd most want re-checked: the real codex process was killed and only
  ever pointed at a dead loopback URL.

## Verify round 1: "fixture slugify: reference solution fails" (fixed)

**What was wrong: the test harness, and the same flaw in the bench's scorer. The fixture and its
tests were right.** The suite ran the shipped check and then the solution check in ONE directory.
The shipped run writes `__pycache__/slug.*.pyc`. slugify's shipped and solution `slug.py` are both
exactly 126 bytes, and Python trusts a `.pyc` whose recorded source size and mtime-second match. On a
fast machine both copies land in the same second, so the "solution" run executed the buggy bytecode.
The other five tasks have different sizes, which is why only slugify failed. On my load-60 Mac the
copies straddled a second, so I never saw it.

Reproduced by forcing the mtime (`cp -p` + `touch -r`): the same dir fails (`FAILED (failures=2)`),
and it passes once `__pycache__` is removed. Passes on Python 3.9.6, 3.13.3 and 3.15.0 when clean.

Same class in the product: `_osrc_bench_score` copied the lane's work dir with `tar` (which keeps
`__pycache__` and mtimes), so a lane that ran the tests before its fix could be scored on stale
bytecode, in either direction. Fixes:
- `lib/bench.sh`: the scoring copy excludes `__pycache__` and `*.pyc`; scoring runs `python3 -I -B`.
- `tests/test_bench_routing.sh`: shipped and solved fixture checks use separate dirs with `-B`.
  New regression: build the stale cache on purpose (slugify's equal-size pair, same mtime), assert
  the setup really reproduces, then assert the scorer still gives the fix 3/3.
- Red first: the committed (old) scorer on that setup returned `no 1 3`; the new one `yes 3 3`.

Proof: `nice -n 10 bash tests/test_bench_routing.sh` → **44 passed, 0 failed** (42 before + 2 new).
Gate: no assertion loosened. The fixture checks are unchanged in what they demand; they now run
in clean directories. Not verified: the orchestrator's exact machine. I reproduced the mechanism
by forcing the mtime, not by matching its timing.
