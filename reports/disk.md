# 0.18.1 cloud lane: disk (diskrace, then diskgate)

Base: main at 9a95053. Host: Linux cloud container, 4 cores, bash 5.2.21.
bash 3.2.57 was NOT built: ftp.gnu.org and the GNU mirrors (ftpmirror.gnu.org, mirrors.kernel.org)
return 403 through this environment's network policy, so nothing was downloaded and no SHA-256
could be checked. Every run below is bash 5.2.

## diskrace: test_disk_policy fails under parallel load

### Reproduction (base, Linux)

5 parallel copies of `tests/test_disk_policy.sh` under `nice -n 10`, plus 4 busy loops: 5 of 5
copies failed in round 1. The two Mac failures reproduced in every copy:

- `fg child not paused: SN` / `fg child not paused:` (5/5)
- `fg guard killed a paused lane: rc=` (5/5, rc empty)

plus `no fg registration` (3/5) and `watchdog killed a paused job on resume: wedged no-init ...`
(5/5), the same class of failure under heavier load than the Mac saw.

### Mechanism

Mainly timing assumptions in the test, plus one narrow real window in the product.

1. `fg child not paused: SN` (test). The first foreground launcher ran
   `route_delegate; sleep 300 & ...; sleep 3`, and the test then started a fresh shell to run the
   monitor tick. That shell sources the 18k-line script before it ticks. Under load, sourcing takes
   more than 3s, so the launcher had already exited when the tick ran. Its `sleep 300` child was
   reparented to init, so it was no longer in the registered lane's tree, and nothing paused it
   (`SN` = sleeping and niced, never stopped). An empty stat (`fg child not paused:`) came from the
   same race one step earlier: the launcher did not register within the test's 4s wait
   (`no fg registration`).
2. `fg guard killed a paused lane: rc=` (empty rc; test). The test waited `sleep 2` after starting
   the second launcher, then set free space to 3G. Under load the launcher had not yet reached its
   own launch gate, so the gate saw 3G free (under the 10G launch floor) and refused. `die` exited
   the launcher before it wrote `fg-rc`, hence the empty rc. The product behaved correctly: it
   refused a launch below the floor.
3. Product window in `_fg_guard` (outsourcerer.sh). The guard only skipped paused time when it saw
   a wall-clock gap over 10s, meaning it was frozen itself. A pause sweep snapshots the lane's
   process tree with one `ps` and never stops the launcher (the registered root). If the snapshot
   lands after the guard has forked the work subshell but before it forks the watchdog subshell,
   the work gets SIGSTOPped while the watchdog keeps running. The watchdog then counts the whole
   pause as active time and hard-kills a paused lane (rc=124). The window is small, but it is real.
4. `watchdog killed a paused job ... no-init` (test). The job's no-init deadline is 6s of active
   time. The test paused the job from a fresh shell that first had to source the script, so under
   heavy load more than 6s of active time passed before the SIGSTOP landed. The watchdog fired
   correctly.

### What changed

- `outsourcerer.sh` `_fg_guard`: the watchdog also skips any interval in which this launcher's
  pause record (`disk-policy/paused/fg-$$`, where `$$` is the pid the launch gate registered)
  exists. A pause whose snapshot missed the guard no longer counts against the hard or teardown cap.
  The file stays the same length (size ratchet).
- `tests/test_disk_policy.sh`: no fixed sleeps around the foreground lane:
  - the first launcher waits for a `release` file instead of `sleep 3`;
  - the pause starts only after the guarded work wrote `fg-started`, so the gate has already passed;
  - registration and child waits allow 30s;
  - the supervised-job pauser sources the script first, then waits for the job and pauses it at once.
  - New check `guarded foreground lane paused`.
  - New check `guard missed by the pause snapshot still skips the paused time`: this deterministic
    product check SIGSTOPs only the work subshell (not the guard), writes the pause record, holds
    16s against a 12s cap, then resumes.
  - `FG_DELAY=<s>` adds launcher start-up delay to simulate a slow host.
- `tests/test_disk_r2.sh`: one expectation hard-coded `N.0G`. On a 252G host the default floor is
  12.5G, so this check failed on base too. It now uses the product's formatter.

### Before / after (deterministic)

| run | result |
|---|---|
| base product + base test, launcher delayed 4s (simulated slow host) | 95/98: `no fg registration`, `fg child not paused`, `fg guard killed a paused lane: rc=` |
| base product + new test | 99/100: `guard outside the snapshot killed a paused lane: rc=124` |
| fixed product + new test, `FG_DELAY=4` | 100/100 |

