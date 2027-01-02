"""Offline lead and worker checks. No provider, network, paid account or user home."""
import contextlib
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(LIB))
import team
import team_guard
import team_mail as mail


class Leads(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.jd = self.home / "jobs" / "lead1"
        self.jd.mkdir(parents=True)
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.home), OSRC_HOME=str(self.home),
                        OSRC_JOBS=str(self.jd.parent), LIB=str(LIB), OSRC_TEAM_JOB=self.jd.name)
        (self.jd / "status").write_text("running")
        self.create()

    def create(self, paid=False):
        route = ("or", "example", "ccor", "edit", "5", "0", "1") if paid else (
            "cc", "example", "ccnative", "edit", "0", "0", "0")
        with patch.dict(os.environ, {"OSRC_EXCLUDE_MODELS": "never,skip"}):
            team.create(self.jd, "1", "2", "60", "", "owner", *route)

    def read(self):
        return json.loads((self.jd / "team.json").read_bytes())

    def shell(self, body, *args):
        return subprocess.run(["bash", "-c", '. "$LIB/team.sh"; _OSRC_FACTORY_DIR="$LIB/.."; '
                               'die(){ echo "$*" >&2; exit 2; }; ' + body, "_", *args],
                              capture_output=True, text=True, env=self.env, timeout=60)

    def test_worker_cannot_elevate_with_environment_or_flags(self):
        self.env.update(OUTSOURCERER_DEPTH="0", OUTSOURCERER_MAX_DEPTH="999", _team_limit="12")
        self.assertNotEqual(self.shell("_team_command worker fake task").returncode, 0)
        self.assertNotEqual(self.shell("_team_command worker fake --spend-ok task").returncode, 0)
        self.assertFalse(self.read()["workers"])
        with patch.object(team, "caller", return_value="worker1"):
            with self.assertRaisesRegex(ValueError, "only the lead"):
                team.reserve(self.jd, self.read(), "nested", "task")
        with patch.object(team, "ancestors", return_value=[20, 11, 10]), \
                patch.object(team, "active", return_value=True), patch.object(team, "alive", return_value=True):
            record = dict(lead=[12, "start"], broker=[10, "start"],
                          workers={"worker1": dict(guard=[11, "start"], state="running")})
            self.assertEqual(team.caller(self.jd, record), "worker1")

    def test_dispatch_boundary_is_independent_of_depth(self):
        root = self.home / "delegates"
        root.mkdir()
        (root / "11").write_text('[11,"start"]')
        parents = {os.getpid(): 11, 11: 1}
        with patch.object(team, "process_table", return_value=(parents, {11: "start"})), \
                patch.object(team.guard, "identity", return_value="start"):
            with self.assertRaisesRegex(ValueError, "cannot launch"):
                team.boundary(self.home, "check")
        with patch.object(team, "process_table", return_value=(parents, {11: "different"})), \
                patch.object(team.guard, "identity", return_value="different"):
            team.boundary(self.home, "check")

    @unittest.skipIf(os.name == "nt", "Unix process table")
    def test_boundary_explains_ps_failure(self):
        for failure, reason in ((PermissionError(), "sandbox blocks ps"),
                                (subprocess.TimeoutExpired("ps", 10), "10 seconds")):
            with patch.object(subprocess, "check_output", side_effect=failure) as ps:
                with self.assertRaisesRegex(ValueError, reason):
                    team.process_table()
                self.assertEqual(ps.call_args.kwargs["timeout"], 10)

    @unittest.skipIf(os.name == "nt", "Unix process table")
    def test_ordinary_jobs_launch_without_ps_and_team_members_do_not(self):
        root = self.home / "delegates"
        root.mkdir()
        (root / "99999999").write_text('[99999999,"gone"]')
        bare = self.home / "bin"
        bare.mkdir()
        for tool in ("bash", "python3", "rm"):
            (bare / tool).symlink_to(shutil.which(tool))
        self.env["PATH"] = str(bare)
        body = "_team_boundary run task && _team_enter && _team_leave"
        self.assertNotEqual(self.shell(body).returncode, 0)
        del self.env["OSRC_TEAM_JOB"]
        result = self.shell(body)
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipIf(os.name == "nt", "Unix process table")
    def test_subshell_leaves_exact_registration_and_prunes_dead(self):
        root = self.home / "delegates"
        root.mkdir()
        (root / "99999999").write_text('[99999999,"gone"]')
        result = self.shell('''(
  _team_enter
  [ "$_team_registered" != "$$" ] && [ -f "$OSRC_HOME/delegates/$_team_registered" ] || exit 9
  ( _team_boundary run task ) && exit 10
  _team_leave
)''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("cannot launch", result.stderr)
        self.assertFalse(list(root.iterdir()))

    def test_read_commands_do_not_need_ps(self):
        (self.home / "delegates").mkdir()
        result = self.shell('''_team_record(){ return 1; }
for cmd in "task" "task show x" "task ready" "task --provider cc list" "plan show p" \
  "flow list" "flow show f" "loop status" "session read" "session state" "session approve-policy" \
  "lane inbox" "team inbox" "machine jobs" "machine ls" "room ls" "fanout collect x" \
  "cloud where brief" "cloud list" "cloud consent status" "bg --help" "task --help"; do
  _team_boundary $cmd
done
for cmd in "session start" "task start x" "plan run p" "bg edit" "room listen" "machine worker"; do
  ( _team_boundary $cmd ) && exit 9
done
exit 0''')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_race_lease_and_total(self):
        def attempt(name):
            try:
                with team.locked(self.jd) as state:
                    team.reserve(self.jd, state, name, "task")
                return True
            except ValueError:
                return False
        with patch.object(team, "caller", return_value="lead"):
            with ThreadPoolExecutor(2) as pool:
                self.assertEqual(sum(pool.map(attempt, ["left", "right"])), 1)
            with team.locked(self.jd) as state:
                row = next(iter(state["workers"].values()))
                row["until"] = 0
            self.assertTrue(attempt("retry"))
            self.assertEqual(self.read()["used"], 0)
            with team.locked(self.jd) as state:
                state["used"] = 2
                state["workers"]["retry"]["until"] = 0
            self.assertFalse(attempt("excess"))

    def test_pinned_command_and_untrusted_assignment(self):
        record = self.read()
        task = "--spend-ok --provider cc yolo $(false)"
        with patch.object(team, "caller", return_value="lead"):
            team.reserve(self.jd, record, "check", task)
        argv = ["engine", "--osrc-pinned-route", "ccnative", "example", "edit", "-m",
                "example", "--perm", "safe", "original"]
        with patch.object(subprocess, "Popen") as spawn:
            team_guard.launch(argv, self.jd, record, "check")
        sent = spawn.call_args.args[0]
        self.assertEqual(sent[-len(argv):-1], argv[:-1])
        self.assertIn(task, sent[-1])
        env = spawn.call_args.kwargs["env"]
        self.assertEqual(env["OSRC_EXCLUDE_MODELS"], "never,skip")
        self.assertNotIn("OSRC_JOB_TOKEN", env)
        self.assertEqual(env["OUTSOURCERER_MAX_DEPTH"], "1")

    def test_lane_checks_match_headless_tools(self):
        body = '''have(){ return 0; }
osrc_lane_billing(){ echo subscription; }
_lane_read_trusted(){ return 1; }
_bg_on=; _team_limit=1; _team_old=; _OSRC_PIN_LANE="$1"; _OSRC_PIN_DISP="$2"
OSRC_ALLOWED_TOOLS="$4"
_team_validate "$3" task'''
        for lane, disp, verb, tools, allowed in (
                ("cc", "ccnative", "run", "", False), ("cc", "ccnative", "run", "Read Bash", True),
                ("cc", "ccnative", "edit", "Read Write", False), ("cc", "ccnative", "edit", "", True),
                ("cc", "ccnative", "research", "", False), ("or", "ccor", "research", "", False),
                ("cx", "cxnative", "run", "", False), ("or", "codexor", "run", "", False),
                ("gm", "gmnative", "edit", "", False)):
            result = self.shell(body, lane, disp, verb, tools)
            self.assertEqual(result.returncode == 0, allowed, (lane, verb, tools, result.stderr))
            if not allowed:
                self.assertIn("use", result.stderr)

    @unittest.skipIf(os.name == "nt", "Unix sandbox paths")
    def test_codex_refuses_shared_roots_and_aliases(self):
        alias = self.home / "alias"
        alias.symlink_to(self.jd, target_is_directory=True)
        with patch.dict(os.environ, {"TMPDIR": str(self.jd)}):
            for path in (Path.cwd() / "state", Path("/tmp/state"), self.jd, alias):
                with self.assertRaisesRegex(ValueError, "outside the checkout"):
                    mail.check_home(path)
        with patch.dict(os.environ, {"OSRC_TEAM_REQUEST": str(alias)}):
            with self.assertRaisesRegex(ValueError, "does not accept"):
                team.main("list", str(self.jd.parent), self.jd.name)

    def boxes(self):
        with team.locked(self.jd) as state:
            state["route"] = ["cx", "example", "cxnative", "edit"]
            state.update(nonce="a"*32, broker=[os.getpid(), "start"], lead=[11, "start"],
                         deadline=time.time() + 60)
            state["workers"]["scan"] = dict(nonce="b"*32, guard=[22, "start"], model="example",
                                             state="running")
        return state, mail.prepare(self.jd, state, "lead"), mail.prepare(self.jd, state, "scan")

    @unittest.skipIf(os.name == "nt", "Unix sandbox paths")
    def test_folder_selects_role_and_broker_owns_questions(self):
        state, lead, worker = self.boxes()
        self.assertNotEqual(lead, worker)
        boxes = mail.Mailboxes()

        def send(path, *data):
            key = os.urandom(16).hex()
            (path / key).write_text(json.dumps(data))
            reply = self.jd / "replies" / path.name / key
            for _ in range(12):
                boxes.poll(self.jd, state, ["lead", "scan"],
                           lambda who, op, *args: team.member(self.jd, op, *args, source=who))
                if reply.exists():
                    return json.loads(reply.read_bytes())
            self.fail("no reply")

        with patch.object(team, "alive", return_value=True), patch.object(team, "report") as report, \
                patch.dict(os.environ, {"OSRC_TEAM_REQUEST": str(lead), "OSRC_TEAM_ROLE": "lead"}):
            self.assertFalse(send(worker, "worker", "nested", "task")[0])
            self.assertFalse(send(worker, "reply", "scan", "approved")[0])
            self.assertFalse(send(worker, "report", "--ask", "question")[0])
            self.assertFalse(send(lead, "report", "--ask", "question", "--board", "x")[0])
            report.assert_not_called()
            self.assertTrue(send(worker, "ask", "work", "Postgres payload?")[0])
            self.assertIn("Postgres payload?", send(lead, "inbox")[1])
            self.assertTrue(send(lead, "reply", "scan", "yes")[0])
            self.assertIn("yes", send(worker, "inbox")[1])
            self.assertTrue(send(worker, "ask", "work", "Can I delete the old folder?")[0])
            self.assertIn("irreversible", report.call_args.args[2])
            self.assertTrue(send(lead, "report", "--ask", "question")[0])
            report.assert_called_with(self.jd, "owner", team.question("lead", "lead1", "work", "question"))
            self.assertEqual(self.read()["used"], 0)

    @unittest.skipIf(os.name == "nt", "Unix file types")
    def test_hostile_requests_are_bounded_and_cannot_run(self):
        state, lead, _ = self.boxes()
        outside = self.jd / "outside"
        outside.write_text('["worker","wrong","task"]')
        (lead / ("a"*32)).symlink_to(outside)
        os.mkfifo(lead / ("b"*32))
        (lead / ("c"*32)).write_bytes(b" " * mail.LIMIT + outside.read_bytes())
        for i, raw in enumerate((b'{"role":"lead"}', b'["worker","a","task","lead"]',
                                 b'["finish"]', b'["list",null]', b'["worker","a",{}]',
                                 b'["reply","a","\\ud800"]', b'[' * 2000, b'\xff')):
            (lead / f"{i:032x}").write_bytes(raw)
        boxes = mail.Mailboxes()
        replies = self.jd / "replies" / lead.name
        for _ in range(10):
            before = len(list(replies.iterdir()))
            boxes.poll(self.jd, state, ["lead"], lambda *_: self.fail("executed invalid request"))
            self.assertLessEqual(len(list(replies.iterdir())) - before, mail.PER_POLL)
        self.assertEqual(len(list(replies.iterdir())), len(list(lead.iterdir())))
        self.assertFalse(any(json.loads(p.read_bytes())[0] for p in replies.iterdir()))
        self.assertEqual(outside.read_text(), '["worker","wrong","task"]')

    @unittest.skipIf(os.name == "nt", "Unix sandbox paths")
    def test_one_action_per_round_and_never_twice(self):
        state, lead, _ = self.boxes()
        for i in range(3):
            (lead / f"{i:032x}").write_text('["list"]')
        done = []
        boxes = mail.Mailboxes()
        boxes.poll(self.jd, state, ["lead"], lambda *a: done.append(a))
        self.assertEqual(len(done), 1)
        with patch.object(Path, "write_text", side_effect=OSError("disk full")):
            for _ in range(12):
                boxes.poll(self.jd, state, ["lead"], lambda *a: done.append(a))
        self.assertEqual(len(done), 3)

    def test_timeout_and_codex_add_dir(self):
        _, lead, _ = self.boxes()
        with patch.object(mail, "WAIT", 0), self.assertRaisesRegex(ValueError, "no team reply"):
            mail.send(self.jd, lead, ["list"])
        self.assertFalse(list(lead.iterdir()))
        self.env["OSRC_TEAM_REQUEST"] = str(lead)
        result = self.shell('''_team_record(){ echo "$OSRC_TEAM_REQUEST"; }
_job_child=1; sflag=(--sandbox workspace-write)
_team_codex_dir && printf '%s\\n' "${sflag[@]}"''')
        self.assertEqual(result.stdout.splitlines(), ["--sandbox", "workspace-write", "--add-dir", str(lead)])

    @unittest.skipUnless(os.name == "posix" and shutil.which("codex"), "needs codex sandbox on Unix")
    def test_real_codex_sandbox_worker_can_only_submit_to_own_folder(self):
        # Keep state outside the sandbox's implicit /tmp, TMPDIR and checkout grants.
        try:
            tmp = tempfile.TemporaryDirectory(dir=Path.home())
        except OSError as exc:
            self.skipTest(f"no private directory outside the checkout for sandbox state: {exc}")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        work = root / "checkout"
        work.mkdir()
        self.jd = root / "state/jobs/lead1"
        self.jd.mkdir(parents=True)
        (self.jd / "status").write_text("running")
        self.create()
        state, lead, worker = self.boxes()
        replies = self.jd / "replies" / worker.name
        env = dict(self.env, OSRC_HOME=str(root / "state"), OSRC_JOBS=str(self.jd.parent),
                   TMPDIR=str(self.home), CODEX_HOME=str(self.home / "codex"),
                   OSRC_TEAM_REQUEST=str(worker), OSRC_TEAM_ROLE="lead")
        Path(env["CODEX_HOME"]).mkdir()
        if Path("/tmp").resolve() in root.parents:
            self.skipTest("home is under /tmp, which Codex can already write")
        # Legacy sandbox_workspace_write.writable_roots is exec --add-dir's config equivalent.
        base = ["codex", "sandbox", "-c", 'sandbox_mode="workspace-write"', "-c",
                "sandbox_workspace_write.writable_roots=" + json.dumps([str(worker)]), "--"]
        probe = subprocess.run(base + ["/bin/sh", "-c", 'echo ready; touch "$1/ok"', "_", str(worker)],
                               cwd=work, env=env, capture_output=True, text=True, timeout=60)
        if probe.returncode and "ready" not in probe.stdout:
            self.skipTest("codex sandbox unavailable on this host: " + probe.stderr[-400:])
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertTrue((worker / "ok").is_file())
        script = '''for path in "$1" "$2" "$3"; do
  if touch "$path/forbidden" 2>/dev/null; then exit 8; fi
done
exec "$4" team ask work "Postgres payload?"'''
        proc = subprocess.Popen(base + ["/bin/sh", "-c", script, "_", str(lead), str(replies),
                                        str(self.jd), str(LIB.parent / "outsourcerer.sh")], cwd=work, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        boxes = mail.Mailboxes()
        try:
            until = time.monotonic() + 30
            with patch.object(team, "alive", return_value=True):
                while proc.poll() is None and time.monotonic() < until:
                    boxes.poll(self.jd, state, ["lead", "scan"],
                               lambda who, op, *args: team.member(self.jd, op, *args, source=who))
                    time.sleep(.05)
            _, err = proc.communicate(timeout=30)
            self.assertEqual(proc.returncode, 0, err)
            self.assertEqual(self.read()["workers"]["scan"]["question"], "Postgres payload?")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()

    def test_worker_heartbeat_does_not_run_ps(self):
        state = self.read()
        state.update(deadline=time.time() + 60, broker=[os.getppid(), "start"])
        state["workers"]["scan"] = dict(guard=[11, "start"], nonce="n", state="running")
        team.save(self.jd / "team.json", state)
        with patch.object(team_guard, "own_group", return_value=[]), \
                patch.object(team_guard, "claim", return_value=[11, "start"]), \
                patch.object(team_guard, "active", return_value=True) as active, \
                patch.object(team_guard, "launch") as child, patch.object(team_guard, "drain"), \
                patch.object(team.guard, "identity", side_effect=AssertionError("ps in polling loop")):
            child.return_value.wait.side_effect = [subprocess.TimeoutExpired("engine", 1), 0]
            self.assertEqual(team_guard.work(self.jd, "scan", "n", ["engine"]), 0)
            active.assert_called_once()
            child.return_value.wait.assert_called_with(timeout=1)

    def test_paid_lane_refuses_without_approval_or_meter(self):
        for approved, cap in (("0", "5"), ("1", "0")):
            with self.assertRaises(ValueError):
                team.create(self.jd, "1", "2", "60", "", "", "or", "model", "ccor",
                            "run", cap, "0", approved)
        result = self.shell('have(){ return 0; }; _bg_on=""; _OSRC_PIN_LANE=or; '
                            '_OSRC_PIN_DISP=ccor; _team_consent=1; _OSRC_PIN_AUTH=1; OSRC_CASH_CAP=2; '
                            '_osrc_cashcap_live_meter(){ return 1; }; _team_validate edit task')
        self.assertEqual(result.returncode, 2)

    def test_hub_uses_pinned_owner_and_literal_arguments(self):
        args = team.question("lead", "lead1", "work", "Keep $(false) in the fixture?")
        with patch.dict(os.environ, {"OSRC_TEAM_JOB": "wrong", "OSRC_TEAM_REQUEST": "wrong"}), \
                patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            team.report(self.jd, "owner", args)
        self.assertEqual(run.call_args.args[0][-len(args):], args)
        env = run.call_args.kwargs["env"]
        self.assertEqual(env["CLAUDE_CODE_SESSION_ID"], "owner")
        self.assertNotIn("OSRC_TEAM_JOB", env)
        self.assertNotIn("OSRC_TEAM_REQUEST", env)

    def test_cash_sums_lead_and_workers_and_never_decreases(self):
        self.create(True)
        worker = self.jd / "workers" / "check"
        worker.mkdir(parents=True)
        (worker / "cashcap.json").write_text("{}")
        result = self.shell('''_osrc_cashcap_one(){ case "$1" in */check) echo 2.50 ;; *) echo 3 ;; esac; }
