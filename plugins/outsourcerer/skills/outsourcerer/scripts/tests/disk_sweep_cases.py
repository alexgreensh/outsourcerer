"""Offline disk sweep cases. Run only from test_disk_sweep.sh."""
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import disk_pass as sweep
from disk_pass import claims, discovery, scan, space, tree


def check_home(scratch):
    if (not scratch.name.startswith("osrc-sweep.") or scratch != Path.cwd()
            or scratch.resolve(strict=True) != scratch):
        raise SystemExit("refusing non-fixture scratch")
    for key, name in (("HOME", "home"), ("OSRC_HOME", "osrc")):
        path = Path(os.environ[key])
        if path != scratch / name or path.resolve(strict=True) != path:
            raise SystemExit("refusing non-fixture " + key)


def age(folder):
    old = time.time() - 7200
    for path in [*folder.rglob("*"), folder]:
        os.utime(path, (old, old), follow_symlinks=False)


def stop():
    os._exit(73)


RUN = subprocess.run  # setUp replaces the real one.


class Cases(unittest.TestCase):
    def setUp(self):
        check_home(SCRATCH)
        self.home = Path(os.environ["OSRC_HOME"]) / self._testMethodName
        self.base = Path.home() / self._testMethodName
        self.base.mkdir()
        self.root = claims.private(self.home / "disk-claims")
        self.log = self.home / "cleanup.log"
        self.switch = self.root / "sweep.on"
        self.enable()
        # These fixtures model standalone folders. TMPDIR may itself be
        # inside a checkout. Keep Git fixtures inside scratch visible.
        metadata = discovery.metadata

        def fixture_metadata(path):
            if path.name == ".git" and SCRATCH not in path.parents:
                return None
            return metadata(path)

        for manager in (
            patch.object(discovery, "metadata", fixture_metadata),
            patch.dict(os.environ, OSRC_MAC_LOAD_MAX_PC="2", OSRC_FACTORY_LOAD_MAX="2"),
            patch.object(os, "getloadavg", return_value=(0, 0, 0)),
            patch.object(os, "cpu_count", return_value=2),
            patch.object(space, "free_kb", return_value=100),
            patch.object(scan.subprocess, "run", return_value=subprocess.CompletedProcess(
                ["lsof"], 1, b"", b"")),
        ):
            manager.start()
            self.addCleanup(manager.stop)

    def enable(self):
        sweep.save(self.switch, b"disk sweep on\n")

    def folder(self, name="out", marker=True, claimed=True, released=True):
        path = self.base / name
        path.mkdir(parents=True)
        if marker:
            (path / "CACHEDIR.TAG").write_bytes(discovery.SIGNATURE)
        (path / "data").write_bytes(b"fixture")
        age(path)
        if claimed:
            claims.claim(self.home, path, "fixture", "date:2099-01-01")
            if released:
                claims.current(self.home, path, "release")
        return path

    def tick(self, preview=False):
        check_home(SCRATCH)
        if self.home.resolve(strict=True).parent != SCRATCH / "osrc":
            raise SystemExit("refusing non-fixture state")
        return "\n".join(sweep.run_pass(self.home, preview))

    def receipts(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def crash(self, manager):
        pid = os.fork()
        if pid == 0:
            try:
                with manager:
                    self.tick()
            finally:
                os._exit(99)
        _, status = os.waitpid(pid, 0)
        self.assertTrue(os.WIFEXITED(status))
        self.assertEqual(os.WEXITSTATUS(status), 73)

    def test_switch(self):
        path = self.folder()
        self.switch.unlink()
        with patch.dict(os.environ, OSRC_SWEEP="on", OSRC_DISK_SWEEP="1"):
            self.assertEqual(self.tick(), "")
        for text in (b"", b"on", b"disk sweep on\nextra"):
            sweep.save(self.switch, text)
            self.assertEqual(self.tick(), "")
        self.enable()
        self.switch.chmod(0)
        self.assertEqual(self.tick(), "")
        self.assertTrue(path.is_dir())
        self.assertFalse(self.log.exists())

    def test_interactive_only(self):
        with patch.object(sys.stdin, "isatty", return_value=True), \
             patch.object(sys.stdout, "isatty", return_value=True), \
             patch.object(os, "tcgetpgrp", return_value=os.getpgrp()), \
             patch.dict(os.environ, {"HOME": str(Path.home()), "OSRC_HOME": str(SCRATCH / "osrc")},
                        clear=True), patch("builtins.input") as answer:
            sweep.configure(self.home, "off")
            for action in ("own", "on"):
                for key in ("OUTSOURCERER_DEPTH", "OSRC_JOB_DIR", "OSRC_TASK_REF", "OSRC_PLAN_ID", "CODEX_THREAD_ID"):
                    with patch.dict(os.environ, {key: "1"}), self.assertRaisesRegex(ValueError, "terminal"):
                        sweep.main(self.home, action)
                with patch.object(sys.stdin, "isatty", return_value=False), self.assertRaisesRegex(ValueError, "terminal"):
                    sweep.main(self.home, action)
            answer.assert_not_called()
            for previous, action in (("off", "own"), ("own", "on"), ("on", "own")):
                answer.return_value = "disk sweep on" if action == "own" else "disk sweep own"
                with self.assertRaisesRegex(ValueError, "cancelled"):
                    sweep.main(self.home, action)
                self.assertEqual(sweep.switch(self.root), previous)
                answer.return_value = "disk sweep " + action
                sweep.main(self.home, action)
                self.assertEqual(sweep.switch(self.root), action)
            hand = self.folder()
            self.assertIn("typed disk sweep on", self.tick(True))
            self.tick()
            self.assertTrue(hand.is_dir())

    def test_scope_change_during_recovery(self):
        path = self.folder()
        self.crash(patch.object(sweep, "finish", lambda *args: stop()))
        private, = self.base.glob(".osrc-sweep-*")
        sweep.save(self.switch, b"disk sweep own\n")
        self.assertIn("typed disk sweep on", self.tick(True))
        self.tick()
        self.assertTrue((private / "data").exists())
        self.enable()
        self.assertIn("removed", self.tick())
        self.assertEqual(self.receipts()[0]["path"], str(path))

    def test_preview_and_log(self):
        path = self.folder("with spaces")
        record = claims.current(self.home, path, "check")
        space.save(self.root / "sizes.json", {str(path): dict(identity=claims.folder(path),
                                                             ts=int(time.time()), kb=42)})
        preview = self.tick(True)
        self.assertIn("would remove", preview)
        self.assertIn("42.0 KiB", preview)
        self.assertIn("CACHEDIR.TAG", preview)
        self.assertTrue(path.is_dir())
        self.assertFalse(self.log.exists())
        self.assertFalse((self.root / "sweep-last.json").exists())
        self.enable()
        with patch.object(space, "free_kb", side_effect=[100, 94]):
            self.assertIn("removed", self.tick())
        self.assertFalse(path.exists())
        row, = self.receipts()
        self.assertEqual(row["claim_id"], record["claim_id"])
        self.assertEqual(row["path"], str(path))
        self.assertIn("CACHEDIR.TAG", row["rule"])
        self.assertEqual(space.week_gain(self.home, dt.datetime.now(dt.timezone.utc)), -6)

    def test_busy_off_and_cursor(self):
        paths = [self.folder(str(i)) for i in range(5)]
        with patch.object(os, "getloadavg", return_value=(4.1, 0, 0)):
            self.assertIn("busy", self.tick())
        self.assertTrue(all(p.exists() for p in paths))
        real = sweep.receipt

        def disable(*args):
            result = real(*args)
            sweep.configure(self.home, "off")
            return result

        with patch.object(sweep, "receipt", disable):
            self.tick()
        self.assertEqual([p.exists() for p in paths], [False, True, True, True, True])
        self.enable()
        self.tick()
        self.assertEqual([p.exists() for p in paths], [False, False, False, False, True])
        self.tick()
        self.assertFalse(paths[-1].exists())

    def test_only_candidates(self):
        unclaimed = self.folder("unclaimed", claimed=False)
        discovery.watch(self.home, self.base)
        paths = [self.folder("target", marker=False), self.folder("live", released=False),
                 self.folder("recent"), unclaimed]
        (paths[2] / "data").write_text("busy")
        with patch.object(tree, "rename", side_effect=AssertionError("not a candidate")):
            self.tick()
        self.assertTrue(all(p.exists() for p in paths))

    def test_keep_list_and_nested_claim(self):
        cache = self.folder("cache")
        nested = self.folder("cache/inside", released=False)
        age(cache)
        kept = self.folder("kept")
        keep = Path.home() / ".claude/state/leftovers-keep.txt"
        keep.parent.mkdir(parents=True)
        keep.write_text(str(kept / "data") + "\n")
        report = self.tick()
        self.assertIn("another claimed", report)
        self.assertIn("leftovers-keep", report)
        self.assertTrue(nested.is_dir() and kept.is_dir())

    def test_cargo_links(self):
        path = self.folder("cargo", marker=False)
        (path / ".rustc_info.json").write_text("{}")
        (path / "debug").mkdir()
        (path / "debug/output").touch()
        outside = self.base / "outside"
        outside.mkdir()
        os.link(path / "data", outside / "saved")
        os.link(path / "data", path / "debug/alias")
        (path / "link").symlink_to(outside)
        (path / "dangling").symlink_to(outside / "missing")
        age(path)
        report = self.tick()
        self.assertIn("Cargo marker", report)
        self.assertIn("hard links", report)
        self.assertFalse(path.exists())
        self.assertEqual((outside / "saved").read_bytes(), b"fixture")

    def test_skip_live_and_report_gone_once(self):
        live = [self.folder("a" + str(i), released=False) for i in range(4)]
        job = self.home / "jobs" / "active"
        job.mkdir(parents=True)
        (job / "status").write_text("running\n")
        claims.claim(self.home, live[0], "running", "job:active")
        gone = self.folder("missing")
        gone.rename(self.base / "elsewhere")
        ended = [self.folder("z" + str(i)) for i in range(3)]
        self.assertIn("gone " + ascii(str(gone)), self.tick(True))
        self.assertIn("gone " + ascii(str(gone)), self.tick())
        self.assertTrue(all(p.is_dir() for p in live))
        self.assertFalse(any(p.exists() for p in ended))
        self.assertNotIn(str(gone), self.tick())
        self.assertTrue((self.root / claims.journal_name(gone)).is_file())

    def test_resume_last_hard_link(self):
        path = self.folder()
        os.link(path / "data", path / "alias")
        age(path)
        unlink = os.unlink

        def interrupt(name, **kwargs):
            unlink(name, **kwargs)
            if name in ("data", "alias"):
                stop()

        self.crash(patch.object(os, "unlink", interrupt))
        self.assertIn("removed", self.tick())
        self.assertEqual(len(self.receipts()), 1)

    def test_special_file_still_protected(self):
        path = self.folder()
        os.mkfifo(path / "pipe")
        age(path)
        self.assertIn("special file", self.tick())
        self.assertTrue((path / "pipe").is_fifo())

    def listing(self, extra=b""):
        cwd = os.stat(".")
        output = (f"p{os.getpid()}\0\nfcwd\0tDIR\0D{cwd.st_dev:#x}\0i{cwd.st_ino}\0\n").encode()
        return subprocess.CompletedProcess(["lsof"], 0, output + extra, b"")

    def test_large_sweep_and_resume(self):
        path = self.folder("big")
        for i in range(10_000):
            (path / str(i)).touch()
        age(path)
        with self.assertRaisesRegex(scan.Review, "large, the sweep checks it in full"):
            scan.tree_age(path, path.stat().st_dev)
        later = self.folder("later")
        with patch.object(scan.subprocess, "run", side_effect=lambda *a, **kw: self.listing()) as lsof:
            self.assertIn("would remove", self.tick(True))
            self.assertEqual(lsof.call_count, 1)
            self.assertNotIn("+D", lsof.call_args.args[0])
            self.crash(patch.object(tree, "remove_contents", lambda *args: stop()))
            self.assertIn("removed", self.tick())
            self.assertEqual(lsof.call_count, 2)
        self.assertFalse(path.exists())
        self.assertTrue(later.is_dir())
        self.assertEqual(len(self.receipts()), 1)

    def test_large_open_or_incomplete(self):
        path = self.folder()
        info = (path / "data").stat()
        busy = self.listing(f"f7\0tREG\0D{info.st_dev:#x}\0i{info.st_ino}\0\n".encode())
        with patch.object(scan, "SCAN_ENTRIES", 1):
            with patch.object(scan.subprocess, "run", return_value=self.listing(b"f7\0tREG")):
                self.assertIn("could not verify", self.tick())
            with patch.object(scan.subprocess, "run", side_effect=[self.listing(), busy]):
                self.assertIn("files open", self.tick())
        self.assertTrue((path / "data").is_file())

    def test_large_revoked_descriptor(self):
        path = self.folder()
        with patch.object(scan, "SCAN_ENTRIES", 1):
            with patch.object(scan.subprocess, "run", return_value=self.listing(b"f10\0n(unknown)\0\n")):
                self.assertIn("incomplete open file listing", self.tick())
            with patch.object(scan.subprocess, "run", return_value=self.listing(b"f10\0n(revoked)\0\n")):
                self.assertIn("removed", self.tick())
        self.assertFalse(path.exists())

    @unittest.skipUnless(sys.platform == "darwin", "macOS descriptor format")
    def test_opaque_descriptor_requires_direct_check(self):
        path = self.folder()
        for name in (b"no more information", b"vnode: FD unavailable"):
            opaque = self.listing(b"f11\0n" + name + b"\0\n")
            with self.subTest(name=name), patch.object(scan, "SCAN_ENTRIES", 1), \
                    patch.object(scan.subprocess, "run", return_value=opaque), \
                    patch.object(scan, "no_open_files", side_effect=ValueError("cannot check")) as direct:
                self.assertIn("cannot check", self.tick())
                direct.assert_called_once_with(path, 8)
        self.assertTrue(path.exists())

    @unittest.skipUnless(shutil.which("lsof"), "needs lsof")
    def test_large_with_the_real_listing(self):
        # A made-up listing cannot show what this system's lsof really prints.
        path = self.folder()
        with patch.object(scan, "SCAN_ENTRIES", 1), patch.object(scan.subprocess, "run", RUN):
            with (path / "data").open("rb"):
                said = self.tick()
                if "incomplete open file listing" in said and sys.platform.startswith("linux"):
                    self.assertTrue((path / "data").is_file())
                    self.skipTest("this system hides some of our own processes, so nothing is removed")
                self.assertIn("files open", said)
            self.assertIn("removed", self.tick())
        self.assertFalse(path.exists())

    def test_renewal_during_walk(self):
        path = self.folder()
        for i in range(300):
            (path / str(i)).touch()
        age(path)
        with patch.object(scan, "check_open_files", side_effect=AssertionError("did not yield")):
            self.renew_during(path, tree, "stamp")

    def test_idle_uses_full_walk(self):
        path = self.folder(claimed=False)
        (path / "link").symlink_to(self.base / "missing")
        claims.claim(self.home, path, "idle", "idle:1")
        age(path)
        with patch.object(claims, "idle_end", side_effect=AssertionError("second walk")):
            self.assertIn("recent file", self.tick())
            for entry in [*path.iterdir(), path]:
                os.utime(entry, (100, 100), follow_symlinks=False)
            self.assertIn("removed", self.tick())

    def test_protection(self):
        paths = []
        for name in (".env", "node_modules", ".venv", "store", "state", ".DO-NOT-DELETE",
                     "backup-cache", "chat_history", "memory", "nested/.git"):
            path = self.folder("test" + str(len(paths)))
            (path / name).mkdir(parents=True)
            age(path)
            paths.append(path)
        for _ in range(4):
            self.tick()
        self.assertTrue(all(p.is_dir() for p in paths))
        self.assertRaises(ValueError, discovery.protect_path, self.home, Path.home())

    def test_worktrees_and_git_failure(self):
        dirty = self.folder("merged")
        (dirty / ".git").write_text("gitdir: ../control")
        (dirty / "uncommitted").write_text("save")
        (dirty / ".env").touch()
        age(dirty)
        main = self.folder("checkout")
        (main / ".git").mkdir()
        age(main)
        output = self.folder("checkout/cache")
        with patch.object(claims, "git", side_effect=ValueError("git failed")) as git:
            self.assertIn("git failed", self.tick())
            git.assert_called()
        self.assertTrue((dirty / ".env").exists() and (dirty / "uncommitted").exists())
        self.assertTrue(output.exists() and main.exists())

    def test_open_and_timeout(self):
        path = self.folder()
        with (path / "data").open("rb") as handle:
            with patch.object(scan.subprocess, "run",
                              return_value=subprocess.CompletedProcess([], 0, str(handle.name).encode(), b"")):
                self.assertIn("files open", self.tick())
            with patch.object(scan.subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 1)):
                self.assertIn("timed out", self.tick())
        self.assertTrue(path.exists())

    def test_post_move_open_and_conflict(self):
        path = self.folder()
        with patch.object(scan, "no_open_files", side_effect=[None, ValueError("open after move")]):
            self.assertIn("open after move", self.tick())
        self.assertTrue((path / "data").is_file())

        def conflict(current):
            if current != path:
                path.mkdir()
                (path / "new").touch()
                raise ValueError("open after move")

        with patch.object(scan, "no_open_files", conflict):
            self.assertIn("keeping both", self.tick())
        self.assertIn("keeping both", self.tick())
        private, = self.base.glob(".osrc-sweep-*")
        self.assertTrue((path / "new").exists() and (private / "data").exists())

    def test_replaced_at_rename(self):
        path = self.folder()
        other = self.folder("precious", claimed=False)
        real = tree.rename

        def swap(fd, old, new):
            if old == path.name:
                path.rename(self.base / "saved")
                path.symlink_to(other)
            real(fd, old, new)

        with patch.object(tree, "rename", swap):
            self.assertIn("mismatch", self.tick())
        self.assertTrue(path.is_symlink())
        self.assertTrue((other / "data").exists() and (self.base / "saved/data").exists())

    def test_renewal_wins(self):
        path = self.folder()
        self.renew_during(path, sweep, "write_intent")
        self.tick()
        self.assertTrue(path.is_dir())
        self.assertFalse(list(self.root.glob("*.intent")))

    def test_alias_claim_during_inspection(self):
        path = self.folder()
        alias = path.with_name("Out")
        if not alias.exists():
            alias.mkdir()
        original = sweep.move

        def claim_before_move(*args):
            with patch.object(claims, "folder", return_value=claims.folder(path)):
                claims.claim(self.home, alias, "preserve", "date:2099-01-01")
            return original(*args)

        with patch.object(sweep, "move", claim_before_move):
            self.assertIn("another claim", self.tick())
        self.assertEqual((path / "data").read_bytes(), b"fixture")

    def renew_during(self, path, module, name):
        original = getattr(module, name)
        announced = threading.Event()
        publish = claims.publish

        def signal(*args):
            announced.set()
            return publish(*args)

        worker = threading.Thread(target=claims.claim,
                                  args=(self.home, path, "renewed", "date:2099-01-01"))

        def renew(*args):
            result = original(*args)
            if worker.ident is None:
                worker.start()
                self.assertTrue(announced.wait(2))
            return result

        with patch.object(module, name, renew), patch.object(claims, "publish", signal):
            self.assertIn("another check", self.tick())
            worker.join(5)
        self.assertFalse(worker.is_alive())
        self.assertEqual(claims.current(self.home, path, "check")["why"], "renewed")

    def test_two_sweepers(self):
        path = self.folder()
        with claims.locked(self.root / "sweep.lock"):
            pid = os.fork()
            if pid == 0:
                os._exit(0 if "another check" in self.tick() else 1)
            self.assertEqual(os.waitpid(pid, 0)[1], 0)
            self.assertTrue(path.is_dir())
        self.tick()
        self.assertEqual(len(self.receipts()), 1)

    def test_crash_at_intent(self):
        path = self.folder()
        self.crash(patch.object(tree, "rename", lambda *args: stop()))
        self.assertIn("original intact", self.tick())
        self.assertTrue(path.is_dir())
        self.assertFalse(list(self.root.glob("*.intent")))
        self.tick()
        self.assertFalse(path.exists())

    def test_crash_after_rename(self):
        path = self.folder()
        self.crash(patch.object(sweep, "finish", lambda *args: stop()))
        self.assertFalse(path.exists())
        self.assertIn("would resume", self.tick(True))
        self.assertTrue(list(self.base.glob(".osrc-sweep-*")))
        self.tick()
        self.assertEqual(len(self.receipts()), 1)
        self.assertFalse(list(self.base.glob(".osrc-sweep-*")))

    def test_ambiguous_private_identity(self):
        self.folder()
        self.crash(patch.object(sweep, "finish", lambda *args: stop()))
        private, = self.base.glob(".osrc-sweep-*")
        private.rename(self.base / "saved")
        private.mkdir()
        (private / "different").touch()
        self.assertIn("ambiguous", self.tick())
        self.assertTrue((private / "different").exists())
        self.assertTrue((self.base / "saved/data").exists())

    def test_budget_and_off_during_removal(self):
        path = self.folder()
        real = os.unlink

        def expire(*args, **kwargs):
            real(*args, **kwargs)
            claims.DEADLINE = time.monotonic() - 1

        with patch.object(os, "unlink", expire):
            self.assertIn("interrupted", self.tick())
        private, = self.base.glob(".osrc-sweep-*")
        self.switch.unlink()
        self.assertEqual(self.tick(), "")
        self.assertTrue(private.is_dir())
        path.mkdir()
        self.enable()
        self.assertIn("removed", self.tick())
        self.assertTrue(path.is_dir())
        self.assertFalse(private.exists())

    def test_old_name_recreated_while_removing(self):
        path = self.folder()
        real = tree.remove_contents

        def recreate(*args):
            path.mkdir()
            (path / "new").touch()
            return real(*args)

        with patch.object(tree, "remove_contents", recreate):
            self.assertIn("removed", self.tick())
        self.assertTrue((path / "new").is_file())
        self.assertEqual(len(self.receipts()), 1)

    def test_crash_during_delete(self):
        path = self.folder()
        real = os.unlink

        def once(*args, **kwargs):
            real(*args, **kwargs)
            stop()

        self.crash(patch.object(os, "unlink", once))
        private, = self.base.glob(".osrc-sweep-*")
        self.assertEqual(len(list(private.iterdir())), 1)
        path.mkdir()
        (path / "new").touch()
        self.tick()
        self.assertTrue((path / "new").exists())
        self.assertFalse(private.exists())
        self.assertEqual(len(self.receipts()), 1)

    def test_crash_after_rmdir_and_log(self):
        self.folder()
        self.crash(patch.object(sweep, "receipt", lambda *args: stop()))
        self.crash(patch.object(sweep, "forget", lambda *args: stop()))
        self.tick()
        self.assertEqual(len(self.receipts()), 1)
        self.assertFalse(list(self.root.glob("*.intent")))

    def test_changed_remainder(self):
        self.folder()
        self.crash(patch.object(tree, "remove_contents", lambda *args: stop()))
        private, = self.base.glob(".osrc-sweep-*")
        (private / "new").touch()
        self.assertIn("contents changed", self.tick())
        self.assertTrue((private / "new").exists())

    def test_failed_writes_and_permissions(self):
        path = self.folder()
        self.log.touch(mode=0o400)
        self.assertIn("cleanup.log", self.tick())
        self.log.chmod(0o600)
        with patch.object(sweep, "write_intent", side_effect=OSError("no intent")):
            self.assertIn("no intent", self.tick())
        with patch.object(space, "free_kb", return_value=None):
            self.assertIn("cannot measure", self.tick())
        with patch.object(shutil.rmtree, "avoids_symlink_attacks", False):
            self.assertIn("symlink-safe", self.tick())
        with patch.object(tree, "check_mounts", side_effect=ValueError("mount point")):
            self.assertIn("mount point", self.tick())
        (path / "readonly").mkdir(mode=0o500)
        age(path)
        self.assertIn("read-only", self.tick())
        self.assertTrue((path / "data").exists())

    def test_permission_failure_mid_delete(self):
        self.folder()
        with patch.object(os, "unlink", side_effect=PermissionError("denied")):
            self.assertIn("denied", self.tick())
        private, = self.base.glob(".osrc-sweep-*")
        self.assertTrue((private / "data").is_file())
        self.assertFalse(self.receipts())
        self.tick()
        self.assertFalse(private.exists())

    def test_replaced_log_before_delete(self):
        path = self.folder()

        def replace_log(current):
            if current != path:
                self.log.rename(self.home / "old.log")
                self.log.touch()

        with patch.object(scan, "no_open_files", replace_log):
            self.assertIn("cleanup.log changed", self.tick())
        self.assertTrue((path / "data").exists())


