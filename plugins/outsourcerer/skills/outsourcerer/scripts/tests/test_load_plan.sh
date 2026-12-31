#!/usr/bin/env bash
# Offline. Stub room readings, keep real competing shells and the admission mutex.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
export HOME=/nonexistent
export SCRIPT_ROOT="$here/.." OSRC_HEAVY_POLL=.06 OSRC_HEAVY_PROJECT=fixture
unset CARGO_BUILD_JOBS RUST_TEST_THREADS VITEST_MAX_WORKERS PYTEST_ADDOPTS
unset PYTEST_XDIST_AUTO_NUM_WORKERS OSRC_CONFORMANCE_JOBS
unset OSRC_MAC_LOAD_MAX_PC   # readings are stubbed here, so the shipped limit applies
exec python3 -I - <<'PY'
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

root = Path(os.environ["SCRIPT_ROOT"]).resolve()
lib = root / "lib"
spec = importlib.util.spec_from_file_location("planner", lib / "load_plan.py")
p = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = p
spec.loader.exec_module(p)
shell = r"""
set -uo pipefail
_OSRC_FACTORY_DIR=$SCRIPT_ROOT
for part in atomic-claim devin-lock admit job_slots load-plan; do
    . "$SCRIPT_ROOT/lib/$part.sh" || exit 1
done
_mkdir_private() { (umask 077; mkdir -p "$1"); }
_osrc_admit_capacity() { max_cpu=${CPUS:-8}; max_mb=${TOTAL_MB:-32768}; }
osrc_mac_load() { echo "load_per_core=${LOAD:-0} available_mb=$RAM idle_cores=$IDLE"; }
cmd_heavy "$@"
"""


