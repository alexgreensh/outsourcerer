"""Exercise removal decisions against disposable jobs and local repositories."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import mock_open, patch

LIB = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(LIB))
import disk_pass as sweep
import disk_sweep as claims


@unittest.skipIf(os.name == "nt", "the removal checks need POSIX directory handles")
class DiskSafety(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.home = self.base / "state"
        self.home.mkdir()
        self.root = self.home / "disk-claims"
        self.repo = self.base / "repo"
        self.repo.mkdir()
        self.wt = self.repo / ".outsourcerer/worktrees/lane"
        self.job = self.home / "jobs/lane"
        self.job.mkdir(parents=True)
        self.status = self.job / "status"
        self.status.write_text("done\n")
        env = patch.dict(os.environ, OSRC_HOME=str(self.home), HOME=str(self.base),
                         OSRC_JOBS=str(self.job.parent), GIT_CONFIG_NOSYSTEM="1",
                         GIT_CONFIG_GLOBAL=os.devnull, GIT_CEILING_DIRECTORIES=str(self.base))
        env.start()
        self.addCleanup(env.stop)
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
            os.environ.pop(key, None)

    def shell(self, code, *args):
        prelude = r'''
        _OSRC_FACTORY_DIR="$1"; shift
        for mod in cleanup disk_policy disk_sweep owner_state job_state cleanup_guard; do
            f="$_OSRC_FACTORY_DIR/lib/$mod.sh"
            if [ -f "$f" ]; then . "$f" || exit 2; fi
        done
        have() { [ "$1" != gh ] && command -v "$1" >/dev/null; }
        _timeout() { shift; "$@"; }
        _mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
        _osrc_realpath() { python3 -I -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$1"; }
        _reconcile_status() { cat "$OSRC_JOBS/$1/status"; }
        _osrc_lsof_busy() { return 1; }
        _osrc_ols_tmux_live() { return 1; }
        _waited_ids() { :; }
        _osrc_disk_resume_rec() { :; }
        _fanout_dir() { echo "$OSRC_HOME/fanout/$1"; }
        _osrc_cleanup_verify_clones() { :; }
        _osrc_cleanup_state_write() { :; }
        _osrc_disk_conf() { echo 10; }
        OSRC_CLEANUP_MIN_AGE=0
        '''
        return subprocess.run(["bash", "--noprofile", "--norc", "-c", prelude + code,
                               "disk", LIB.parent, *args], cwd=self.base, check=True,
                              stdout=subprocess.PIPE, text=True).stdout.strip()

    def git(self, *args):
        return subprocess.check_output(["git", "-C", self.repo, "-c", "user.name=Test",
                                        "-c", "user.email=t@example.invalid", *args], text=True).strip()

    def lane(self):
        self.git("init", "-qb", "main")
        (self.repo / ".gitignore").write_text("target/\n.venv/\nnode_modules/\n")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "base")
        self.git("worktree", "add", "-qb", "outsourcerer/lane", str(self.wt))
        (self.job / "worktree.json").write_text(json.dumps(dict(
            path=str(self.wt), branch="outsourcerer/lane", base_sha=self.git("rev-parse", "HEAD"))))
        self.manifest = self.home / "created.jsonl"
        self.manifest.write_text(json.dumps(dict(
            kind="worktree", session="lane", repo=str(self.repo), path=str(self.wt))) + "\n")

    def test_stale_remote(self):
        self.lane()
        remote = self.base / "remote"
        self.git("init", "-q", "--bare", str(remote))
        self.git("remote", "add", "origin", str(remote))
        self.git("push", "-q", "origin", "outsourcerer/lane")
        check = '_osrc_branch_merged "$1" outsourcerer/lane && echo yes || echo no'
        self.assertEqual(self.shell(check, self.repo), "yes")
        self.assertEqual(self.shell('_timeout() { return 124; }; ' + check, self.repo), "no")
        self.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/outsourcerer/lane")
        self.git("-C", str(remote), "update-ref", "-d", "refs/heads/outsourcerer/lane")
        self.assertEqual(self.shell(check, self.repo), "no")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.assertEqual(self.shell('_timeout() { return 124; }; ' + check, self.repo), "yes")

    def test_deleted_remote_branch(self):
        """A tracking ref under another name proves nothing once the remote branch is gone."""
        self.lane()
        remote = self.base / "remote"
        self.git("init", "-q", "--bare", str(remote))
        self.git("remote", "add", "origin", str(remote))
        self.git("push", "-q", "origin", "outsourcerer/lane:refs/heads/feat")
        self.git("fetch", "-q", "origin")
        check = '_osrc_branch_merged "$1" outsourcerer/lane && echo yes || echo no'
        self.assertEqual(self.shell(check, self.repo), "yes")
        self.git("-C", str(remote), "update-ref", "-d", "refs/heads/feat")
        self.assertEqual(self.shell(check, self.repo), "no")

    def test_mount_names(self):
        tree, path = sweep.tree, Path("/Volumes/shared/proj/target")
        listing = b"/dev/disk1 on / (apfs, local)\n//h/s on /Volumes/Shared (smbfs, nodev)\n"
        answer = subprocess.CompletedProcess([], 0, listing, b"")
        with patch.object(tree.sys, "platform", "darwin"), patch.object(tree, "run", return_value=answer):
            with self.assertRaises(ValueError):
                tree.check_mounts(path)
            tree.check_mounts(path, any_type=True)
            with self.assertRaises(ValueError):
                tree.check_mounts(Path("/Volumes"), any_type=True)
            tree.check_mounts(Path("/Users/x/target"))

    def test_automatic_claim(self):
        self.lane()
        out = self.wt / "target"
        out.mkdir()
        (out / "CACHEDIR.TAG").write_bytes(sweep.discovery.SIGNATURE)
        sweep.own.claim_output(self.home, "lane", self.wt)
        found, problems = {}, sweep.discovery.Problems()
        sweep.discovery.recorded(self.home, found, problems)
        args = (self.home, out, found[out]["claim"], found, problems, {})
        for word in ("failed", "blocked", "timeout", "canceled", "done?", "wedged"):
            self.status.write_text(word)
            with self.subTest(word=word), self.assertRaises(ValueError):
                sweep.own.check_scope(*args)
        self.status.write_text("done")
        sweep.own.check_scope(*args)
        self.git("-C", str(self.wt), "commit", "-qm", "unmerged", "--allow-empty")
        with self.assertRaises(ValueError):
            sweep.own.check_scope(*args)

    def test_owners(self):
        for folder, name in (("isolated", "run"), ("fanout", "group"), ("loops", "loop")):
            record = self.home / folder / name
            record.mkdir(parents=True)
            if folder == "loops":
                (record / "state").write_text("max_turns")
            else:
                (record / "pid").write_text(str(os.getpid()))
            with self.subTest(folder=folder):
                self.assertEqual(self.shell('_osrc_owner_state "$1"', name), "live")

    def test_fanout_member(self):
        group = self.home / "fanout/group"
        group.mkdir(parents=True)
        (group / "members.tsv").write_text("lane\tmember\n")
        (group / "manifest.txt").write_text("provider=x count=1 cwd=here\n")
        self.status.write_text("running\n")
        self.assertEqual(self.shell("_osrc_owner_state group"), "live")
        self.status.write_text("done\n")
        self.assertEqual(self.shell("_osrc_owner_state group"), "done")

    def test_resumable_lane(self):
        self.lane()
        loop = self.home / "loops/lane"
        loop.parent.mkdir()
        self.job.rename(loop)
        found, problems = {}, sweep.discovery.Problems()
        sweep.discovery.recorded(self.home, found, problems)
        for word in ("max_time", "max_turns"):
            (loop / "state").write_text(word)
            with self.subTest(word=word), self.assertRaises(ValueError):
                sweep.own.verified_worktree(self.home, "lane", self.wt, found, problems, lane=True)

    def test_nested_edit(self):
        folder = self.job / "a/b"
        folder.mkdir(parents=True)
        for f in (self.job, self.status, folder.parent, folder):
            os.utime(f, (10, 10))
        (folder / "edit").touch()
        self.assertGreater(int(self.shell('_osrc_path_newest_mtime "$1"', self.job)), 10)

    def test_alias(self):
        out = self.repo / "target"
        out.mkdir()
        claims.claim(self.home, out, "build", "date:2099-01-01")
        claims.current(self.home, out, "release")
        alias = self.repo / "Target"
        if not alias.exists():
            alias.mkdir()
        with patch.object(claims, "folder", return_value=claims.folder(out)):
            claims.claim(self.home, alias, "keep", "date:2099-01-01")
        obs = sweep.Observation(self.root, out, True, "on", False)
        with patch.object(sweep, "inspect_claim", return_value=("checking", "")), self.assertRaises(ValueError):
            sweep.inspect_one(self.home, out, obs)

    def test_nested_repository(self):
        self.lane()
        for name in (".venv", "node_modules"):
            repo = self.wt / name / "src"
            self.git("init", "-q", str(repo))
            (repo / "work").write_text("keep")
            with self.subTest(name=name):
                self.assertTrue(self.shell('_osrc_wt_kept_files "$1" caches', self.wt))
            repo.rename(self.base / name)

    def test_gc(self):
        for name in ("open", "uncollected", "old"):
            folder = self.job.parent / name
            folder.mkdir()
            (folder / "status").write_text("done")
            for p in (folder / "status", folder):
                os.utime(p, (100, 100))
        owner = self.home / "owners/person"
        owner.mkdir(parents=True)
        (owner / "uncollected").touch()
        link = self.job.parent / "alias"
        link.symlink_to(self.job.parent / "open")
        self.shell('_osrc_lsof_busy() { [ "$1" = "$OSRC_JOBS/open" ]; }; cmd_gc')
        self.assertFalse((self.job.parent / "old").exists())
        for name in ("alias", "open", "uncollected"):
            with self.subTest(name=name):
                self.assertTrue((self.job.parent / name).is_dir())

    def old_job(self, name):
        folder = self.job.parent / name
        folder.mkdir()
        (folder / "status").write_text("done")
        for p in (folder / "status", folder):
            os.utime(p, (100, 100))
        return folder

    def test_gc_without_lsof(self):
        old = self.old_job("old")
        self.shell('_osrc_lsof_busy() { return 2; }; cmd_gc')
        self.assertTrue(old.exists())    # lsof is there and could not answer
        self.shell('have() { [ "$1" != lsof ]; }; _osrc_lsof_busy() { return 2; }; cmd_gc')
        self.assertFalse(old.exists())

    def test_git_bash(self):
        old, held = self.old_job("old"), self.old_job("held")
        (held / ".DO-NOT-DELETE").touch()
        link = self.job.parent / "alias"
        link.symlink_to(held)
        self.shell('OSRC_PLATFORM=windows; have() { [ "$1" != lsof ]; }; _osrc_lsof_busy() { return 2; }; cmd_gc')
        self.assertFalse(old.exists())
        self.assertTrue(held.is_dir() and link.is_symlink())
        self.shell('OSRC_PLATFORM=windows; _osrc_created_record "$1" job lane', str(held))
        self.assertEqual(json.loads((self.home / "created.jsonl").read_text())["path"], str(held))
        with self.assertRaises(subprocess.CalledProcessError):
            self.shell('OSRC_PLATFORM=windows; _osrc_cleanup_guard remove "$1" windows', str(self.repo))
        self.assertTrue(self.repo.exists())

    def test_stopped_loop_is_not_running(self):
        loop = self.home / "loops/stopped"
        loop.mkdir(parents=True)
        (loop / "state").write_text("max_turns")
        self.assertEqual(self.shell("_osrc_owner_state stopped"), "live")    # cleanup keeps its files
        self.assertEqual(self.shell("_owned_live_state stopped"), "gone")    # the hub and stop hook see no work

    @unittest.skipUnless(shutil.which("lsof"), "needs lsof")
    def test_real_lsof(self):
        body = (LIB / "cleanup.sh").read_text().split("_osrc_lsof_busy() {", 1)[1].split("\n}\n", 1)[0]
        check = "_osrc_lsof_busy() {" + body + '\n}\n_osrc_files_clear "$1" && echo clear || echo busy'
        self.assertEqual(self.shell(check, str(self.job)), "clear")
        with self.status.open():
            self.assertEqual(self.shell(check, str(self.job)), "busy")

    def test_swap(self):
        self.lane()
        folder = self.home / "tmp/lane"
        folder.mkdir(parents=True)
        victim = self.home / "tmp/victim"
        victim.mkdir()
        self.manifest.write_text(json.dumps(dict(kind="tmp", session="lane", path=str(folder))) + "\n")
        self.shell('''
        _osrc_lsof_busy() {
            if [ -f checked ]; then mv "$1" "$1.saved"; ln -s "$OSRC_HOME/tmp/victim" "$1"; else touch checked; fi
            return 1
        }
        _osrc_cleanup_apply
        ''')
        self.assertTrue(folder.is_symlink())
        self.assertTrue(victim.exists())

    def test_target_busy(self):
        self.lane()
        self.shell('_osrc_lsof_busy() { return 0; }; _cmd_cleanup_target lane 0 || :')
        self.assertTrue(self.wt.exists())

    def test_pinned_branch(self):
        self.lane()
        moved = self.git("commit-tree", "HEAD^{tree}", "-m", "moved", "-p", "HEAD")
        self.shell('''
        git() {
            command git "$@" || return 1
            if [ "$3 $4" = "worktree remove" ]; then
                command git -C "$2" update-ref refs/heads/outsourcerer/lane "$moved"
            fi
        }
        moved="$1"
        _cmd_cleanup_target lane 0 || :
        ''', moved)
        self.assertFalse(self.wt.exists())
        self.assertEqual(self.git("rev-parse", "--verify", "refs/heads/outsourcerer/lane"), moved)

    def test_apply_branch_moves(self):
        self.lane()
        self.git("worktree", "remove", str(self.wt))
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.manifest.write_text(json.dumps(dict(kind="branch", session="lane", repo=str(self.repo),
                                                path="outsourcerer/lane")) + "\n")
        moved = self.git("commit-tree", "HEAD^{tree}", "-m", "moved", "-p", "HEAD")
        self.shell('''
        moved="$1"
        git() {
            if [ "$3 $4" = "update-ref -d" ] || [ "$3 $4" = "branch -D" ]; then
                command git -C "$2" update-ref refs/heads/outsourcerer/lane "$moved"
            fi
            command git "$@"
        }
        _osrc_cleanup_apply
        ''', moved)
        self.assertEqual(self.git("rev-parse", "--verify", "refs/heads/outsourcerer/lane"), moved)

    def test_holds(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        marker = self.wt.parent / ".DO-NOT-DELETE"
        marker.touch()
        self.shell("_osrc_disk_reclaim")
        self.assertTrue(self.wt.exists())

    def test_keep_list(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        keep = self.base / ".claude/state/leftovers-keep.txt"
        keep.parent.mkdir(parents=True)
        keep.write_text(str(self.wt) + "\n")
        self.shell("_osrc_cleanup_apply")
        self.assertTrue(self.wt.exists())

    def test_claim_hold(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        claims.claim(self.home, self.wt, "keep", "date:2099-01-01")
        self.shell("_osrc_cleanup_apply")
        self.assertTrue(self.wt.exists())

    def test_linked_owner(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        saved = self.home / "saved"
        self.job.rename(saved)
        self.job.symlink_to(saved)
        self.shell("_osrc_disk_reclaim")
        self.assertTrue(self.wt.exists())

    def test_manifest_locked(self):
        manifest = self.home / "created.jsonl"
        with claims.locked(manifest):
            self.shell('_osrc_created_record "$OSRC_JOBS/lane" job lane')
            self.assertEqual(manifest.read_bytes(), b"")
        self.shell('_osrc_created_record "$OSRC_JOBS/lane" job lane')
        self.assertEqual(json.loads(manifest.read_bytes())["session"], "lane")

    def test_gc_status_age(self):
        os.utime(self.job, (100, 100))
        self.shell("cmd_gc")
        self.assertTrue(self.job.exists())

    def test_corrupt_claim(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        (claims.private(self.root) / "broken.jsonl").write_text("{")
        self.shell("_osrc_disk_reclaim")
        self.assertTrue(self.wt.exists())

    def test_shared_lock(self):
        self.lane()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        with claims.locked(claims.private(self.root) / "sweep.lock"):
            self.shell("_osrc_cleanup_apply || :")
            self.assertTrue(self.wt.exists())
            self.shell("_osrc_disk_reclaim")
            self.assertTrue(self.wt.exists())
        self.assertEqual(self.shell("_osrc_disk_reclaim"), "1")
        self.assertFalse(self.wt.exists())

    def test_lock_lifetime(self):
        code = """
