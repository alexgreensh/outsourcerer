# Lane mc-phone: Mission Control on the phone, server half

All paths are relative to `plugins/outsourcerer/skills/outsourcerer/`.

## What changed

- **New `scripts/lib/hub-phone.sh` (144 lines).** Everything lives here; `outsourcerer.sh` is untouched.
  - `hub link <url>` pins one artifact per user in `$OSRC_HOME/hub/artifact-url`.
    - The file is mode 600, written atomically under a per-user mkdir lock, and a symlink is refused.
    - Only `https://claude.ai/artifact/<id>` and `https://claude.ai/code/artifact/<id>` links are accepted.
    - While a URL is pinned, a different one is refused, and the error names the pinned URL ("every session writes there").
    - `--force` switches the pin and `--clear` removes it.
    - `off` and `on` toggle a separate marker, so turning sync off never loses the pinned URL.
    - `OSRC_MC_SYNC=0` also turns sync off.
    - With no argument, `hub link` prints the pinned URL.
  - `_osrc_phone_sync_tick` runs from the end of `_sv_tick` (one line in `lib/supervise.sh`). It acts only when the session owns lanes or has a card. Then it takes the per-user lock and, if the last sync is older than `OSRC_MC_SYNC_MIN` (5) minutes, compares the export with the last baseline.
    - Clock fields are ignored in that comparison: `*At`, `*_at`, `*_s`, `*Min`, `updated*`, `age*`, `idle*`, `exported*`, `generated*`, `checked*`.
    - It writes `$OSRC_HOME/hub/mc-sync/payload.json`: `{generated_at, full, projects:[changed only], removed, limits|null, skipped}`.
    - It appends `EVENT mc-sync phone` for that session. The NEXT line names the payload, the URL and `if_version`.
    - With nothing pinned, it asks once per 24 h (`OSRC_MC_SYNC_CREATE_HOURS`) for the artifact to be created and `hub link`ed.
  - Caps:
    - `OSRC_MC_SYNC_MAX_DOCS` (40) projects per payload.
    - `OSRC_MC_SYNC_DOC_MAX` (48000) bytes per doc. An oversized doc loses `history`, then lanes past 20, then its board. If it is still too big, it becomes a stub `{id,name,status,pct,next,summary≤400,truncated}`.
    - Limits are sent only when they changed.
    - Shipped projects drop out of the export after 7 days, so they land in `removed`.
- **`hub report` and `mc` print `Mission Control on your phone: <url>` when a URL is pinned.** This is one line each in `lib/hub-report.sh` and `lib/hub.sh`; `hub.sh` also gained the `link` dispatch.
- **`references/hub.md`** has a new section, "On the phone". It covers the pin, the wake, the caps, and a publish procedure: step 0 creates the artifact and links it (if another URL is already pinned, use that one); then read versions, then one batch of per-doc writes with `if_version`, retrying a lost race, then delete the `removed` ids.
- **Also:** one sentence in `SKILL.md`, one CHANGELOG line under Unreleased, and the suite registered in `conformance.sh` on its own line.
- **Event target `phone`, not `card`.** Supervise's batch printer keeps one row per target. Sharing `card` would have let `mc-sync` swallow the `EVENT card` wake, and test 7 proves both now print.

### Bugs found and fixed along the way
1. **Name clash.** `lib/mc_alive.sh` (sourced after my module) also defines `_osrc_mc_dir` → `$OSRC_HOME/hub`. That silently put the payload in the wrong folder. The tests caught it, and all phone functions are now `_osrc_phone_*`.
2. **Real regression, caught by the existing `test_supervise_tick.py`.** A fresh session with no work got the unpinned "create it" event instead of `EVENT done all`. The fix wakes only sessions that own lanes or have a card.
3. **`hub link off` would have overwritten the pinned URL.** That would let a later session create a second artifact. Off is now a separate marker.
4. **My own test was racy.** The real export moves with real time (an orchestrator going working → idle is a genuine change). The diff checks now edit the exact export the baseline came from, while the first event still runs through the real `_sv_tick` and real export.

## Proof (all under `nice -n 10`, `/bin/bash` = 3.2.57)

