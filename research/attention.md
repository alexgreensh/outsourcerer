# Lane attention: one attention state per lane (wave 2)

Branch `osrc100x/attention`. Paths below are relative to `plugins/outsourcerer/skills/outsourcerer/`.

## What changed

Every lane now resolves to one of five words, the same word everywhere it shows:

| state | from (data that already existed) |
|---|---|
| `needs-you` | fleet `blocked?`/`blocked`; hub attention `approval`, `question`, `limit`, `review` (unreadable verdict) |
| `stuck` | fleet `unresponsive?`, `stopped`, `failed`, `dead` (not canceled), an unknown state on a lane of ours, proof `rounds.json` stopped; hub `proof`, `stalled`, `failed` |
| `working` | fleet `working`, an observed external process with no readable state; hub `working` |
| `done-verified` | finished/READY, plus one of: a passing `proof.json` whose method ran real checks (not `none` or `review`), a MERGE review verdict, status Merged/Shipped/Approved |
| `done-unchecked` | finished/READY/idle/ended/canceled with none of the above |

- `scripts/lib/attention.sh` (new, 88 lines): the jq rules (`attn_hub`, `attn_fleet`), `osrc_attn_proof_map`
  (one jq over `proof/*/proof.json` + `rounds.json`), `osrc_attn_fleet` (tags a fleet snapshot), and the
  fleet table `_fleet_ls_group`, moved out of outsourcerer.sh with an ATTENTION column in place of NEEDS-YOU.
- `outsourcerer.sh` shrinks from 18821 to 18794 lines: the table function left; `cmd_fleet_ls` runs the snapshot
  through `osrc_attn_fleet` (so `fleet ls --json` carries `.attention`); `fleet show` prints it on the State line.
- `scripts/lib/hub-truth.sh`: every exported lane gets `attentionState` next to the existing finer
  `attention`, which stays as the reason. This is the field Mission Control can render.
- `references/hub.md` "Attention" says how the ten reasons roll up into the five words. CHANGELOG has one
  Unreleased line. `tests/test_attention.sh` is registered in conformance.sh.
- No new polling: everything is computed inside `fleet ls`/`fleet show`/`hub export` runs that already happen.
  The test asserts that attention.sh has no loop.

One judgement call: `fleet ls` on this Mac observes about 214 outside processes whose state is `unknown`
("read-only observation"). My first mapping called them `stuck`, which would flood the table with false alarms.
They read `working` now (seen alive, nothing more known). Our own lanes with an unreadable state still read
`stuck`.

## Proof (all under `nice -n 10`, macOS /bin/bash 3.2, load average 360-490 throughout)

| command (from scripts/tests) | result |
|---|---|
| `bash test_attention.sh` | 12 pass 0 fail (final run, after the fleet show change) |
| `bash test_hub_attn.sh` | 40 pass 0 fail |
| `bash test_fleet_states.sh` | 9 pass 0 fail (it calls the moved `_fleet_ls_group`) |
| `bash test_fleet_cc_peers.sh` | see below |
| `bash test_hub_truth.sh` | see below |
| `bash -n` on attention.sh, hub-truth.sh, outsourcerer.sh, test_attention.sh | clean |

test_attention covers each state on both surfaces: a 17-lane hub fixture through `_osrc_hub_truth`; a real
`cmd_hub_export` with three real job dirs (working / done-unchecked / done-verified from a passing proof.json);
a 14-item fleet snapshot through `osrc_attn_fleet` with real proof.json, rounds.json and a MERGE review item;
the table; `cmd_fleet_ls --json`; and `cmd_fleet_show`.

In the two end-to-end fleet cases, two things are stubbed: the machine-wide process scan
(`_external_session_observations`, which reads every process on the computer and took 5 min a call under this
load) and `_fleet_cc_cli_reconcile` (it runs `claude agents`, which would read the real account into a test).
Everything from the snapshot onward is the real code.

**test_fleet_cc_peers**
- "fleet show allowed peer-controlled header injection" failed once, and that was my change: the test pins
  `fleet show` at exactly 11 header lines, and I had added a 12th (`Attention:`). Fixed by moving attention onto
  the State line. The test was not touched, and it passes now.
- "lazy ancestor reconciliation left managed and peer rows duplicated" **fails on untouched HEAD too**
  (separate HEAD worktree: 14 pass 1 fail). Pre-existing; not mine.
- "stale CC state clobbered or duplicated a managed row" passed in my first run and failed in my second. It
  only exercises `_fleet_snapshot_collect`, which this diff does not touch. Rerun on my branch: 14 pass 1 fail, the same single pre-existing failure as HEAD. It was flaky under load.

**test_hub_truth**: 24 pass 5 fail on my branch: "after beat" orchestrator liveness, export 207.6 s against a
60 s limit (112 jq), single-flight runs=2, reused pid lock took 27 s, follower starved. All five are timing or
lock races. My only change there is one extra jq def and field inside an existing jq call. Untouched HEAD in a separate worktree, at the same load: 27 pass 2 fail (the export time and reused pid cases), with the same 112 jq launches, so this change adds no jq. Rerun on my branch once load fell to ~60: **28 pass 1 fail**. The one failure, reused pid lock (6 s), also fails on HEAD. The three extra failures in the first run were load.

## Not verified

- The full conformance run (the orchestrator runs it at integration, per the brief).
- Mission Control does not draw `attentionState` yet. The page still bands lanes by the finer `attention`
  (same rule, so they agree). A badge using the new field is the next slice.
- Plain `outsourcerer status` (the job table) has no ATTENTION column. That would mean growing outsourcerer.sh's
  `cmd_status`. `fleet ls`/`fleet show`/`--json` carry it.
- `done-verified` trusts proof.json's `ok` without checking that its `head` is still the lane's current head.
  The hub had the same gap before. A lane that moved after its proof can read verified until the proof is rerun.
- `fleet ls` on the real machine was run once in a scratch HOME (5 min, the 214 external rows above). It
  was not run against the real `~/.outsourcerer` state.
- No timing numbers for the extra jq pass in `fleet ls`. It is one jq over the snapshot plus one over the proof files.

## Doctrine worksheet

- **Gate:** I changed no existing test, check, golden, tolerance or CI file. conformance.sh gains one line that
  registers the new suite. The fleet show line-count test went red because of my change, and I fixed the code,
  not the test.
- **Real work:** commit `0e7af42` adds the attention state to fleet ls, fleet show, fleet ls --json and the hub
  export (`bash test_attention.sh`, 12/0). The final READY commit adds this hand-in only.
- **Honesty:** every result above was run. Mocked: the machine process scan and `claude agents` in two
  end-to-end cases (named above). I would be comfortable seeing it re-checked line by line. The two
  load-sensitive suite failures are reported as they came out, not explained away beyond the HEAD comparison.