import fcntl, sys
for file in sys.argv[1:]:
    with open(file, 'a') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            continue
        raise SystemExit('lock released too soon')
"""
        self.shell('''_osrc_cleanup_locked python3 -I -c "$1" "$OSRC_HOME/disk-claims/sweep.lock" "$OSRC_HOME/cleanup.log"''', code)

    def test_parent_swap(self):
        folder = self.home / "tmp/lane"
        folder.mkdir(parents=True)
        token = self.shell('_osrc_cleanup_guard pin "$1"', folder)
        folder.parent.rename(self.home / "moved")
        folder.mkdir(parents=True)
        self.assertEqual(self.shell('_osrc_cleanup_guard remove "$1" "$2" || echo kept', folder, token), "kept")
        self.assertTrue(folder.exists())
        self.assertTrue((self.home / "moved/lane").exists())

    def test_torn_manifest(self):
        (self.home / "created.jsonl").write_text('{"kind":')
        problems = sweep.discovery.Problems()
        sweep.discovery.recorded(self.home, {}, problems)
        with self.assertRaises(ValueError):
            problems.check_record(self.wt / "nested/target")

    def test_foreign_owner(self):
        info = list(self.job.stat())
        info[4] = os.getuid() + 1
        with patch.object(sys, "platform", "linux"), self.assertRaises(ValueError):
            sweep.tree.stamp(os.stat_result(info), info[2])

    def test_shared_mount(self):
        for name in ("nfs4", "cifs", "9p", "virtiofs", "fuse.sshfs"):
            row = f"1 2 0:1 / / rw - {name} host rw\n".encode()
            with self.subTest(name=name), patch.object(sys, "platform", "linux"), \
                    patch("builtins.open", mock_open(read_data=row)), self.assertRaises(ValueError):
                sweep.tree.check_mounts(self.job)

    def test_msys_off(self):
        claims.private(self.root)
        sweep.save(self.root / "sweep.on", b"disk sweep own\n")
        with patch.object(sys, "platform", "msys"):
            self.assertEqual(sweep.switch(self.root), "off")

    def test_upgrade_off(self):
        (self.home / "created.jsonl").write_text("{}\n")
        self.assertEqual(sweep.switch(self.root), "off")

    def test_tick_without_switch(self):
        (self.home / "created.jsonl").write_text("{}\n")
        # The foreground subshell enters job-control mode before detaching.
        self.shell('''
        set -T
        trap 'if [ "$BASH_COMMAND" = "set -m" ]; then touch launched; fi' DEBUG
        nohup() { :; }
        _osrc_sweep_tick
        ''')
        self.assertFalse((self.base / "launched").exists())
        claims.private(self.root)
        sweep.save(self.root / "sweep.on", b"disk sweep own\n")
        self.assertEqual(sweep.switch(self.root), "own")

    def test_background_off(self):
        claims.private(self.root)
        self.assertFalse((self.root / "sweep.on").exists())

    def test_refused_off(self):
        with patch.object(sys.stdin, "isatty", return_value=False), self.assertRaises(ValueError):
            sweep.configure(self.home, "own")
        self.assertFalse((self.root / "sweep.on").exists())


if __name__ == "__main__":
    unittest.main()