| Command (from `scripts/tests/`) | Result |
|---|---|
| `/bin/bash test_hub_phone.sh` | **31 passed, 0 failed**, rc 0 (final code) |
| `python3 test_supervise_tick.py` | **Ran 3, OK**, rc 0 (final code). It had failed before fix 2. |
| `/bin/bash test_card_who.sh` | 10 passed, 0 failed (code before fix 2/3, rerun pending below) |
| Mutation: the supervise hook replaced by `:` | `test_hub_phone.sh` went **3 FAIL** (no event, no payload). The hook was then restored. |
| `bash -n` on every touched shell file, `check_file_size.py` | syntax ok; `file-size: OK (limit 1000)`. hub.sh is 985, supervise.sh 898, hub-phone.sh 144. |

Final rerun of `test_card_who` + `test_hub_truth` on the committed code: see the addendum at the bottom.

`test_hub_truth.sh` on the pre-fix code: 25 pass, 4 FAIL. I believe none of these are mine:
- **"after beat":** the fixture's fake orchestrator is `sleep 300`. The suite took about 14 minutes to reach that check, so the sleeper had already exited and the session correctly reads `gone`.
- **Two speed checks:** export took 273 s against a 60 s limit, and a lock took 21 s. Neither path is touched by this change.
- **"follower starved":** single-flight export timing, also on a path this change does not touch.
- **Why the export is unaffected:** my code writes only `hub/mc-sync/*`, `hub/artifact-url` and one events row. `hub_server.py` WATCH_DIRS ignores `hub/` top-level files and every hub subfolder except decisions/projects/status/seen, so these writes never wake a re-export.

## Not verified
- **No real artifact was touched.** Publishing, `if_version` and retry happen on the orchestrator's side through the artifact data tool, and I did not run them. The procedure is prose in `references/hub.md`. No code here calls a claude.ai API, by design: the shell has no such client.
- **The page was not checked on a phone.** The plan wants that before release.
- **The baseline moves when the event is written.** If the orchestrator never publishes a payload, those docs are re-sent only when they change again or after `hub link --clear`. There is no ack command, and that is the next slice if it matters.
- **`mc` printing the phone link is checked by grep, not by running `mc`.** Running `mc` starts a server.
- **I did not run `test_hub_truth` on main for an A/B.** Its 4 failures are attributed to load by reasoning, not by a comparison run.
- **I did not run the full conformance suite**, as the brief says.
- **Not built:** `session start` output does not print the phone link (the brief named `hub report`, which is done). There is no create-under-lock flow for the first artifact beyond `hub link` refusing a second URL.

## Doctrine worksheet
- **Gate:** I added `tests/test_hub_phone.sh` and one registration line in `conformance.sh`. No existing test, check, golden or tolerance changed. In my own new suite I fixed two test-side bugs: a jq precedence slip in one assertion, and the real-time race described in fix 4. Both made the checks correct, not looser. The mutation run shows the suite still bites.
- **Real work:** commit `a8af940` adds `hub link`, `EVENT mc-sync` with a capped changed-docs payload, and the phone link in `hub report`/`mc`. Proof: `/bin/bash test_hub_phone.sh` (31/31) plus `python3 test_supervise_tick.py` (OK). The last commit adds this report.
- **Honesty:** nothing is mocked. The first event runs through the real `_sv_tick` → real `cmd_hub_export` → real `_sv_append`. The diff, cap and lock checks call the real functions on edited export JSON. I would not be comfortable with anyone reading "phone works end to end" into this: the publish half is the orchestrator's, and it is untested here.

## Addendum: final reruns on the committed code (a8af940)
- `/bin/bash test_card_who.sh`: **10 passed, 0 failed**, rc 0.
- `/bin/bash test_hub_truth.sh`: **27 passed, 2 FAIL**, rc 1. Both are speed thresholds on `cmd_hub_export` /
  single-flight, which this change does not touch: `export: 112 jq launches (limit 150), 82.0s (limit 60s)` and
  `reused pid: {"run":1} lock= took 6s`. The earlier run's "after beat" and "follower starved" failures passed this
  time, consistent with load. Still not A/B'd against main, so "load, not mine" is reasoning plus this rerun, not proof.
