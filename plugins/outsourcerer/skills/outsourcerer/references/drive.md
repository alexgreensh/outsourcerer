# Drive Mission Control in a real browser

Use `outsourcerer drive --list` in the repo to find a job. Run it with an installed Chromium-family browser, Python 3 and the product's normal prerequisites. Mission Control needs Bash, Git and jq.

```sh
outsourcerer drive answer phone choices-phone
outsourcerer drive --changed main --json
outsourcerer drive --all
```

The pilot checks every entry in `.outsourcerer/product-map.json`. Jobs cover the waiting count, saving an answer across reload, phone choices, lane ownership and details, finished work, plan resets, shipping and restoring, a 360 × 780 viewport, keyboard help and first use. The data is fake. The page, server, mouse and keyboard are real.

## Read the result

**Passed** means every selected entry met its expectations and saved a PNG. **Failed** means the page responded but an interaction or expectation failed. Read the last action, page excerpt, console errors and screenshot together.

**Could not check** means the driver lacked a trusted map or browser, lost a process, timed out, was cancelled or could not save evidence. A crashed browser may leave no screenshot. Exit codes are 0 for success, listing or no matches, 1 for a product failure and 2 for an incomplete check. JSON distinguishes `listed` and `no_matches` from `passed`. No arguments lists the jobs.

Screenshots stay in a unique directory under `$OSRC_HOME/drive` (default `~/.outsourcerer/drive`). A browser uses a disposable profile and mock keychain. Each entry starts a foreground server with an isolated home, state and loopback port. Drive discards the profile and seeded data when it stops. It downloads nothing.

Startup gets up to 12 seconds, opening, reloading and text up to 40, other actions 8. Missing text while more than two programs per core are waiting means could not check, never failed. A failure already seen stands if time then runs out. The run limit is 115 seconds plus process cleanup. Cancel with Ctrl-C. Resume by naming the unfinished IDs. Each restarts from its seed so a previous answer cannot mask a failure. See the [run states](../../../../../docs/STATE-MACHINES.md#drive-a-product-map).

## What a lane can run

The output identifies the Git revision supplying both the map and start command. A lane uses its proof pin, even if it supplies another diff base. A missing or mismatched lane pin requires the orchestrator to use `outsourcerer proof base LANE --dir DIR BASE`. Outside a lane, `--changed BASE` reads from the named base shared with another branch. Otherwise the default branch supplies the map on a topic branch. A clean, owned checkout can supply its own committed map. Local edits to the map cannot change the steps. A replaced local launcher is refused.

The product itself runs from the checkout, with a restricted environment. Only use a repository and product you trust. Separate state and browser profiles provide no OS sandbox for product code.

When a proof already has a checkout and base, `proof run` selects jobs by changed source paths, including shared dependencies. It adds `drive` to `proof.json` with the source, run states, per-entry results and screenshot paths. This is report-only. The normal command results, proof stamp, retry count and review rules stay in force. Missing maps and unmatched paths add nothing. An unavailable browser leaves the proof verdict alone.

## Write a map

Commit [`.outsourcerer/product-map.json`](../../../../../.outsourcerer/product-map.json) on the base branch. Keep each entry about one user goal.

The `choices` seed starts a separate worker process and queues three choices.
`choices-phone` taps **Fine** on the irreversible one at 360 by 780, sends it
and checks that the long name fits and the console stays clear.

* `start` is a foreground command as an array of arguments. Drive replaces `{port}` with the allocated port and sets `PORT`. Bind to `127.0.0.1`. Start without opening a window. No step can launch a shell or evaluate code.
* `root` is an optional prefix for the case-sensitive path patterns in `shared` and each entry's `paths`. Include the trailing slash. Patterns use Python fnmatch, so a star can match slashes.
* Give each entry an `id`, `what`, `where`, `paths`, `steps` and `proof`. IDs start with a lowercase letter and can contain lowercase letters, digits, underscore and hyphen, up to 64 characters. The default `empty` seed gives a fresh home. `mission-control` adds the Parcel delivery board, jobs, decision and cached plan windows. `hub-empty` gives an empty authenticated hub.
* Start with `["open","/"]`. Use a local path. Actions are `["click","Friday"]`, `["type","Note","After lunch"]`, `["press","?"]`, `["wait for text","Saved."]`, `["resize",360,780]` and `["reload"]`.
* Put expectations in `proof`. Use `["expect text","Saved."]` for a rendered substring, `["expect visible","Note"]` or `["expect not visible","Send answer"]` for a named element, `["expect no console error"]` and `["expect nothing overflows sideways"]`. Choose unique visible labels or accessible names. A click checks the center before and after moving the pointer. A covering panel fails the step.

## Measure the pilot separately

From the skill's `scripts` directory on the pilot machine, run `bash tests/drive_pilot.sh` on the committed branch with Node available for the existing hub tests. The pilot makes local temporary copies, runs the comparison suites on a clean copy first, measures 10 clean runs and applies the 10 patches separately. It prints the table and retains logs and PNGs in the announced folder. A skip, setup problem or unavailable driver invalidates the comparison.

The fixed bar is **at least 3 extra catches, zero false alarms in 10 clean runs and under 120 seconds for every clean run of all entries**. Browser startup, real rendering and clipping, input and focus, the live hub round trip, screenshots, process cleanup across platforms and these thresholds require a real pilot.

The registered `test_drive.sh` uses a local fake DevTools endpoint. It repeats targeted checks with broken copies of the driver and proof hook. It cannot measure the browser bar.