_team_cash "$OSRC_JOBS/lead1" _osrc_cashcap_one''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(float(result.stdout), 5.5)
        team.main("meter", str(self.jd.parent), self.jd.name, "1")
        self.assertEqual(float(self.read()["spent"]), 5.5)
        with patch.object(team, "caller", return_value="lead"):
            with self.assertRaisesRegex(ValueError, "cash cap"):
                team.reserve(self.jd, self.read(), "again", "task")

    def test_paid_answer_uses_the_existing_meter(self):
        self.create(True)
        result = self.shell('''have(){ return 0; }
_osrc_cashcap_get(){ if [ "$2" = .applied ]; then echo true; else echo false; fi; }
_osrc_cashcap_live_meter(){ return 0; }
_osrc_cashcap_spent(){ echo 3.50; }
_bg_on=; _OSRC_PIN_LANE=or; _OSRC_PIN_DISP=ccor; _OSRC_PIN_AUTH=1
_team_consent=1; OSRC_CASH_CAP=5; _team_old=lead1
_team_validate edit "Use CSV" && echo "$OSRC_CASHCAP_RESUME_FROM $OSRC_CASHCAP_CARRY"''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "lead1 3.50")

    @unittest.skipIf(os.name == "nt", "Unix process group")
    def test_killed_guard_holds_slot_until_group_is_empty(self):
        with subprocess.Popen(["sleep", "10"], preexec_fn=os.setpgrp) as leader:
            pair = team.stamp(leader.pid)
            with subprocess.Popen(["sleep", "10"], preexec_fn=lambda: os.setpgid(0, leader.pid)) as child:
                try:
                    leader.kill()
                    leader.wait(timeout=2)
                    state = self.read()
                    row = dict(state="running", guard=pair)
                    state["workers"]["scan"] = row
                    team.reconcile(state)
                    self.assertEqual(row["state"], "running")
                    with self.assertRaisesRegex(ValueError, "team full"):
                        team.reserve(self.jd, state, "new", "task", who="lead")
                finally:
                    child.terminate()
            team.reconcile(state)
            self.assertEqual(row["state"], "stopped")

    def test_park_longer_than_limit_and_resume_once(self):
        self.create(True)
        self.assertIsNone(self.read()["deadline"])
        with team.locked(self.jd) as record:
            record.update(used=1, spent="4", deadline=150)
        (self.jd / "status").write_text("blocked")
        with patch.object(time, "time", return_value=110):
            team.main("finish", str(self.jd.parent), self.jd.name)
        with patch.object(time, "time", return_value=600):
            team.main("show", str(self.jd.parent), self.jd.name)
        self.assertEqual(self.read()["state"], "parked")
        self.assertIn("$4/$5", team.summary(self.read()))
        new = self.jd.parent / "next"
        new.mkdir()
        args = ("", "", "", "lead1", "owner", "or", "example", "ccor", "edit", "8")
        with self.assertRaisesRegex(ValueError, "previous spend"):
            team.create(new, *args, "0", "1")
        team.create(new, *args, "4", "1")
        resumed = json.loads((new / "team.json").read_bytes())
        self.assertEqual((resumed["used"], resumed["remaining"], resumed["deadline"], resumed["spent"]),
                         (1, 40, None, "4"))
        with self.assertRaisesRegex(ValueError, "already resumed"):
            team.create(new, *args, "4", "1")

    def test_questions_and_risk(self):
        record = self.read()
        record["workers"]["scan"] = {}
        with patch.object(team, "caller", return_value="scan"):
            team.message(self.jd, record, "ask", "Which fixture?")
            with self.assertRaises(ValueError):
                team.message(self.jd, record, "reply", "scan", "self")
        with patch.object(team, "caller", return_value="lead"):
            with self.assertRaisesRegex(ValueError, "team inbox"):
                team.message(self.jd, record, "reply", "scan", "unseen")
            team.message(self.jd, record, "inbox")
            team.message(self.jd, record, "reply", "scan", "small")
        self.assertEqual(record["workers"]["scan"]["answer"], "small")
        team.message(self.jd, record, "ask", "Which fixture?", who="scan")
        team.message(self.jd, record, "inbox", who="scan")
        with self.assertRaisesRegex(ValueError, "team inbox"):
            team.message(self.jd, record, "reply", "scan", "small", who="lead")
        self.assertNotIn("answer", record["workers"]["scan"])
        for role, kind, risk in (("lead", "work", "--ask"), ("scan", "money", "paid"),
                                 ("scan", "delete", "irreversible"), ("scan", "access", "irreversible"),
                                 ("scan", "publish", "publish")):
            flags = team.question(role, "lead1", kind, "question")
            self.assertEqual(flags[:2], ["--ask", "question"])
            self.assertIn(risk, flags)
        self.assertIsNone(team.question("scan", "lead1", "work", "Store the payload in postgres?"))
        for text, risk in (("Can I delete the old folder?", "irreversible"), ("Deleting it?", "irreversible"),
                           ("Paying $1?", "paid"), ("Already published?", "publish")):
            self.assertIn(risk, team.question("scan", "lead1", "work", text))

    def test_stale_nonce_or_owner_cannot_signal(self):
        record = self.read()
        record.update(broker=[os.getppid(), "old"], lead=[999, "old"])
        record["workers"]["a"] = dict(state="reserved", until=time.time() + 60, nonce="original")
        with patch.object(team.guard, "stop_group") as signal_group, \
                patch.object(team.guard, "identity", return_value="new"):
            with self.assertRaises(ValueError):
                team.claim(self.jd, record, "a", "original")
            with patch.object(team, "active", return_value=True), self.assertRaises(ValueError):
                team.claim(self.jd, record, "a", "different")
            signal_group.assert_not_called()

    def test_stop_requires_the_recorded_group_leader(self):
        with team.locked(self.jd) as state:
            state.update(broker=[555, "stale"], nonce="request")
        with patch.object(team.guard, "identity", return_value="different"), \
                patch.object(team.guard, "survivors", return_value=True), \
                patch.object(team.guard, "stop_group") as signal_group:
            with self.assertRaises(ValueError):
                team.request_stop(self.jd, "555")
            signal_group.assert_not_called()
            self.assertNotIn("stop", self.read())

    def test_missing_guard_with_survivor_keeps_slot_and_reports(self):
        with team.locked(self.jd) as state:
            state.update(broker=[555, "gone"], nonce="request")
            state["workers"]["scan"] = dict(state="running", guard=[444, "gone"], model="example")
        with patch.object(team, "alive", return_value=False), \
                patch.object(team.guard, "survivors", return_value=True), \
                patch.object(time, "monotonic", side_effect=[0, 6]):
            team.main("show", str(self.jd.parent), self.jd.name)
            team.main("finish", str(self.jd.parent), self.jd.name)
            self.assertEqual(self.read()["workers"]["scan"]["state"], "running")
            with self.assertRaisesRegex(ValueError, "worker scan"):
                team.request_stop(self.jd, "555")

    @unittest.skipIf(os.name == "nt", "Unix process-group fixture")
    def test_watchdog_uses_lead_exit_and_parks_on_need_input(self):
        for marker, expected, rc in (("DONE", "done", 0), ("NEED_INPUT", "blocked", 3)):
            jd = self.jd.parent / marker
            jd.mkdir()
            route = ("cc", "example", "ccnative", "edit", "0", "0", "0")
            team.create(jd, "1", "2", "60", "", "owner", *route)
            fake = jd / "engine"
            fake.write_text("""#!/bin/bash
[[ "$*" == *"OSRC::NEED_INPUT"* ]] || exit 9
sleep 15 &
echo "OSRC::$MARKER#abcd report"
exit 0
""")
            fake.chmod(0o700)
            self.env.update(OSRC_MARK="abcd", MARKER=marker, OSRC_JOB_VERB="edit", OSRC_JOB_LANE="cc",
                            OSRC_POLL="1", OSRC_SOURCED="1")
            result = self.shell('''. "$LIB/../outsourcerer.sh"
_OSRC_PIN_MODEL=example
_OSRC_PIN_DISP=ccnative
_osrc_slots_wait(){ :; }
_osrc_slots_release(){ :; }
_osrc_cashcap_arm(){ :; }
_supervise "$1" 30 60 90 -- "$1/engine" task''', str(jd))
            self.assertEqual(result.returncode, rc, result.stderr)
            self.assertEqual((jd / "exit").read_text().strip(), "0")
            self.assertEqual((jd / "status").read_text().strip(), expected)
            if marker == "NEED_INPUT":
                new = self.jd.parent / "answered"
                new.mkdir()
                team.create(new, "", "", "", marker, "owner", *route)
                resumed = json.loads((new / "team.json").read_bytes())
                self.assertEqual(resumed["state"], "active")
                self.assertGreater(resumed["remaining"], 0)

    def test_status_and_mission_control(self):
        with team.locked(self.jd) as record:
            record["workers"]["notes"] = dict(state="finished", model="example", exit=0, nonce="private")
        result = self.shell('''_status_line(){ echo "$1"; }
_team_status_line lead1
. "$LIB/hub.sh"
have(){ return 0; }
_osrc_hub_job_state(){ echo running; }
_osrc_hub_done_state(){ :; }
_osrc_hub_paused(){ return 1; }
_osrc_hub_lane_job lead1''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notes  example  finished", result.stdout)
        self.assertNotIn("$0/$0", result.stdout)
        js = (LIB / "hub-assets/hub-work.js").read_text()
        self.assertIn("Number(t.cap) > 0", js)
        self.assertIn('"team":', result.stdout)
        self.assertIn('"name":"notes"', result.stdout)
        self.assertNotIn("private", result.stdout)

    @unittest.skipIf(os.name == "nt", "Unix process-group fixture")
    def test_running_worker_stops_on_cancel_timeout_park_or_lead_death(self):
        for event in ("cancel-requested", "timeout", "WRAPUP_NOW", "death"):
            with self.subTest(event=event):
                jd = self.jd.parent / event
                jd.mkdir()
                (jd / "status").write_text("running")
                team.create(jd, "1", "2", "30", "", "", "cc", "example", "ccnative", "edit", "0", "0", "0")
                fake = jd / "engine"
                fake.write_text('''#!/bin/bash
set -e
if [[ "$*" == *"You are worker"* ]]; then
  echo "$$" > "$JD/worker.pid"
else
  python3 -I "$LIB/team.py" worker "$OSRC_HOME/jobs" "$OSRC_TEAM_JOB" scan task
  while [ ! -f "$JD/exit-now" ]; do sleep .05; done
  exit 1
fi
exec sleep 15
''')
                fake.chmod(0o700)
                proc = subprocess.Popen([sys.executable, "-I", str(LIB / "team_guard.py"), "serve",
                                         str(jd), str(fake), "task"], start_new_session=True,
                                        env=dict(self.env, JD=str(jd)))
                try:
                    until = time.monotonic() + 30
                    while not (jd / "worker.pid").exists() and time.monotonic() < until:
                        time.sleep(.05)
                    pid = int((jd / "worker.pid").read_text())
                    self.assertTrue(team.guard.identity(pid))
                    if event == "timeout":
                        (jd / "status").write_text(event)
                    else:
                        (jd / ("exit-now" if event == "death" else event)).touch()
                    until = time.monotonic() + 30
                    while team.guard.identity(pid) and time.monotonic() < until:
                        time.sleep(.05)
                    self.assertIsNone(team.guard.identity(pid))
                finally:
                    (jd / "exit-now").touch()
                    with contextlib.suppress(ProcessLookupError):
                        proc.terminate()
                    proc.wait(timeout=30)


if __name__ == "__main__":
    unittest.main()
