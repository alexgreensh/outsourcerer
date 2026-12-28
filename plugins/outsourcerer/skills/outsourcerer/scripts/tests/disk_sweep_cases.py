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
        if not path.is_symlink():
            os.utime(path, (old, old))


def stop():
    os._exit(73)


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
        for manager in (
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
                        clear=True), patch("builtins.input", return_value="disk sweep on"):
            sweep.configure(self.home, "off")
            for key in ("OSRC_JOB_DIR", "OSRC_TASK_REF", "OSRC_PLAN_ID", "CODEX_THREAD_ID"):
                with patch.dict(os.environ, {key: "agent"}), self.assertRaises(ValueError):
                    sweep.configure(self.home, "on")
            self.assertEqual(sweep.switch(self.root), "off")
            sweep.configure(self.home, "on")
            self.assertEqual(sweep.switch(self.root), "on")

    def test_preview_and_log(self):
        path = self.folder("with spaces")
        record = claims.current(self.home, path, "check")
        space.save(self.root / "sizes.json", {str(path): dict(identity=claims.folder(path),
                                                             ts=int(time.time()), kb=42)})
        self.switch.unlink()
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

    def test_cargo_and_link_review(self):
        path = self.folder("cargo", marker=False)
        (path / ".rustc_info.json").write_text("{}")
        (path / "debug").mkdir()
        (path / "debug/output").touch()
        age(path)
        other = self.folder("link")
        (other / "alias").symlink_to(other / "data")
        age(other)
        report = self.tick()
        self.assertIn("Cargo marker", report)
        self.assertFalse(path.exists())
        self.assertTrue((other / "data").exists())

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
        original = sweep.write_intent
        announced = threading.Event()
        publish = claims.publish

        def signal(*args):
            announced.set()
            return publish(*args)

        worker = threading.Thread(target=claims.claim,
                                  args=(self.home, path, "renewed", "date:2099-01-01"))

        def renew(file, data):
            original(file, data)
            worker.start()
            self.assertTrue(announced.wait(2))

        with patch.object(sweep, "write_intent", renew), patch.object(claims, "publish", signal):
            self.tick()
            worker.join(5)
        self.assertFalse(worker.is_alive())
        self.assertEqual(claims.current(self.home, path, "check")["why"], "renewed")
        self.tick()
        self.assertTrue(path.is_dir())
        self.assertFalse(list(self.root.glob("*.intent")))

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


if __name__ == "__main__":
    SCRATCH = Path(sys.argv.pop())
    check_home(SCRATCH)
    if os.name == "nt":
        print("SKIP: descriptor-relative removal unavailable on Windows")
    else:
        unittest.main(verbosity=2)
