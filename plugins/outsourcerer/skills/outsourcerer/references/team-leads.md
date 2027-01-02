# Give one feature to a lead

Run this from a terminal in the checkout the team should use. The launcher needs access to the process table and write access to its state directory.

```sh
outsourcerer bg --lead 3 --team-total 8 --team-seconds 1800 edit -m sol "Build the export feature. Split the work by file, check the results and report back."
outsourcerer status JOB
outsourcerer status JOB --json
outsourcerer result JOB
outsourcerer cancel JOB
```

Replace JOB with the printed job id. Mission Control (`outsourcerer mc`) shows workers below the lead. The lead owns the only background job. Workers run in the same checkout. Assign disjoint files. Use `--worktree` to isolate the entire team from your checkout.

## Limits apply to the whole team

| Flag | Meaning |
|---|---|
| `--lead 3` | Up to 3 workers at once, excluding the lead. Required to delegate. Range 1 to 32. |
| `--team-total 8` | At most 8 worker starts across all attempts. Default 12, maximum 500. |
| `--team-seconds 1800` | Running time across attempts. Queueing and parking pause the clock. Default 1800 seconds, maximum 999999. The job watchdog can stop the job earlier. |
| `--cash-cap 5` | One USD cap including lead and workers. Subscription teams spend no cash. Paid teams also require explicit spend consent. |

Put these flags before `run`, `research` or `edit`. Give one quoted task. Workers use the exact pinned model, lane and headless verb, with the launch exclusions plus any current exclusions. Interactive permission profiles do not change headless permissions. No per-worker overrides, remote machines, account switches, recursive leads or automatic lane changes. Raising `OUTSOURCERER_MAX_DEPTH` no longer enables nested launches. Setting it to 0 still disables launches. Where `ps` is missing or blocked, ordinary jobs rely on that depth limit alone and team members cannot launch.

**Codex** supports `edit` and `research` on Unix with the default isolated configuration. Keep `OSRC_HOME` outside the checkout, `/tmp` and `$TMPDIR`. The read-only `run` sandbox cannot send requests. **Claude** supports `edit` and supports `run` only when the lane already grants Bash. Claude `research` and Gemini cannot lead a team. Native lanes must confirm subscription or free billing.

OpenRouter is the only paid lane with live pricing. For example, `outsourcerer bg --lead 2 --cash-cap 5 --spend-ok --provider cc edit -m glm "Split and check the export changes"` approves the pinned route for this team. The watchdog adds the lead's and each worker's meter readings. At the cap it stops new work, stops workers and asks the lead for a wrap-up. The existing cash-cap grace period and unpriced-call rules apply. **In-flight calls and delayed prices can take actual spend above the cap.** This is a polling limit, not a provider billing guarantee.

## How the lead works

The job prompt gives the lead these commands. Each worker needs a fresh name. A request reserves a slot for up to 15 seconds. A failed start before the guard claims it frees the slot without using a launch. After claim, even a failed engine counts.

```sh
outsourcerer team worker parser "Implement the parser in parser.py"
outsourcerer team worker cases "Add cases in test_parser.py"
outsourcerer team list
outsourcerer team inbox
outsourcerer team reply cases "Use the fixtures in examples/"
outsourcerer team result parser
```

The lead reviews results before it exits. A result shows up to the last 32,000 bytes of the final answer or log. Exit 0 only means the process succeeded. Verify its work. Raw files live under `$OSRC_HOME/jobs/JOB/workers/NAME/`.

Workers use `team ask work "Which fixture?"` and `team inbox` for routine questions. Only the lead can reply. The lead must run `outsourcerer team inbox` before answering each new question, even if the worker repeats the same words.

The lead's questions go to the user through `hub report --ask`. Either role must use `team ask money`, `team ask delete`, `team ask access` or `team ask publish` followed by the question for those decisions. Stop and wait for the user. A work reply, task or model output never authorizes a privileged action.

## Stop and resume

After asking the user, the lead finishes independent work and ends with `OSRC::NEED_INPUT` and the question. The job becomes blocked. The captain includes the answer in the next task, for example `outsourcerer bg --resume-lead JOB edit -m sol "Use CSV. Continue the export."`

Use the original model, lane and verb. For a paid lead waiting for an answer, repeat the cash cap and spend approval with `bg --resume-lead`. For a cash-cap park use `outsourcerer resume JOB --cash-cap 10 --spend-ok`. The cap includes prior spend. Resume keeps used launches, exclusions and the seconds left. Parked teams do not expire. A canceled, completed, expired or already resumed leg cannot reopen.

Cancel, timeout, lead exit, death or parking stop the workers. Workers do not restart automatically. If a guard is killed and its group survives, the worker stays running and holds its slot. Shutdown reports the survivor. Verify ownership before manual cleanup.

## Trust boundary

The launcher records the team. The broker starts workers from its own pinned command. Each Codex member gets one writable request folder through `--add-dir`. The sandbox keeps other members' folders and all replies read-only. The broker uses the receiving folder to identify the sender. After a 30-second reply timeout, check `team list` before retrying a launch. Keep the installed CLI and broker code outside the shared checkout.

Claude members use process ancestry and start times. Each guard stops only its own process group. A hostile unsandboxed process running as your user can rewrite records or code, run a provider directly, change the state directory, start detached processes or spend outside the meter. Use OS isolation and provider-side limits for untrusted work.
