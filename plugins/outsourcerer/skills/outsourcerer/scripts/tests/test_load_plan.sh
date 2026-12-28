#!/usr/bin/env bash
# Offline. Stub room readings, keep real competing shells and the admission mutex.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
. "$here/lib_scratch.sh" || exit 1
export SCRIPT_ROOT="$here/.." OSRC_HEAVY_POLL=.06 OSRC_HEAVY_PROJECT=fixture
unset CARGO_BUILD_JOBS RUST_TEST_THREADS VITEST_MAX_WORKERS PYTEST_ADDOPTS
unset PYTEST_XDIST_AUTO_NUM_WORKERS OSRC_CONFORMANCE_JOBS
exec python3 -I - <<'PY'
import contextlib
import importlib.util
import io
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
_osrc_admit_capacity() { max_cpu=8; max_mb=32768; }
osrc_mac_load() { echo "load_per_core=0 available_mb=$RAM idle_cores=$IDLE"; }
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
                        capture_output=True, env=dict(self.env, **env), timeout=5)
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
        end = time.monotonic() + 6
        while not check():
            if time.monotonic() > end:
                self.fail("timed out, tickets " + str([f.read_text() for f in self.d.glob("*.*") if f.is_file()]))
            time.sleep(.04)

    def done(self, label, job):
        (self.base / (label + ".end")).touch()
        self.assertEqual(job.wait(timeout=4), 0)

    def test_preview_writes_nothing(self):
        self.assertIn("2 cores (default)", self.preview("touch", str(self.base / "bad")))
        self.assertFalse((self.base / "bad").exists())
        self.assertFalse(self.home.exists())
        # Exercise the real top-level dispatch, including preflight and heartbeat.
        result = sp.run(["bash", str(root / "outsourcerer.sh"), "heavy", "where", "--", "true"],
                        env=dict(self.env, OSRC_SOURCED="0"), capture_output=True, timeout=6)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.home.exists())
        self.d.mkdir(parents=True)
        (self.d / "quiet").write_text("1 expired\n")
        (self.d / "waiting.000000000001").write_text("999999999\n\n1 1 old\n")
        before = {f: f.read_bytes() for f in self.d.iterdir()}
        self.assertIn(": run", self.preview("true"))
        self.assertEqual(before, {f: f.read_bytes() for f in self.d.iterdir()})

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
        self.assertIn("wait", self.preview("make", IDLE="6"))
        self.assertIn(": run", self.preview("make", IDLE="6", OSRC_HEAVY_RESERVE_CORES="0"))
        self.assertIn("wait", self.preview("make", RAM="12000"))
        self.assertIn(": run", self.preview("make", RAM="12000", OSRC_HEAVY_RESERVE_GB="0"))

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
        self.assertIn("wait", self.preview(*args, IDLE="3"))
        self.assertIn("wait", self.preview(*args, "-j3", IDLE="4"))
        self.assertIn("wait", self.preview(*args, "--", "--test-threads=3", IDLE="4"))
        self.assertIn("wait", self.preview(*args, IDLE="4", CARGO_BUILD_JOBS="3"))
        self.assertIn("wait", self.cli("where", "--cores", "5", "--", *args, IDLE="4"))
        self.assertEqual(self.cli("run", "--", *args, IDLE="4"), "2 2 test private-argument")
        self.assertEqual(p.history(self.d / "history.jsonl"), [])
        self.assertEqual(self.cli("run", "--", *args, CARGO_BUILD_JOBS="5", RUST_TEST_THREADS="3"),
                         "5 3 test private-argument")
        for command in (["pytest", "-n", "auto"], ["vitest"], ["bash", "conformance.sh"]):
            self.assertIn("run with 2 workers", self.preview(*command, IDLE="4"))
        self.assertIn("wait", self.preview("pytest", "-n", "5", IDLE="4"))
        self.assertIn("wait", self.preview("vitest", "--maxWorkers=3", IDLE="4"))
        self.assertIn("wait", self.preview("make", IDLE="4"))
        for path in self.home.rglob("*"):
            if path.is_file():
                for text in (str(self.base), "private-argument", "cargo"):
                    self.assertNotIn(text, path.read_text())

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
        self.assertEqual(jobs[winner].wait(timeout=3), -signal.SIGTERM)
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
