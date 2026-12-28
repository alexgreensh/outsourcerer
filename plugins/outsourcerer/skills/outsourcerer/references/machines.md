# Run one background job on another computer you own

Start the worker in Terminal on the other Mac, then send it a committed checkout and a brief from this one. Review the returned branch here before integrating it.

## On the other Mac

Use the same Outsourcerer version, installed at `~/.outsourcerer/bin/outsourcerer.sh`, with Git, jq and Python 3. Sign in to the provider and Git host there. The worker must be able to clone the origin without a prompt. For cloud providers, review and grant cloud consent there first. The sender cannot authorize spending or sign in for the worker.

Run `outsourcerer machine worker` from the logged-in desktop and leave it running. It checks every 3 seconds. Ctrl-C stops taking new jobs. A desktop scheduler can instead run `outsourcerer machine worker --once` regularly. An SSH session cannot start the worker. Only enable Remote Login for accounts you trust to run jobs and read results.

## On this computer

Verify the SSH host key independently and configure noninteractive SSH access first. No keys or agent are forwarded. The commands below use an SSH alias called `my-mac`.

```sh
outsourcerer machine add desk my-mac
outsourcerer machine ls
outsourcerer machine doctor desk
outsourcerer bg --on desk edit -m luna "Fix the parser and commit the fix"
outsourcerer bg --on auto run -m luna "Review the parser"
```

**Use a clean checkout.** Commit or stash changes, including untracked files. The base commit must already be available from origin. Use a credential-free HTTPS URL, `git@host:path` or an SSH URL. Ignored files stay here. Each job starts at the repo root in a fresh clone. Pass a single quoted brief under 64 KB. Supported verbs are `run` and `edit`. File attachments, custom permission flags, cash caps and extra worktrees are refused.

**Auto** chooses the responding registered computer with the most free job slots and a recent worker check-in (within 45 seconds). The normal background queue handles simultaneous offers. Doctor labels setup gaps as **fixable** or **needs-you**. It checks connectivity and capacity. Actual repo and provider access are checked when the job runs.

**Limits** apply before sending. Route, excludes, plan caps, spending and cloud consent are checked here. Both sides independently check the pinned route and the worker uses its own credentials. For Claude, use the same account names on both computers. Only the account name travels. Use one sending computer for jobs sharing a daily allowance. Each offer, even one with a lost reply, counts once against its local daily cap. Independent senders do not synchronize ledgers.

## Follow the id printed by bg

```sh
outsourcerer machine jobs
outsourcerer status --json "$id"
outsourcerer wait "$id" --for 600
outsourcerer result "$id"
git diff HEAD..."machine/$id"
```

`machine jobs` lists the last saved states. Targeted status, wait and result refresh them. A successful reply imports the committed difference as `machine/<id>` after checking the head and base. No push, checkout or merge runs here. An existing branch at another commit is never overwritten. Uncommitted edits on the worker block completion. A branch confirms delivery only. Run your normal checks.

**Unknown means the job may still be running.** Retry status with the same id. A dropped connection, SSH exit 255 or failed bundle transfer cannot prove failure. SSH has a 6-second connection timeout and a 30-second deadline per request. A worker that never claims an offer or never links a background job during setup fails after 5 minutes on the next check.

`outsourcerer cancel "$id"` records the request here and retries at the next check until the host confirms. For an unconfirmed offer, `outsourcerer machine withdraw "$id"` reserves the id against late delivery. Only a confirmed refusal or cancellation frees the work to run elsewhere. `outsourcerer machine rm desk` removes the registration. Existing jobs keep their original SSH target.
