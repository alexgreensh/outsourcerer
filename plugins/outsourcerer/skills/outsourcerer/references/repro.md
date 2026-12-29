# Check a bug before starting a fix

Run from the captain's checkout of a trusted project with a committed [product map](drive.md). The command reads a local report or a GitHub issue and prints one JSON verdict. It never posts, edits the product, or starts a repair.

```sh
outsourcerer repro --file bug.txt
outsourcerer repro --issue 'OWNER/REPO#123' --base main
outsourcerer repro --file bug.txt --model ID
```

Name the exact affected text or control and its symptom together. Add a job ID from `outsourcerer drive --list` when multiple jobs use that label. Include the reported version on its own line if known. For example, a report for the bundled map could read

```text
Job: phone
Send answer is off screen.
Version: v1.2.0
```

The optional version is a local tag or a 7 to 64 digit hexadecimal commit ID in the selected base's history. The example tag must exist locally to compare versions. Nothing is fetched. The default base is the committed `HEAD`. Uncommitted edits stay out of the check.

## Draft a missing check

Repro first looks for one matching check in the map. This costs nothing and skips the worker even with `--model`. If the match is missing or ambiguous, add `--model ID` to request one read-only `run` in a disposable checkout. Replace `ID` with your chosen model. The worker receives the map jobs, allowed operations and the report as untrusted data with recognized links and attachments removed. Review sensitive reports before sending them to a model.

The worker can start from a mapped job's actions or open a local path from scratch. It can add actions and one final expectation. The captain checks the response against the product map rules and uses only the base map's launcher. Replies are limited to 16 KiB and 32 actions including inherited steps. The report must name the expected text, ignoring case and spaces, or mention the console error or overflow being tested. The words of any text the draft expects to see must also appear in the product's files (counts and punctuation are ignored), so quoting the complaint itself is never counted as a missing label.

**Confirm the draft matches the report.** The result names the requested model in `check.drafted_by`. Review the saved `check.json` before accepting the held task. The draft does not change the map, so running the original job alone will skip the new assertion.

## Read the evidence

The run ID appears on stderr at startup. Find the record under `$OSRC_HOME/repro/ID/result.json`, with the selected steps in `check.json` and screenshots in separate attempt folders. Keep this private. Links, attachment names and page excerpts can contain sensitive data.

**Reproduced** requires two clean runs on the pinned base. A mapped check can fail once for the reported reason and read “sometimes, 1 of 2”. Run `outsourcerer drive JOB` on the recorded revision to see the full mapped journey. A draft must pass every action and fail the final expectation **both times**. One failure or a failed earlier step gives “could not check”.

**Already fixed** requires two base passes and two matching failures on the reported version. For up to 64 first-parent changes, a binary search reports a failing parent and passing commit. This assumes one switch from broken to working. A containing local version tag such as `v1.2.3` through the base is release evidence. Missing tags leave publication unconfirmed.

**Cannot reproduce** means every applicable attempt passed. Inspect the selected check, commits, browser versions and system in the record. Without a version the comparison covers the base alone.

**Needs information** saves up to three questions locally. The selector handles mapped missing or still visible text, covered, disabled or off-screen controls, overflow and console errors. Without a unique match, supply more detail or request a draft. An expectation missing from the report also needs clarification.

**Could not check** covers setup, admission, worker or browser trouble, missing maps, unrelated failures, a changing base, cancellation and timeout. This exits 2. Completed verdicts exit 0. A partly written run without a verdict proves nothing.

## Resume or create a held task

```sh
outsourcerer repro --resume ID
outsourcerer repro --hold ID --plan PLAN
```

Cancel with Ctrl-C. Resume rereads the source and resolves the base again, even after a crash. Use `--base SHA` to pin a retry. Repeat `--model ID` to request another draft. Every run has its own directory. A forced stop may leave scratch files in the old directory. A second run can wait for admission and never borrows the first run's results.

Only request a task for a completed reproduction whose base still matches. The current plan is the default and must belong to this checkout. The task holds the driver check as its spec. It has no automatic answer and starts no worker.

## Trust and limits

Use Python 3, Git, jq, an installed Chromium-family browser and the project's normal prerequisites. Issue mode also needs an authenticated GitHub CLI. Only the captain reads the issue title and body with a GitHub API GET. The report limit is 64 KiB. Recognized links and attachment references are listed and never opened.

Drafting uses the normal keycard, exclusions, secret scan, cloud and spend checks. Repro grants no permissions or spending consent. A refusal returns “could not check” with the reason. The worker never decides the verdict.

**Trust the product and its history before running.** [Drive](drive.md) runs product code separately from the selection worker, with fresh homes and loopback services. The product itself has no OS sandbox. A reported ancestor can select a historical version of that code.

The resource gate precedes a 15-second admission wait. The admitted run has 480 seconds plus cleanup, including a 15-second issue read, any drafting time and up to 115 seconds per driver attempt. At most ten attempts run, two each for base and reported version plus six history probes. [Run states](../../../../../docs/STATE-MACHINES.md#reproduce-a-bug-report)