class Planner(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.home = self.base / "state"
        self.d = self.home / "heavy-admission"
        self.env = dict(os.environ, HOME=str(self.base), OSRC_HOME=str(self.home),
                        RAM="32768", IDLE="8", PATH=str(self.base) + os.pathsep + os.environ["PATH"])
        self.jobs = []
        self.addCleanup(self.cleanup_jobs)

    def cleanup_jobs(self):
        for job in self.jobs:
            if job.poll() is None:
                job.terminate()
            try:
                job.wait(timeout=2)
            except sp.TimeoutExpired:
                job.kill()
                job.wait()
            job.stderr.close()

    def cli(self, *args, data="", rc=0, **env):
        result = sp.run(["bash", "-c", shell, "_", *args], input=data, text=True,
                        capture_output=True, env=dict(self.env, **env), timeout=30)
        self.assertEqual(result.returncode, rc, result.stderr)
        return result.stdout.strip()

    def preview(self, *argv, **env):
        return self.cli("where", "--", *argv, **env)

    def start(self, label, project="normal", **env):
        cmd = 'echo $$ > "$HOME/$1"; while [ ! -f "$HOME/$1.end" ]; do sleep .04; done'
        job = sp.Popen(["bash", "-c", shell, "_", "run", "--cores", "6", "--mem", "2",
                        "--", "bash", "-c", cmd, "_", label], stdin=sp.DEVNULL, stderr=sp.PIPE,
                       env=dict(self.env, OSRC_HEAVY_SESSION=label, OSRC_HEAVY_PROJECT=project, **env))
        self.jobs.append(job)
        return job

    def until(self, check):
        end = time.monotonic() + 30
        while not check():
            if time.monotonic() > end:
                self.fail("timed out, tickets " + str([f.read_text() for f in self.d.glob("*.*") if f.is_file()]))
            time.sleep(.04)

    def done(self, label, job):
        (self.base / (label + ".end")).touch()
        self.assertEqual(job.wait(timeout=30), 0)

    def test_preview_writes_nothing(self):
        self.assertIn("2 cores (default)", self.preview("touch", str(self.base / "bad")))
        self.assertFalse((self.base / "bad").exists())
        self.assertFalse(self.home.exists())
        # Exercise the real top-level dispatch, including preflight and heartbeat.
        result = sp.run(["bash", str(root / "outsourcerer.sh"), "heavy", "where", "--", "true"],
                        env=dict(self.env, OSRC_SOURCED="0"), capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.home.exists())
        self.d.mkdir(parents=True)
        (self.d / "quiet").write_text("1 expired\n")
        (self.d / "waiting.000000000001").write_text("999999999\n\n1 1 old\n")
        before = {f: f.read_bytes() for f in self.d.iterdir()}
        self.assertIn(": run", self.preview("true"))
        self.assertEqual(before, {f: f.read_bytes() for f in self.d.iterdir()})

    # Before placement, doctor has no load counters and auto takes the most slots.
    def test_room_and_ranking(self):
        holder = p.Ticket(123, 2, 3, "private", "hidden", 98, 0, 1)
        sample = "idle_cores=8 available_mb=32768 disk_kb=500 floor_kb=10 memory_pressure=0"
        with patch.dict(os.environ, OSRC_HEAVY_RESERVE_CORES="2", OSRC_HEAVY_RESERVE_GB="8"):
            load = p.snapshot([holder], [], 8, 32768, sample, 100, "", "0")
        self.assertTrue(all(type(x) is int for x in load.values()))
        self.assertEqual((load["promised_cores"], load["usable_cores"], load["usable_mb"]), (2, 4, 21504))
        load.update(lane_mb=768, pending=0)
        desk = dict(room=1, gaps=[], load=load)
        peers = dict(old=dict(room=99, gaps=[]), desk=desk, asleep=None)
        for field, value in (("memory_pressure", 1), ("busy", 1), ("quiet_s", 60), ("disk_kb", 9),
                             ("queue", 1), ("usable_mb", 4095), ("usable_cores", 3), ("pending", 1),
                             ("idle_cores", True), ("exclusive", 1), ("available_mb", "unsafe")):
            peers["busy"] = dict(desk, room=100, load={**load, field: value})
            pick, name, reasons = p.rank(False, peers, 4, 4096, "", "codex")
            self.assertEqual((pick, name), ("on", "desk"), field)
            self.assertNotIn("unsafe", str(reasons))
            self.assertFalse(p.fit(peers["busy"], 4, 4096)[1], field)
        self.assertEqual(p.rank(True, peers, 4, 4096, "", "codex")[0], "here")
        self.assertEqual(p.rank(False, peers, 4, 4096, "dirty", "codex")[0], "wait")
        self.assertEqual(p.rank(False, peers, 5, 4096, "", "codex")[0], "cloud")
        self.assertEqual(p.rank(False, peers, 5, 4096, "", "")[0], "wait")

    # Original where prints just the local verdict. Original run never suggests a handoff.
    def test_where_and_first_wait(self):
        hosts = self.home / "machines/hosts"
        hosts.mkdir(parents=True)
        (hosts / "desk").touch()
        fixture = shell.replace('cmd_heavy "$@"', r'''
        for part in perm load-places heavy cloudrun where; do . "$SCRIPT_ROOT/lib/$part.sh"; done
        exec 3>&2
        _osrc_checkout_ready() { repo=https://example.invalid/a/b; sha=abc; 
          if [ "$FIX" = slow ]; then command sleep 2; echo checked >&3; fi; [ "$FIX" != dirty ]; }
        _secret_scan() { OSRC_SECRET_HIT_COUNT=0; }
        _cloudrun_consent_ok() { [ "$FIX" != denied ]; }
        _osrc_spend_libs_ok() { return 0; }
        _cloudrun_repo_match() { return 0; }
        _cloudrun_pick_vehicle() { echo codex; }
        osrc_lane_billing() { if [ "$FIX" = paid ]; then echo metered; else echo subscription; fi; }
        git() { case "$1" in symbolic-ref) echo main ;; rev-list) echo 0 ;;
          rev-parse) if [ "$2" = --verify ]; then echo abc; fi ;; esac; }
        _machine_probes() { printf 'desk\t%s\n' "$DESK"; }
        osrc_mac_load() { echo "load_per_core=0 available_mb=$RAM idle_cores=$IDLE"; }
        _osrc_load_exec() { echo admitted >&2; }
        polls=0
        sleep() { [ "$FIX" = slow ] || wait; polls=$((polls+1)); if [ "$polls" = 2 ]; then IDLE=8; fi; }
        cmd_heavy "$@"
        ''')
        def call(mode, fix, desk="null", idle="0"):
            out = sp.run(["bash", "-c", fixture, "_", mode, "--cores", "4", "--", "touch", "never"],
                         cwd=self.base, env=dict(self.env, IDLE=idle, FIX=fix, DESK=desk),
                         capture_output=True, text=True, timeout=30)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertFalse((self.base / "never").exists())
            return out.stdout + out.stderr
        sample = "idle_cores=8 available_mb=32768 disk_kb=500 floor_kb=10 memory_pressure=0"
        load = p.snapshot([], [], 8, 32768, sample, 100, "", "")
        desk = json.dumps(dict(room=2, gaps=[], load=dict(load, lane_mb=768, pending=0)))
        self.assertIn("pick: here", call("where", "denied", desk, "8"))
        self.assertIn("pick: on desk", call("where", "denied", desk))
        self.assertIn("clean committed checkout", call("where", "dirty", desk))
        for fix in ("denied", "paid"):
            self.assertNotIn("cloud", call("where", fix))
        self.assertIn("pick: offer cloud", call("where", "ok"))
        self.assertFalse((self.home / "cloud").exists())
        out = call("run", "ok")
        self.assertEqual(out.count("cloud start heavy-"), 1, out)
        self.assertIn("--vehicle codex --sha abc", out)
        out = call("run", "denied", desk)
        self.assertEqual(out.count("bg --on desk run"), 1, out)
        # Looking for another place used to hold the command back, then suggest canceling a running one.
        out = call("run", "slow", desk)
        self.assertLess(out.index("admitted"), out.index("checked"), out)
        self.assertNotIn("bg --on", out)

    def test_last_50_and_peaks(self):
        self.d.mkdir(parents=True)
        path = self.d / "history.jsonl"
        path.write_bytes(b'garbage\n{"hash":42}\n\xff\n')
        self.assertIn("(default)", self.preview("make"))
        def size():
            return p.size(self.d, 16, 65536, "", "", ["make"])
        key = size()[3]
        def add(peak):
            p.record(self.d, "6 6 build " + key + " 0 default default", 1.1, 0, peak, 0)
        for _ in range(4):
            add((2, 1024))
        self.assertEqual(size()[:2], (6, 6))
        peak = p.tree_usage("8 1 50 2048\n9 8 300 1048576\n10 9 150 2097152\n11 7 900 9999999", 8)
        self.assertEqual(peak, (5, 3074))
        add(peak)
        self.assertEqual(size()[:2], (5, 4))
        self.assertIn("5 cores (learned), 4 GB (learned)", self.preview("make"))
        self.assertIn("3 cores (explicit), 4 GB (learned)",
                      self.cli("where", "--cores", "3", "--", "make"))
        self.assertIn("5 cores (learned), 2 GB (explicit)",
                      self.cli("where", "--mem", "2", "--", "make"))
        for _ in range(45):
            add((1, 512))
        self.assertEqual(size()[:2], (1, 1))
        for _ in range(6):
            add((4, 3000))
        self.assertEqual(size()[:2], (4, 3))
        self.assertEqual(len(p.history(path)), 50)

    def test_reserve_age_and_unknown(self):
        self.assertEqual(p.budget(4, 8192), (3, 6144))
        self.assertEqual(p.budget(16, 65536), (14, 57344))
        w = p.Ticket(1, 3, 3, "test", "project", 100, 0, 1)
        r = p.Ticket(2, 4, 6, "live", "project", 99, 0, 2)
        def decision(idle, mb, running=(r,)):
            return p.decide(w, running, 8, 32768, f"idle_cores={idle} available_mb={mb}", 100, "")
        self.assertIn("cores", decision(8, 32768)[2])
        self.assertIn("memory", decision(8, 12000)[2])
        r.stamp = 90
        self.assertEqual(decision(5, 11264)[0], "full")
        self.assertEqual(decision(4, 11264)[0], "waiting")
        self.assertEqual(decision(5, 11263)[0], "waiting")
        for idle, mem in (("?", 32768), (8, "?")):
            self.assertEqual(decision(idle, mem)[0], "waiting")
            self.assertEqual(decision(idle, mem, [])[0], "full")
        def explicit(**env):
            return self.cli("where", "--cores", "6", "--mem", "6", "--", "make", **env)
        self.assertIn("wait", explicit(IDLE="6"))
        self.assertIn(": run", explicit(IDLE="6", OSRC_HEAVY_RESERVE_CORES="0"))
        self.assertIn("wait", explicit(RAM="12000"))
        self.assertIn(": run", explicit(RAM="12000", OSRC_HEAVY_RESERVE_GB="0"))

    def test_budget_caps_history_and_kills_but_rejects_explicit_excess(self):
        self.d.mkdir(parents=True)
        args = ("cargo", "build", "-j18")
        key = p.size(self.d, 18, 32768, "", "", args)[3]
        spec = f"6 6 build {key} 0 default default"
        for _ in range(5):
            p.record(self.d, spec, 1, 0, (18, 30000), 0)
        self.assertIn("16 cores (learned), 24 GB (learned): run alone",
                      self.preview(*args, CPUS="18", IDLE="18"))
        with patch.object(p, "memory_pressure", return_value=True), contextlib.redirect_stderr(io.StringIO()):
            p.record(self.d, spec, 1, 137, (1, 40000), 0)
        self.assertIn("24 GB (memory-kill): run alone", self.preview(*args))
        for flag, value in (("--cores", "7"), ("--mem", "25")):
            self.cli("run", flag, value, "--", "true", rc=2)

    def test_head_uses_spare_machine_without_bypassing_gates(self):
        gate = ("bash", "conformance.sh")
        self.assertIn("3 cores (default), 5 GB (default): run with 1 worker alone",
                      self.preview(*gate, CPUS="3", TOTAL_MB="7168", RAM="4000"))
        self.assertIn("run with 1 worker alone", self.preview(*gate, TOTAL_MB="16384", RAM="8000"))
        self.assertIn("run alone", self.preview("jest", CPUS="18", IDLE="3"))
        self.assertIn("wait, memory", self.cli("where", "--mem", "4", "--", "jest", RAM="8000"))
        self.assertIn("wait, load/core", self.preview("jest", IDLE="0", LOAD="3"))
        self.cli("quiet", "30s")
        self.assertIn("wait, quiet", self.preview("jest", IDLE="0"))
        self.cli("resume")
        loop = p.Ticket(2, 0, 0, "loop", "project", 1, 0, 1)
        job = p.Ticket(3, 4, 4, "jest", "project", 1, 0, 2, "default", "default")
        self.assertEqual(p.decide(job, [loop], 8, 32768, "", 100, "")[2], "exclusive loop check")

    def test_solo_claim_keeps_heavy_jobs_out_after_startup(self):
        self.cli("quiet", "30s")
        cmd = 'echo ready > "$HOME/ready"; while [ ! -f "$HOME/solo.end" ]; do sleep .04; done'
        job = sp.Popen(["bash", "-c", shell, "_", "run", "--", "bash", "-c", cmd],
                       stderr=sp.PIPE, env=dict(self.env, IDLE="0"))
        self.jobs.append(job)
        self.until(lambda: list(self.d.glob("waiting.*")))
        self.cli("resume")
        self.until(lambda: (self.base / "ready").exists())
        ticket = p.read_ticket(self.d / f"running.{job.pid}")
        self.assertTrue(ticket.alone)
        other = p.Ticket(3, 1, 1, "next:build", "project", 1, 0, 2)
        self.assertEqual(p.decide(other, [ticket], 8, 32768, "idle_cores=8 available_mb=32768",
                                  ticket.stamp + p.FRESH + 1, "")[0], "waiting")
        self.done("solo", job)

    def test_light_slot_needs_measured_room_and_a_small_known_job(self):
        solo = p.Ticket(2, 6, 6, "big:build", "docs", 100, 0, 1, alone=True)
        light = p.Ticket(3, 1, 2, "next:other", "docs", 103, 0, 2)

        def check(expected="waiting", idle=3, mb=10240, when=106, pressure="", holders=(solo,)):
            sample = f"idle_cores={idle} available_mb={mb}"
            self.assertEqual(p.decide(light, holders, 8, 32768, sample, when, pressure)[0], expected)

        check("full")
        check(when=105)
        check(idle=2)
        check(mb=10239)
        check(idle="?")
        check(mb="?")
        check(pressure="swap")
        check(holders=(solo, light))
        check(holders=(p.Ticket(4, 0, 0, "loop", "docs", 98, 0, 3),))
        for kind in ("test", "gate", "build", "benchmark", "install"):
            with patch.object(light, "owner", "next:" + kind):
                check()
        for name, value in (("cores", 2), ("gb", 3), ("cpu_source", "default"),
                            ("mem_source", "memory-kill"), ("mem_source", "default")):
            with patch.object(light, name, value):
                check(idle=8, mb=32768)
        with patch.object(light, "cpu_source", "learned"), patch.object(light, "mem_source", "learned"):
            check("full")

    def test_solo_backfill_stops_at_age_limit_and_exit(self):
        self.d.mkdir(parents=True)
        holder = self.d / "running.42"
        holder.write_text("42\nbirth\n6 6 big:build\nwork 10 0\ndefault default alone\n")
        (self.d / "waiting.1").write_text("43\nbirth\n4 4 next:test\nwork 20 0\ndefault default waiting\n")
        (self.d / "waiting.2").write_text("44\nbirth\n1 1 small:other\nwork 21 0\nexplicit explicit waiting\n")

        def decision(action, pid=44, now=39, quiet=""):
            inputs = "".join(f.name + "\n" for f in self.d.iterdir())
            with patch("sys.stdin", io.StringIO(inputs)), patch.object(p.time, "time", return_value=now), \
                    patch.dict(os.environ, OSRC_HEAVY_MAX_WAIT_SECS="20"), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                rc = p.plan(self.d, action, pid, "later:other", "work", 8, 32768,
                            "idle_cores=8 available_mb=32768", now, "", quiet, "1 1 other - 0 explicit explicit")
                self.assertEqual(rc, 0)
                return out.getvalue()

        self.assertIn("held by big:build pid=42 for 29s", decision("run", 43))
        self.assertIn("for 19s: wait", decision("status"))
        self.assertIn("run alongside big:build pid=42 running for 29s", decision("where"))
        self.assertTrue(decision("run").startswith("full 000000000002 0"))
        self.assertIn("behind small:other", decision("where", 45))
        self.assertIn("quiet", decision("run", quiet="quiet"))
        self.assertIn("behind next:test", decision("run", now=40))
        holder.unlink()
        self.assertIn("behind next:test", decision("run"))
        self.assertTrue(decision("run", 43).startswith("full 000000000001 0"))

    def test_failed_tests_train_but_failed_builds_do_not(self):
        self.d.mkdir(parents=True)
        args = ["cargo", "test"]
        key = p.size(self.d, 8, 32768, "", "", args)[3]
        for _ in range(5):
            p.record(self.d, f"4 4 test {key} 1 default default", 8, 101, (3, 2800), 0)
        p.record(self.d, f"6 6 build {key} 0 default default", 1, 2, (8, 9000), 0)
        p.record(self.d, f"4 4 test {key} 1 default default", 1, 0, (1, 10), 2)
        rows = p.history(self.d / "history.jsonl")
        self.assertEqual([r["exit"] for r in rows], [101] * 5)
        self.assertEqual(p.size(self.d, 8, 32768, "", "", args)[:2], (3, 3))

    def test_worker_limits_and_privacy(self):
        cargo = self.base / "cargo"
        cargo.write_text('#!/bin/sh\necho "$CARGO_BUILD_JOBS $RUST_TEST_THREADS $*"\n')
        cargo.chmod(0o700)
        args = ("cargo", "test", "private-argument")
        self.assertIn("run with 2 workers", self.preview(*args, IDLE="4"))
        self.assertIn("run with 1 worker alone", self.preview(*args, IDLE="3"))
        self.assertIn("run alone", self.preview(*args, "-j3", IDLE="4"))
        self.assertIn("run alone", self.preview(*args, "--", "--test-threads=3", IDLE="4"))
        self.assertIn("run alone", self.preview(*args, IDLE="4", CARGO_BUILD_JOBS="3"))
        self.assertIn("wait", self.cli("where", "--cores", "5", "--", *args, IDLE="4"))
        self.assertEqual(self.cli("run", "--", *args, IDLE="4"), "2 2 test private-argument")
        self.assertEqual(p.history(self.d / "history.jsonl"), [])
        self.assertEqual(self.cli("run", "--", *args, CARGO_BUILD_JOBS="5", RUST_TEST_THREADS="3"),
                         "5 3 test private-argument")
        for command in (["pytest", "-n", "auto"], ["vitest"], ["bash", "conformance.sh"]):
            self.assertIn("run with 2 workers", self.preview(*command, IDLE="4"))
        self.assertIn("run alone", self.preview("pytest", "-n", "5", IDLE="4"))
        self.assertIn("run alone", self.preview("vitest", "--maxWorkers=3", IDLE="4"))
        self.assertIn("run alone", self.preview("make", IDLE="4"))
        for path in self.home.rglob("*"):
            if path.is_file():
                for text in (str(self.base), "private-argument", "cargo"):
                    self.assertNotIn(text, path.read_text())

    def test_gate_admission_before_suite_setup(self):
        # Run the real entry guard with a stub queue and stop before any suite.
        tests = self.base / "tests"
        tests.mkdir()
        gate = tests / "conformance.sh"
        gate.write_bytes((root / "tests" / gate.name).read_bytes())
        (self.base / "outsourcerer.sh").write_text('echo "$1 $2"\n')
        (tests / "lib_sigint.sh").write_text("_osrc_sigint_restore() { :; }\n")
        (tests / "lib_scratch.sh").write_text('echo "setup-${OSRC_CONFORMANCE_ADMITTED-unset}"; exit 0\n')

        def check(expected, github="", suites="", admitted=""):
            env = dict(self.env, CI="true", GITHUB_ACTIONS=github, OSRC_CONFORMANCE_SUITES=suites,
                       OSRC_CONFORMANCE_ADMITTED=admitted)
            result = sp.run(["bash", str(gate)], capture_output=True, text=True, timeout=3, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), expected)

        check("heavy run")
        check("heavy run", github="false")
        check("setup-unset", github="true")
        check("setup-unset", admitted="1")
        # bash_mode and zero_suites re-enter with filters after the marker
        # is cleared. suite_timeout extracts functions without entering the gate.
        for suites in ("test_bash_mode", "test_no_such_suite", " ", "test_no_subst_ppid"):
            check("setup-unset", suites=suites)

    @unittest.skipUnless(os.name == "posix", "requires a controlling terminal")
    def test_terminal_and_direct_interrupts_arrive_once(self):
        import pty
        import select
        self.d.mkdir(parents=True)
        launcher = """
import fcntl, os, signal, sys, termios
signal.signal(signal.SIGINT, signal.SIG_DFL)
if os.isatty(0):
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
os.execv(sys.executable, [sys.executable, "-I", *sys.argv[1:]])
"""
        child = """
import os, signal, sys, time
from pathlib import Path
log = Path(sys.argv[1])
def interrupted(*args):
    with log.open("a") as out:
        out.write("I")
signal.signal(signal.SIGINT, interrupted)
if os.isatty(0):
    assert os.tcgetpgrp(0) == os.getpgrp() and input() == "read"
log.write_text("ready")
while log.read_text() == "ready":
    time.sleep(.02)
time.sleep(.5)
"""
        for mode in ("no-tty", "foreground-direct", "ctrl-c"):
            tty = mode != "no-tty"
            if tty:
                master, slave = pty.openpty()
                self.addCleanup(os.close, master)
                self.addCleanup(os.close, slave)
            log = self.base / mode
            job = sp.Popen([sys.executable, "-I", "-c", launcher, p.__file__, "exec", str(self.d),
                            "2 2 other - 0 default default", "0", sys.executable, "-I", "-c", child, str(log)],
                           stdin=slave if tty else sp.DEVNULL, start_new_session=True, stderr=sp.PIPE)
            self.jobs.append(job)
            if tty:
                os.write(master, b"read\n")
            self.until(lambda: log.exists() and log.read_text() == "ready")
            if mode == "ctrl-c":
                # Prevent two deliveries from coalescing into one pending signal.
                job.send_signal(signal.SIGSTOP)
                try:
                    self.until(lambda: os.waitpid(job.pid, os.WUNTRACED | os.WNOHANG)[0])
                    os.write(master, b"\x03")
                    self.until(lambda: log.read_text() == "readyI")
                finally:
                    job.send_signal(signal.SIGCONT)
            else:
                job.send_signal(signal.SIGINT)
            if tty:
                # Drain echo before waiting for the macOS session leader.
                echo = b""
                while select.select([master], [], [], .05)[0]:
                    chunk = os.read(master, 99)
                    if not chunk:
                        break
                    echo += chunk
                if mode == "ctrl-c":
                    self.assertIn(b"^C", echo)
            self.assertEqual(job.wait(timeout=30), 0)
            self.assertEqual(log.read_text(), "readyI", mode)

    def test_mutex_and_signal(self):
        jobs = {name: self.start(name) for name in ("alpha", "beta")}
        self.until(lambda: any((self.base / n).exists() for n in jobs) and list(self.d.glob("waiting.*")))
        winner, loser = sorted(jobs, key=lambda n: not (self.base / n).exists())
        out = self.cli("status")
        self.assertIn("idle_cores=8", out)
        self.assertIn("available_mb=32768", out)
        self.assertIn("running " + winner, out)
        self.assertIn("waiting " + loser, out)
        self.assertEqual(out.count("project=normal"), 2)
        self.assertFalse((self.base / loser).exists())
        pid = int((self.base / winner).read_text())
        jobs[winner].terminate()
        self.assertEqual(jobs[winner].wait(timeout=30), -signal.SIGTERM)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        self.until(lambda: (self.base / loser).exists())
        self.done(loser, jobs[loser])

    def test_preferred_and_overdue(self):
        for aged in (False, True):
            self.cli("quiet", "30s")
            self.cli("first", "priority")
            a, b = "old" + str(aged), "new" + str(aged)
            old = self.start(a)
            self.until(lambda: list(self.d.glob("waiting.*")))
            if aged:
                ticket = next(self.d.glob("waiting.*"))
                rows = ticket.read_text().splitlines()
                rows[3] = "normal 1 0"
                ticket.write_text("\n".join(rows) + "\n")
            new = self.start(b, "priority")
            self.until(lambda: len(list(self.d.glob("waiting.*"))) == 2)
            jobs = {a: old, b: new}
            first, last = (a, b) if aged else (b, a)
            self.cli("resume")
            self.until(lambda: (self.base / first).exists())
            self.assertFalse((self.base / last).exists())
            self.cli("first", "off")
            self.done(first, jobs[first])
            self.until(lambda: (self.base / last).exists())
            self.done(last, jobs[last])

    @unittest.skipIf(os.name == "nt", "requires Unix PID and lstart")
    def test_killed_supervisor_does_not_free_live_command(self):
        job = self.start("holder")
        ticket = self.d / f"running.{job.pid}"
        marker = self.base / "holder"
        self.until(lambda: marker.exists() and marker.read_text().strip())
        try:
            self.until(lambda: ticket.read_text().splitlines()[0] == marker.read_text().strip())
            job.kill()
            job.wait(timeout=2)
            self.assertIn("running holder", self.cli("status"))
            self.assertIn("wait", self.preview("true", IDLE="?"))
        finally:
            (self.base / "holder.end").touch()
        self.until(lambda: "running holder" not in self.cli("status"))

    def test_sampling_failure_stdin_exit_and_no_retry(self):
        ps = self.base / "ps"
        ps.write_text('#!/bin/sh\nif [ "$1" = -axo ]; then echo $$ > "$HOME/ps.pid"; exec sleep 20; fi\nexec /bin/ps "$@"\n')
        ps.chmod(0o700)
        cmd = 'read -r x; echo "$x $1"; while [ ! -s "$HOME/ps.pid" ]; do sleep .02; done; exit 37'
        self.assertEqual(self.cli("run", "--", "bash", "-c", cmd, "_", "$HOME",
                                  rc=37, data="hello world\n"), "hello world $HOME")
        pid = int((self.base / "ps.pid").read_text())
        def gone():
            info = sp.run(["/bin/ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
            return not info.stdout.strip() or info.stdout.strip().startswith("Z")
        self.until(gone)
        path = self.d / "history.jsonl"
        before = p.history(path)
        self.cli("run", "--", "no-such-local-command-497", rc=127)
        self.assertEqual(before, p.history(path))
        key = p.size(self.d, 8, 32768, "", "", ["make"])[3]
        err = io.StringIO()
        with patch.object(p, "memory_pressure", return_value=True), contextlib.redirect_stderr(err):
            p.record(self.d, "6 6 build " + key + " 0 default default", 3, 137, (1, 100), 0)
        self.assertIn("No retry", err.getvalue())
        self.assertIn("7 GB (memory-kill)", self.preview("make"))

    def test_mutation(self):
        # The four-run boundary must reject a planner trained one run too soon.
        source = Path(p.__file__).read_text()
        broken = source.replace("len(learned) >= 5", "len(learned) >= 4")
        self.assertNotEqual(source, broken)
        namespace = dict(p.__dict__)
        exec(compile(broken, "private-copy", "exec"), namespace)
        with patch.object(p, "size", namespace["size"]):
            with self.assertRaises(AssertionError):
                self.test_last_50_and_peaks()


if __name__ == "__main__":
    unittest.main(verbosity=2)
PY