class OwnCases(unittest.TestCase):
    def setUp(self):
        check_home(SCRATCH)
        self.home = Path(os.environ["OSRC_HOME"]) / self._testMethodName
        self.base = Path.home() / self._testMethodName
        self.base.mkdir()
        self.root = claims.private(self.home / "disk-claims")
        self.switch = self.root / "sweep.on"
        self.log = self.home / "cleanup.log"
        self.assertEqual(sweep.switch(self.root), "off")
        sweep.save(self.switch, b"disk sweep own\n")
        self.assertEqual(sweep.switch(self.root), "own")
        tools = self.home / "bin"
        tools.mkdir()
        for name, code in (("lsof", "exit 1"), ("gh", "exit 1"),
                           ("df", "echo 'Filesystem blocks used available capacity mounted'\n"
                                  "echo 'mock 100000000 30000000 70000000 30% /'")):
            (tools / name).write_text("#!/bin/sh\n" + code + "\n")
            (tools / name).chmod(0o700)
        for manager in (
            patch.dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                       OSRC_MAC_LOAD_MAX_PC="100000", OSRC_FACTORY_LOAD_MAX="0",
                       OSRC_HEARTBEAT_DISABLED="1", GIT_CONFIG_NOSYSTEM="1",
                       GIT_CONFIG_GLOBAL=os.devnull, OSRC_HOME=str(self.home)),
            patch.object(os, "getloadavg", return_value=(0, 0, 0)),
        ):
            manager.start()
            self.addCleanup(manager.stop)
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"):
            os.environ.pop(key, None)
        self.job = self.home / "jobs" / "lane"
        self.job.mkdir(parents=True)
        self.status = self.job / "status"
        self.status.write_text("done\n")

    def tick(self, preview=False):
        self.assertEqual(self.home.resolve(strict=True).parent, SCRATCH / "osrc")
        return "\n".join(sweep.run_pass(self.home, preview))

    crash = Cases.crash

    def git(self, repo, *args):
        return RUN(["git", "-C", str(repo), "-c", "user.name=Fixture", "-c",
                    "user.email=fixture@example.invalid", *args], check=True,
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def lane(self):
        self.git(self.base, "init", "-qb", "main")
        (self.base / ".gitignore").write_text("target/\ncache/\n")
        self.git(self.base, "add", ".gitignore")
        self.git(self.base, "commit", "-qm", "base")
        wt = self.base / ".outsourcerer/worktrees/lane"
        self.git(self.base, "worktree", "add", "-qb", "outsourcerer/lane", str(wt))
        (self.job / "worktree.json").write_text(json.dumps(dict(path=str(wt), branch="outsourcerer/lane")))
        (self.home / "created.jsonl").write_text(json.dumps(dict(
            path=str(wt), kind="worktree", repo=str(self.base), session="lane", ts=time.time())) + "\n")
        return wt

    def mark(self, path):
        path.mkdir(parents=True, exist_ok=True)
        (path / "CACHEDIR.TAG").write_bytes(discovery.SIGNATURE)
        age(path)
        return path

    def allocated(self):
        path = self.mark(claims.build_dir(self.home, "date:2099-01-01"))
        claims.current(self.home, path, "release")
        return path

    def test_checkout_running_owner_and_failed_write(self):
        wt = self.lane()
        original = self.mark(self.base / "target")
        output = self.mark(wt / "target")
        (wt / "linked").symlink_to(original)
        with self.assertRaises(ValueError):
            sweep.own.claim_output(self.home, "lane", self.base)
        self.status.write_text("running\n")
        with self.assertRaises(ValueError):
            sweep.own.claim_output(self.home, "lane", wt)
        self.status.write_text("done\n")
        with patch.object(claims, "append", side_effect=OSError("full")), self.assertRaises(OSError):
            sweep.own.claim_output(self.home, "lane", wt)
        self.tick()
        self.assertTrue(original.exists() and output.exists())
        self.assertFalse((self.root / claims.journal_name(original)).exists())
        self.assertFalse((self.root / claims.journal_name(wt / "linked")).exists())

    def test_automatic_job_and_hand_claim(self):
        wt = self.lane()
        output = self.mark(wt / "nested/target")
        manual = self.mark(wt / "cache")
        claims.claim(self.home, manual, "job output: CACHEDIR.TAG", "date:2099-01-01")
        claims.current(self.home, manual, "release")
        sweep.own.claim_output(self.home, "lane", wt)
        record = claims.current(self.home, output, "check")
        self.assertEqual((record["automatic"], record["until"], record["state"]), (True, "job:lane", "ended"))
        self.status.write_text("running\n")
        self.assertIn("job running", self.tick(True))
        self.tick()
        self.assertTrue(output.is_dir())
        self.status.write_text("done\n")
        preview = self.tick(True)
        self.assertIn("would remove", preview)
        self.assertIn("typed disk sweep on", preview)
        self.assertTrue(output.is_dir())
        self.assertIn("removed", self.tick())
        self.assertFalse(output.exists())
        self.assertTrue(manual.exists())
        self.assertEqual(json.loads(self.log.read_text())["path"], str(output))

    def test_open_recent_tracked_and_keep(self):
        wt = self.lane()
        output = self.mark(wt / "target")
        sweep.own.claim_output(self.home, "lane", wt)
        (output / "new").touch()
        self.assertIn("last hour", self.tick())
        age(output)
        with patch.object(scan, "no_open_files", side_effect=ValueError("files open")):
            self.assertIn("files open", self.tick())
        self.git(wt, "add", "-f", "target/CACHEDIR.TAG")
        self.assertIn("uncommitted work", self.tick())
        self.git(wt, "reset", "-q")
        keep = Path.home() / ".claude/state/leftovers-keep.txt"
        keep.parent.mkdir(parents=True, exist_ok=True)
        keep.write_text(str(output) + "\n")
        self.assertIn("leftovers-keep", self.tick())
        self.assertTrue(output.exists())

    def test_off_upgrade_and_damaged_switch(self):
        path = self.allocated()
        sweep.configure(self.home, "off")
        self.assertEqual(self.switch.read_bytes(), b"disk sweep off\n")
        for payload in (None, b"broken", b"disk sweep own\n"):
            if payload is None:
                self.switch.unlink()  # old off
            else:
                sweep.save(self.switch, payload)
                if payload.startswith(b"disk"):
                    self.switch.chmod(0)
            claims.private(self.root)
            self.assertEqual(self.tick(), "")
            self.assertTrue(path.is_dir())

    def test_busy_allowance_and_unknown_load(self):
        paths = [self.allocated(), self.allocated()]
        with patch.object(os, "getloadavg", return_value=(1e10, 0, 0)), \
                patch.object(sweep, "idle_priority") as priority:
            self.assertIn("busy", self.tick())
            timer = self.root / "busy.json"
            self.assertIn("since", space.load(timer))
            space.save(timer, dict(since=time.time() - 86401))
            with patch.object(os, "getloadavg", return_value=(float("nan"), 0, 0)):
                self.assertIn("unknown", self.tick())
            priority.assert_not_called()
            self.assertTrue(all(p.exists() for p in paths))
            self.assertIn("removed", self.tick())
            self.assertIn("busy", self.tick())
            priority.assert_called_once()
            self.assertEqual(sum(p.exists() for p in paths), 1)

    def test_own_recovery_after_rename(self):
        output = self.allocated()
        self.crash(patch.object(sweep, "finish", lambda *args: stop()))
        self.assertFalse(output.exists())
        private, = output.parent.glob(".osrc-sweep-*")
        self.assertIn("would resume", self.tick(True))
        self.assertTrue(private.is_dir())
        self.assertIn("removed", self.tick())
        self.assertFalse(private.exists())
        self.assertEqual(json.loads(self.log.read_text())["path"], str(output))

    def test_missing_job_record(self):
        wt = self.lane()
        self.job.rename(self.home / "archived")
        preview = self.tick(True)
        self.assertIn("job record is gone", preview)
        self.assertIn("never removed automatically", preview)
        self.assertIn("outsourcerer cleanup", preview)
        self.assertNotIn("No such file", preview)
        self.tick()
        self.assertTrue(wt.is_dir())

    def test_worktree_requires_age_merge_and_clean(self):
        wt = self.lane()
        age(wt)
        self.assertIn("seven days", self.tick(True))
        old = time.time() - 8 * 86400
        os.utime(self.status, (old, old))
        self.assertIn("no remote", self.tick())
        self.git(self.base, "update-ref", "refs/remotes/origin/main", "HEAD")
        for name in ("untracked", "cache/data", ".gitignore"):
            file = wt / name
            file.parent.mkdir(exist_ok=True)
            file.write_text("keep this\n")
            age(wt)
            self.assertIn("kept", self.tick())
            self.assertEqual(file.read_text(), "keep this\n")
            if name == ".gitignore":
                self.git(wt, "restore", name)
            else:
                file.unlink()
        age(wt)
        self.assertIn("would remove", self.tick(True))
        self.assertTrue(wt.is_dir())
        self.assertIn("removed", self.tick())
        self.assertFalse(wt.exists())
        self.git(self.base, "rev-parse", "--verify", "refs/heads/outsourcerer/lane")
        self.assertIn("removed-worktree", self.log.read_text())

    def test_lane_watch_and_late_off(self):
        wt = self.lane()
        age(wt)
        old = time.time() - 9 * 86400
        os.utime(self.status, (old, old))
        self.git(self.base, "update-ref", "refs/remotes/origin/main", "HEAD")
        discovery.watch(self.home, self.base)
        self.assertIn("watched output", self.tick())
        discovery.watch(self.home, self.base, unwatch=True)
        # Turn off while the shell is proving owner and file safety.
        lsof = self.home / "bin/lsof"
        lsof.write_text('#!/bin/sh\nprintf "disk sweep off\\n" > "$OSRC_HOME/disk-claims/sweep.on"\nexit 1\n')
        self.assertIn("kept", self.tick())
        self.assertEqual(sweep.switch(self.root), "off")
        self.assertTrue(wt.exists())
        lsof.write_text("#!/bin/sh\nexit 1\n")
        sweep.save(self.switch, b"disk sweep own\n")
        self.assertIn("removed", self.tick())
        self.assertFalse(wt.exists())


if __name__ == "__main__":
    SCRATCH = Path(sys.argv.pop())
    check_home(SCRATCH)
    if os.name == "nt":
        print("SKIP: descriptor-relative removal unavailable on Windows")
    else:
        unittest.main(verbosity=2)