### Parallel proof (fixed tree, commit 405bf7a)

5 parallel copies, `nice -n 10`, plus 1 busy loop, 10 rounds back to back: see the table at the
end.

## diskgate: the override path

Default floors are unchanged (launch max(10G, 5%), pause max(4G, 2%), critical 0.5% within 1-4G).

1. **Env reaches every launch.** `_osrc_disk_conf` read only `$OSRC_HOME/disk-policy/settings`.
   `OSRC_DISK_MIN_GB` and `OSRC_DISK_PAUSE_GB` from the environment now beat the file.
   - `plan run` → `_task_dispatch` → `cmd_bg` → the bg job's own gate all run in or inherit that
     environment, so the value reaches every launch the command makes.
   - The critical floor and `OSRC_DISK_POLICY_OFF` stay file-only, and an env launch floor never
     pulls the critical floor down.
   - The detached monitor serves every lane, so it runs with `_OSRC_DISK_NOENV=1` and uses the file
     only.
   - A launch admitted only because of an env floor below the file/default floor is logged to
     `override.log` as `env-floor`.
2. **A refusal leaves the task ready.** `task start` (`_task_dispatch`) now calls the gate in a new
   `check` mode before it claims the task. `check` refuses and offers the one-use code exactly like
   a launch, but takes nothing, registers nothing and starts no monitor. On a refusal:
   - the task stays `todo` with no attempt used;
   - the refusal goes at once to the task's `launch.log`, a `disk-refused` event and stderr;
   - stderr ends with the exact retry line,
     `OSRC_DISK_OK=<code> outsourcerer task start <tid> --plan <plan>`. Under the critical floor no
     code is offered and the line says to free space first.

   The check reads the code without claiming it, so the launch it lets through claims it as before
   (single-use, bound to that one process). If the gate inside the launch refuses after a passing
   check (space dropped meanwhile), the claim is undone the same way instead of failing the task.
   Any other launch failure still fails the task. Per lane this is 2 commands instead of 3. The
   factory's empty `launch.log` / "worker never launched" case cannot come from a disk refusal any
   more: the refusal is written before any claim exists.
3. **The floor and its source are named.** Every gate refusal now reads, for example:
   - `(< 10.0G launch floor, default: 5% of the volume, at least 10G, ...)`
   - `(< 12.0G launch floor, OSRC_DISK_MIN_GB=12 from the environment)`
   - `(< 20.0G launch floor, OSRC_DISK_MIN_GB=20 in .../settings)`
4. **`disk status` shows both sources.** It prints `launch floor from:` and `pause floor from:`.
   An env value also names the file value it overrides.
5. **Docs.** `references/jobs-and-safety.md` (Disk pressure policy) and `references/hub.md`.

Trade-off, recorded: the previous design deliberately ignored the environment so that an agent
prefixing `OSRC_DISK_MIN_GB=0` after a refusal could not open the launch floor. The brief asks for
the env to be honoured. That is now possible for the launch and pause floors only: the critical
floor still cannot be moved from the env, and every env-floor admit below the normal floor is
audited.

New suite `tests/test_disk_gate_env.sh`: 32 checks. On base it fails 25 of 32 (env ignored, the task
marked `failed 1`, no retry line, no floor source, plan run ignores env). After the change: 32/32.

## Run counts

| run | result |
|---|---|
| base, 5 parallel + 4 busy loops, 1 round | 5/5 copies failed |
| fixed (405bf7a), 5 parallel, nice -n 10, + 1 busy loop, 10 rounds back to back | 10/10 rounds clean, 50/50 copies at 100/100 |
| fixed final HEAD, test_disk_policy solo | 100/100 |
| test_disk_gate_env (new) | 32/32 (base: 7/32) |
| test_disk_gate_failsafe | 54/54 |
| test_disk_r2 | 22/22 (base: 21/22, host-volume dependent) |
| test_disk_r3 | 10/10 |
| test_rv_disk | 32/32 |
| test_disk_settings_lint | 3/3 |
| test_disk_monitor_proc | 5/5 |
| test_hermetic_disk_home | 0 unhermetic homes |
| test_factory_tasks | 175/175 |
| test_factory_flow (includes the edited L5 env checks) | 217/217 |

Not run: the full conformance suite (left to CI), and bash 3.2 (download blocked, see top).
