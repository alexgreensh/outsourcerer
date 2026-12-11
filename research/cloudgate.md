# Lane cloudgate: the cloud gate stops blocking where it protects nothing

Paths below are relative to `plugins/outsourcerer/skills/outsourcerer/scripts/`.

## What changed

- `lib/cloudgate.sh` `_secret_scan` takes an optional 3rd arg `ctx`.
  - `hosted`: after the credential-file sweep, hits that pass `_cred_hit_ignored_untracked` (gitignored AND
    not tracked) are dropped, with a one-line stderr note. Any tracked or unignored hit still dies. The
    pasted-value block and pattern count run unchanged. A failed scan still fails closed (checked before the filter).
  - `session`: same block; the refusal for a gitignored file now says an interactive session does not
    isolate itself and names `run`/`edit` (which auto-isolate, issue #51) or starting from a worktree.
  - No ctx: byte-identical behaviour and message to before.
- `_cloud_disclose` takes an optional 4th arg `ctx` and passes it through.
- `lib/cloudrun.sh` `cloud start` calls `_secret_scan "$packtext" cloudrun hosted`. Why this is safe: the
  hosted vehicle clones the pushed remote (`lib/cloudrun.sh` header; preflight refuses unpushed commits and
  warns that uncommitted files never reach the session), so an ignored untracked file cannot travel.
- `outsourcerer.sh`: both `session start` `_cloud_disclose` calls pass `session` (2 lines edited, 0 added).
- `--where local`: `cloud start` already refuses it before the gate; the model-API lanes (run/edit/session/image)
  keep the full block. Nothing there changed.
- CHANGELOG: one line under Unreleased.

## Proof

| Command | Result |
|---|---|
| `nice -n 10 bash tests/test_cloudrun.sh` | `=== 152 passed, 0 failed ===` (6 new checks: A3 passes + note, same file still blocks devin, session hint names run/edit, unignored .env blocks, G2 tracked .env on a pushed branch blocks) |
| `nice -n 10 bash tests/test_cloud_autoisolate.sh` | `RESULT: 43 passed, 0 failed` (existing hint assertion still matches) |
| `nice -n 10 bash tests/test_cloud_gate.sh` | `RESULT: 54 passed, 0 failed` |
| old vs new `_secret_scan` on a repo with an ignored `.env` (HEAD's lib vs edited lib, scratch repo) | old: dies for ctx none/hosted/session; new: dies for none and session, passes for hosted |
| `bash -n` on the 3 edited shell files, `/bin/bash` 3.2.57 | clean |
| `python3 scripts/check_file_size.py` | `file-size: OK` |

The A3 test is red on the old code (the old `_secret_scan` ignores the extra arg and dies, see row 4).

## Not verified

- Full conformance (per brief, the orchestrator runs it). No new suite, so `conformance.sh` is unchanged.
- That every real vendor (Claude cloud, Devin cloud, Codex cloud) clones only the pushed remote and never
  uploads the local working tree. I relied on the repo's own design (header of `lib/cloudrun.sh`, preflight).
  If a vehicle ever ships local files, the `hosted` filter must go for that vehicle.
- `session start` was not launched end to end (needs tmux + a live lane); the message is tested via `_secret_scan ... session`.
- `session start` auto-isolation itself: not done on purpose (moves the user's working dir; a UX call per debt-facts).
- `image` still blocks on an ignored file with the generic hint (untouched).

## Doctrine worksheet

- Gate: changed `tests/test_cloudrun.sh` only by adding 6 checks; no existing assertion, timeout or golden touched.
- Real work: one commit (this one). Behaviour: `cloud start` no longer refuses on gitignored untracked
  credential files; session refusal names run/edit. Proof: `nice -n 10 bash tests/test_cloudrun.sh`.
- Honesty: nothing claimed that was not run. Vehicles are the suite's existing PATH stubs (they stand in for the
  launch, not for the gate, which runs for real). Vendor clone behaviour is the one assumption, listed above.
