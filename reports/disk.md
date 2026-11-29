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

## Round 2

Input: the Mac run of a3ac196 (macOS /bin/bash 3.2.57, 8 cores, 5 parallel copies of
`tests/test_disk_policy.sh` under `nice -n 10`, host load about 9 to 25). Four copies hung after
`PASS: guarded foreground lane paused`. The fifth finished with 6 failures. This host is Linux
(bash 5.2, 4 cores), so the Mac-only steps below are reasoned from the code and from Linux runs under
CPU starvation, not observed on macOS.

### What the round 1 test really ran: two tickers

Every foreground launcher in the test calls the real launch gate. `_osrc_disk_gate` calls
`_osrc_disk_monitor_ensure` before it reads free space (lib/cleanup.sh), so each launcher started a
detached monitor. The suite exports `OSRC_DISK_POLICY_POLL=1`, so that monitor ticked every second,
reading the same `$FREEF`. Meanwhile the test ran its own `_osrc_disk_monitor_tick` calls and forged
a pause record. The product never has two tickers: `monitor.lock` keeps one monitor per
`OSRC_HOME`, and nothing else calls `_osrc_disk_monitor_tick`. A tick reads free space first and acts
on that reading seconds later. On a loaded Mac, where a niced process gets a few percent of a core, a
tick can stall for seconds between the read and the action. So the monitor's tick routinely acted on
a reading the test had already changed. On idle Linux the same tick takes about 0.1s, so the window
is almost never hit (Round 1 measured 50/50 clean copies here).

### The 6 failures of copy 5, one by one

1. `fg child stranded`. The test set 3G, its own tick paused the lane, then it set 8G and its tick
   resumed it. A monitor tick had read 3G before the switch. It was starved past the test's resume.
   It then found no record (the test had just retired it), took a new snapshot, and SIGSTOPped the
   lane again. The test checked immediately and saw `T`. The monitor's next tick would have resumed
   it, but the check had already run.
