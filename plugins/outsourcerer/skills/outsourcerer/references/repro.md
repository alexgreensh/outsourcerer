# Check a bug before starting a fix

Run from the captain's checkout of a trusted project with a committed [product map](drive.md). The command reads a local report or a GitHub issue and prints one JSON verdict. It never posts, edits the product, or starts a repair.

```sh
outsourcerer repro --file bug.txt
outsourcerer repro --issue 'OWNER/REPO#123' --base main
```

Name the exact affected text or control and its symptom together. Add a job ID from `outsourcerer drive --list` when multiple jobs use that label. Include the reported version on its own line if known. For example, a report for the bundled map could read

```text
Job: phone
Send answer is off screen.
Version: v1.2.0
```

The optional version is a local tag or a 7 to 64 digit hexadecimal commit ID in the selected base's history. The example tag must exist locally to compare versions. Nothing is fetched. The default base is the committed `HEAD`. Uncommitted edits stay out of the check.

## Read the evidence

The run ID appears on stderr at startup. Find the record under `$OSRC_HOME/repro/ID/result.json`, with the selected steps in `check.json` and screenshots in separate attempt folders. Keep this private. Links, attachment names and page excerpts can contain sensitive data.

**Reproduced** means the selected step failed for the reported reason on the pinned base. Two clean runs are required. One failure and one pass reads “sometimes, 1 of 2”. Run `outsourcerer drive JOB` on the recorded revision to see the full mapped journey. Repro ends at the selected step or runs just the selected final expectation after the mapped actions.

**Already fixed** requires two base passes and two matching failures on the reported version. For up to 64 first-parent changes, a binary search reports a failing parent and passing commit. This assumes one switch from broken to working. A containing local version tag such as `v1.2.3` through the base is release evidence. Missing tags leave publication unconfirmed.

**Cannot reproduce** means every applicable attempt passed. Inspect the selected check, commits, browser versions and system in the record. Without a version the comparison covers the base alone.

**Needs information** saves up to three questions locally. The selector handles mapped missing or still visible text, covered, disabled or off-screen controls, overflow and console errors. It needs a unique match. It cannot write a new test for an unmapped behavior.

**Could not check** covers setup, admission, worker or browser trouble, missing maps, unrelated failures, a changing base, cancellation and timeout. This exits 2. Completed verdicts exit 0. A partly written run without a verdict proves nothing.

## Resume or create a held task

```sh
outsourcerer repro --resume ID
outsourcerer repro --hold ID --plan PLAN
```

Cancel with Ctrl-C. Resume rereads the source and resolves the base again, even after a crash. Use `--base SHA` to pin a retry. Every run has its own directory. A forced stop may leave scratch files in the old directory. A second run can wait for admission and never borrows the first run's results.

Only request a task for a completed reproduction whose base still matches. The current plan is the default and must belong to this checkout. The task holds the driver check as its spec. It has no automatic answer and starts no worker.

## Trust and limits

Use Python 3, Git, jq, an installed Chromium-family browser and the project's normal prerequisites. Issue mode also needs an authenticated GitHub CLI. Only the captain reads the issue title and body with a GitHub API GET. The report limit is 64 KiB. Recognized links and attachment references are listed and never opened.

The local worker runs a fixed jq filter over marked data on stdin in a disposable checkout. It has a clean home, an empty keycard, and no model or network. It requires macOS sandbox-exec or Linux Bubblewrap at `/usr/bin/bwrap`. Missing or refused isolation stops the check. The worker can return only candidate indices. The captain verifies the symptom independently and uses only the base map's launcher and steps.

**Trust the product and its history before running.** [Drive](drive.md) runs product code separately from the selection worker, with fresh homes and loopback services. The product itself has no OS sandbox. A reported ancestor can select a historical version of that code.

The resource gate precedes a 15-second admission wait. The admitted run has 480 seconds plus cleanup, including a 15-second issue read, an 8-second worker limit and up to 115 seconds per driver attempt. At most ten attempts run, two each for base and reported version plus six history probes. Model spend is zero. [Run states](../../../../../docs/STATE-MACHINES.md#reproduce-a-bug-report)