2. `guarded foreground lane not paused`. The lane's work was a fixed 6s timer
   (`while [ $i -lt 6 ]; do sleep 1`). The test then started a fresh shell that sources the 18k-line
   script (about 0.2s CPU here, seconds under the Mac's load) before it ticks. The work finished
   first. Reproduced on Linux: 5 copies, nice 10, 6 busy loops on 4 cores, 3 rounds, 15 of 15 copies.
   In every copy the launcher had already exited when the tick ran (`kill -0 $LP` failed).
3. `guard outside the snapshot killed a paused lane: rc=124`. The forged-record check set 5G
   ("between the floors, the monitor does nothing"), wrote `paused/fg-<root>` and then sent
   `kill -STOP` to the work. The gate's monitor had read 20G just before the `setfree 5242880` and
   was starved. It then reached `free >= resume` with the stale 20G, found the forged record, and
   ran `_osrc_disk_resume_all`. That SIGCONTed the not-yet-stopped work and deleted the record.
   The test's `kill -STOP` landed after that, so the work stayed stopped with no record. With nothing
   to read, the guard counted the whole 16s as active time, passed its 12s cap and killed the lane:
   rc=124. The guard's product logic is right whenever the record exists. A second ticker working
   from a stale reading deleted it.
4. `monitor did not pause: SN`, `job still frozen after heartbeat`, `stale lock kept: ` (empty).
   These three share one cause: a new monitor did not reach its first tick within the 8s budget
   (`wait_for ... 40`). A monitor `exec`s a fresh bash and parses a snapshot of every function
   before it can take the lock. Measured here: the snapshot is 2,192,818 bytes, 0.12s to parse on
   idle Linux bash 5. Bash 3.2 at nice 10 on a host at load 9 to 25 runs at a few percent of a core,
   so the parse alone can take several seconds. Then come the lock claim and a full tick (df, ps, a
   find under `OSRC_HOME`). An empty `stale lock kept:` means the owner file did not exist yet: no
   monitor had claimed the lock within 8s. It does not mean another copy held it.
   - Shared state audit, done as asked:
     - Every path the disk policy writes is under `$OSRC_HOME` (each copy's own `mktemp -d`).
     - `_fg_guard` names its files in `$TMPDIR` as `osrc.fg.<launcher $$>.<RANDOM>`. They are per
       launcher, and the macOS `/var/folders` to `/private/var/folders` symlink is already resolved
       by `lib_scratch.sh`.
     - The stale owner pid `999999` is above the macOS pid limit (99999), so `kill -0` can never
       match it.
     - No pid files or locks live outside `OSRC_HOME`.
     - One real leak: the tmux socket. `TMUX_TMPDIR` was exported only when the tmux block started,
       and `cleanup_all` ran `tmux kill-server` whenever `TMUX_TMPDIR` was set. A copy run from an
       orchestrator that itself exports `TMUX_TMPDIR`, and that exits before the tmux block, would
       therefore kill the orchestrator's tmux server. The suite now exports its private
       `TMUX_TMPDIR` and unsets `TMUX` on its first lines.

### The hang (4 copies, `wait "$LP"` after the guarded pause)

`wait "$LP"` ends only when the launcher returns. The launcher's last steps are `wait $prod`,
`kill $gd; wait $gd` and `wait $tp`. If any process of the lane (work, its `sleep`, the guard, the
guard's `sleep`, `tee`) stays SIGSTOPped with no pause record left naming it, no tick ever continues
it, and the launcher waits forever. A TERM sent to a stopped process never lands. The product has a
real way to reach that state:

- **Stop/resume race (product bug, all platforms).** A pause writes its record, then SIGSTOPs each
  process in turn. A resume (`disk resume`, `cancel`, a second ticker) that runs during that loop
  SIGCONTs the processes it finds stopped and deletes the record. The pause loop then stops the rest.
  Those processes stay stopped, and no record names them. Through the `disk resume` hold path the
  pause even "undoes" itself afterwards: `_osrc_disk_held && _osrc_disk_resume_rec "$rec"`. By then
  the record is gone, so nothing happens. In the test the second ticker (the gate's monitor) is a
  resumer. Under the Mac's starvation, a stop loop that takes seconds (an identity `ps` per process)
  overlapping a stale-reading resume is exactly the interleaving the load produces.
- **Launcher blocked on its own watchdog (product).** When a pause snapshot caught the guard and the
  work ended anyway, `_fg_guard` sent TERM to its stopped watchdog and `wait`ed. The launcher then
  sat there until disk recovery, or forever if the record was lost.

The new deterministic suite reproduces both on Linux by forcing the interleaving through a `kill`
wrapper. On base: two of three processes left stopped with no record; one lane process stranded
through `disk resume`; the launcher still blocked after 30s. A macOS-only mechanism that this host
cannot exercise is not ruled out (bash 3.2 `wait`, XNU stop/continue of a child whose parent is
stopped). For that reason every wait in the suite is now bounded and prints the stuck tree with
each process state, so a recurrence on the Mac names the process instead of hanging.

### Fixes

Product (`lib/disk_policy.sh`, `outsourcerer.sh`):

- `_osrc_disk_resume_rec` claims the record first: an atomic rename to
  `.resuming.<record>.<me>`, which no record glob lists. Only then does it bank and SIGCONT. Two
  resumes can no longer both bank or both continue. A failed bank renames the claim to
  `disk-paused.unbanked.<me>.<epoch>`, which keeps the same span semantics as before. A failed
  required SIGCONT puts the record back (a job's `since` restarts now) and returns 1, as before.
- `_osrc_disk_stop_rec` re-reads its record after the last SIGSTOP. If the record changed (a resume
  claimed it), it SIGCONTs every process it stopped and returns 1. `pause_job` and `pause_reg` then
  report "nothing paused". The two ordering rules close the race: claim before the first CONT, check
  after the last STOP. Either every STOP precedes the claim (the resume continues them), or the
  check sees the claim (the pauser continues them).
- `_fg_guard`: `kill -CONT "$gd"` before `kill "$gd"`, on the same line (size ratchet). The
  watchdog writes nothing, so continuing it to end it is safe.

Test (`tests/test_disk_policy.sh`), no check loosened:

- Each foreground launcher stubs `_osrc_disk_monitor_ensure`. There is one ticker, as in the product.
- Ticks run in one pre-sourced shell (`tk`), and the pause lands as soon as the work starts.
- The lanes' work ends on a handshake (`fg-finish`), never on a 6s timer.
- A new check, `guarded lane still paused past its 10s cap`, proves the pause really spanned the cap.
- A new check, `work stopped under a pause record that does not name the guard`, proves the
  forged-record case really stopped the work.
- `bwait` and `bfile` replace every bare `wait`. On timeout they FAIL, print the tree (pid, ppid,
  pgid, stat, command) and every pause record, then CONT and kill the tree.
- Monitor budgets are 60s.
- The tmux socket is private from line 1.

New `tests/test_disk_stop_race.sh` (deterministic, interleavings forced, every wait bounded):

| check | base a3ac196 | fixed |
|---|---|---|
| resume between two SIGSTOPs leaves nothing stopped | FAIL (2 stranded) | PASS |
| the sweep reports the pause as not applied | FAIL | PASS |
| record claimed before the first SIGCONT | FAIL | PASS |
| claimed resume continues every process | PASS | PASS |
| no record or claim left behind | PASS | PASS |
| `disk resume` mid-pause leaves no lane process stopped | FAIL (1 stranded) | PASS |
| bank through the claim, once | PASS | PASS |
| a second resume banks nothing twice | PASS | PASS |
| launcher returns rc 0 with a stopped watchdog | FAIL (blocked >30s, bounded) | PASS |

Base: 4 passed, 6 failed (the bounded wait adds one FAIL line). Fixed: 9/9.

### Round 2 run counts (Linux, bash 5.2, 4 cores)

| run | result |
|---|---|
| round 1 test, fg block only, 5 copies, nice 10, 6 busy loops, 3 rounds | 15/15 copies `guarded foreground lane not paused` (work ended before the tick) |
| new `test_disk_stop_race`, base a3ac196 product | 4 passed, 6 failed (see table) |
| new `test_disk_stop_race`, fixed | 9/9 |
| `test_disk_policy` solo, fixed | 102/102 |
| `test_disk_policy`, 5 parallel copies, nice 10, 6 busy loops on 4 cores (load 13), round 1 | no hang; 5/5 copies 101/102: `bg job status running` (20s budget; the job finished later) |
| same, after the bg budget went to 60s | 5/5 copies 102/102, no hang |
| test_disk_gate_failsafe / r3 / rv_disk / monitor_proc / r2 / gate_env / settings_lint / hermetic_disk_home | 54/54, 10/10, 32/32, 5/5, 22/22, 32/32, 3/3, clean |
| scripts/check_file_size.py --base a3ac196 | pass |

Not run: macOS and bash 3.2 (not available here), and the full conformance suite (left to CI).
What the orchestrator's Mac rerun should show:

- Every foreground and monitor check passes.
- If a lane is ever left stopped again, no copy hangs: the bounded wait prints a `FAIL ... still
  running after Ns` line, followed by `tree:` lines with each process state and `record ...:` lines.
  A `T` there with no record naming it is the stranded process.

## Round 3

### Resume claims are recoverable

Mechanism: `_osrc_disk_resume_rec` claims a record by renaming it to a dot file before it banks and
SIGCONTs. Nothing read that file again, so a resumer that died between the rename and its last SIGCONT
(a `disk resume`/`cancel`/`cleanup <id>` interrupted, SIGKILL, or the monitor's TERM trap firing
mid-resume, whose EXIT handler then listed no record) left the processes SIGSTOPped with no record.

Change (new `lib/disk_claims.sh`, 73 lines; `disk_policy.sh` stays at 984, `outsourcerer.sh` unchanged):

- The claim name is `.resuming.<record>.<pid>.<ck>`: pid is the real resuming process (BASHPID, or
  `$(exec sh -c 'echo "$PPID"')` on bash 3.2, so a subshell resumer is named, not its parent), ck a
  cksum of its start identity (0 when unreadable).
- `_osrc_disk_claim_live`: the claimer is alive and has the same start identity (a reused pid counts
  as gone). A claim this process made, seen outside the resume that made it (the monitor's or any
  shell's EXIT trap after an exit mid-resume), counts as gone.
- `_osrc_disk_claim_adopt` renames a gone claim back to the record name (hard link, never over an
  existing record) and logs it. `_osrc_disk_records` adopts first, so the tick, `disk resume`, the
  record sweep and the monitor exit handler all see the record again and continue its processes.
  `_osrc_disk_resume_rec` (the cancel/cleanup path), `_osrc_disk_target_paused` and
  `_osrc_disk_paused_live` adopt the claim on their own record.
- The claim is still removed only after the SIGCONT loop and pane restore.
- Pause guard: `_osrc_disk_pause_job` / `_osrc_disk_pause_reg` treat a live claim on their record as
  "being resumed" (`_osrc_disk_rec_taken`), so a pause no longer re-records processes a running
  resume is continuing.
- The gate's lib-load check also requires `_osrc_disk_rec_taken` (the last function of the new lib).

Not covered: the unbanked path (bank write fails on a full disk, the claim becomes
`disk-paused.unbanked.<me>.<epoch>`) still has no recovery if the resumer then dies before SIGCONT.

### Disk refusals carry one fixed marker

Mechanism: `_task_disk_unclaim` recognised a disk refusal by the phrase "refusing new lane launches",
which the SAFE-items and "nothing Outsourcerer-created is pending cleanup" refusals lack, so a launch
refused after a passing precheck marked the task failed with an attempt used. The suite hid it by
stubbing `_task_bg_launch` with a hand-written message.

Change: every refusal in `_osrc_disk_gate` (all 8) goes through `_osrc_disk_refuse`, which prints the
fixed line `[outsourcerer] disk-gate-refused: the disk policy refused this launch` before the
message and exits 1. `_task_disk_unclaim` matches the marker through `_osrc_disk_refused_in`
(lib/cleanup.sh), never the wording. The message stays the last line, so `tail -1` readers (precheck
reason, plan-run probe) are unchanged.

### Tests

`tests/test_disk_stop_race.sh`: pause a job with the real `_osrc_disk_pause_job`, kill the resumer
after the claim and before its first SIGCONT, then recover through `disk resume`, the monitor exit
handler (as the monitor, `_OSRC_DISK_ME` set), the same exit trap in a non-monitor shell, and a monitor
tick. Each checks the process is continued and no claim or record is left. Plus: a live claimer's
claim is not adopted and blocks a re-pause; a claim naming a live pid with another start identity is
adopted.

`tests/test_disk_gate_env.sh`: the fabricated-message test is replaced. Free space is 50G at the
precheck and drops right after it; the launch then runs the real `_osrc_disk_gate job` through the
`_task_bg_launch` seam. One run per refusal shape (nothing pending, SAFE items, ASK items, scan
failed, critical floor, unreadable df, lib missing), each checking the shape's own wording in
launch.log, the marker, task `todo` with attempts 0, and the retry line.

| run (macOS, /bin/bash 3.2.57) | result |
|---|---|
| `test_disk_stop_race`, 2cb6d02 product + new tests | 10 passed, 10 failed: all 4 recovery paths leave the job `T` with `.resuming.disk-paused.<pid>` behind (`disk resume` prints "resumed 0"), and the live-claim guard re-pauses |
| `test_disk_stop_race`, fixed | 20/20 |
| `test_disk_gate_env`, 2cb6d02 product + new tests | 36 passed, 9 failed: nothing-pending and SAFE-items end `failed attempts=1`; all 7 shapes lack the marker |
| `test_disk_gate_env`, fixed | 38/38 |
| test_disk_policy / gate_failsafe / monitor_proc / declare_f_roundtrip / no_subst_ppid / disk_r2 / disk_r3 / cleanup_manifest | 102/102, 54/54, 5/5, 4/4, 4/4, 22/22, 10/10, 85/85 |
| test_no_pipe_grep_q / test_hermetic_disk_home | pass / pass (0 unhermetic homes) |
| test_no_gnu_timeout | not present in this tree |
| `scripts/check_file_size.py --base origin/main` | OK |

Follow-up (orchestrator): the full-disk branch is now recoverable too. When the bank write fails, the
claim is hard-linked as `disk-paused.unbanked.*` instead of renamed, so a resumer that dies after it
still leaves an adoptable `.resuming.*` claim; adoption drops the linked unbanked span (the restored
record carries that time again). test_disk_stop_race: 23/23; on the previous libs 21 passed, 2 failed
(job left stopped).

Round 4 fixes (orchestrator, from reviews/0.18.1-r4.md):
- D3: the bank is now three lines (total, since of the pause it covers, banked-up-to). A pause
  adopted after its resumer died past the bank write adds only the time since that write.
  Readers take line 1. New test: a 1000 s pause banks 1001 s (2001 s on 9b3ba91).
- Time zone (pre-existing, from the same review): `ps -o lstart` follows TZ, so a resume run under
  another TZ read every recorded process as a different one and retired the record with the job
  still stopped. `_osrc_disk_same` now also checks the identity in the system zone and in UTC;
  claim checksums are taken in UTC. New test: resume under TZ=UTC0 continues the job (stopped on
  9b3ba91).
- An unbanked link is not counted while its claim is still in place.
test_disk_stop_race 25/25, test_rv_disk 32/32, disk_policy 102/102, failsafe 54/54, r2 22/22,
r3 10/10, gate_env 38/38, monitor_proc 5/5, declare_f_roundtrip 4/4.

Round 4b fixes (orchestrator, from reviews/0.18.1-r4.md Round 4b):
- T1: disk records, registrations and the monitor lock now store identities in UTC
  (`_osrc_disk_ident`, new lib/disk_bank.sh); `_osrc_disk_same` tries UTC first, then the caller's
  and the system zone for records written before. Test: paused under TZ=JST-9 with the launcher in
  the same zone, resumed in the system zone: continued (left stopped on 9ddedfa).
- N9: the job's pid_start written by a launcher in another zone is matched in the caller's, system
  and UTC zones (`_osrc_disk_file_match`), so such a job can be paused.
- N7: an unbanked span whose since is the already-banked pause counts only from banked-to. Test:
  1000 s pause banked once, adopted, then the bank write fails: 1000 s (2001 s on 9ddedfa).
- N8: the bank write's stderr redirect now precedes the file redirect.
- `_osrc_disk_same` and `_osrc_disk_paused_secs` moved to lib/disk_bank.sh (disk_policy.sh 997 -> 966);
  the gate's loaded-libs probe includes it.
test_disk_stop_race 27/27, disk_policy 102/102, rv_disk 32/32, failsafe 54/54, r2 22/22, r3 10/10,
gate_env 38/38, monitor_proc 5/5, declare_f_roundtrip 4/4, cleanup_manifest 85/85.
