"""Offline integration checks for land, due checks, grouped costs and model feedback."""
import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPTS / "lib"))
import survival as s
import survival_cost as cost
from survival_git import File, History

LINES = "first = 1\nsecond = 2\nthird = 3\nfourth = 4\n"


class Survival(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.getenv("OSRC_TEST_ROOT", str(SCRIPTS.parent)))
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.home = root / "home"
        self.repo = root / "repo with spaces"
        self.repo.mkdir()
        self.env = dict(HOME=str(root), OSRC_HOME=str(self.home), PATH=os.environ["PATH"],
                        GIT_AUTHOR_NAME="test", GIT_COMMITTER_NAME="test",
                        GIT_AUTHOR_EMAIL="test@example.invalid", GIT_COMMITTER_EMAIL="test@example.invalid",
                        OSRC_HEARTBEAT_DISABLED="1", OSRC_NOTIFY="0", LC_ALL="C",
                        GIT_CONFIG_NOSYSTEM="1", GIT_ALLOW_PROTOCOL="", GIT_CEILING_DIRECTORIES=str(root))
        self.git("init", "-q")
        self.git("symbolic-ref", "HEAD", "refs/heads/main")
        self.base = self.commit("existing\n", "base")
        self.start = int(time.time()) - 15 * s.DAY
        self.db = s.queue(self.home)
        self.addCleanup(self.db.close)
        self.addCleanup(patch.stopall)
        patch.dict(os.environ, OSRC_LEARN_REVERTS="0").start()

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.env, text=True).strip()

    def commit(self, content, filename="work file"):
        (self.repo / filename).write_text(content, encoding="utf-8")
        self.git("add", "--all")
        self.git("commit", "-qm", "local only")
        return self.git("rev-parse", "HEAD")

    def receipt(self, sha, base=None):
        stamp = datetime.datetime.fromtimestamp(self.start, datetime.timezone.utc)
        return dict(verdict="landed", merged_sha=sha, target_before=base or self.base,
                    ts=stamp.strftime("%Y-%m-%dT%H:%M:%SZ"), into="main")

    def land(self, sha, plan="plan", task="t1", job="job1", base=None):
        s.register(self.db, self.home, str(self.repo), plan, task, job, self.receipt(sha, base), {})

    def record(self, sha):
        return json.loads(self.db.execute("SELECT data FROM checks WHERE sha=?", (sha,)).fetchone()[0])

    def tick(self, day):
        s.tick(self.db, self.home, self.start + day * s.DAY)

    def expect(self, sha, expected, siblings=(), **kwargs):
        r = self.record(sha)
        s.check(r, str(self.repo), 14, dict.fromkeys(siblings), time.monotonic() + 4)
        self.assertEqual(expected, r["state"])
        for k, v in kwargs.items():
            self.assertEqual(v, r[k])

    def catches(self, mutation, *args, **kwargs):
        # Run the very same assertion against a deliberately broken implementation.
        with mutation, self.assertRaises(AssertionError):
            self.expect(*args, **kwargs)

    def test_kept_rename_format_and_rewrite(self):
        sha = self.commit(LINES)
        self.land(sha)
        self.expect(sha, "kept", remaining=4)
        self.catches(patch.object(History, "counts", return_value=(4, 0, 0)), sha, "kept")
        self.git("mv", "work file", "renamed")
        self.git("commit", "-qm", "rename")
        self.expect(sha, "kept", remaining=4)
        actual = History.git
        def no_rename(history, *args):
            return actual(history, *("--no-renames" if a == "-M" else a for a in args))
        self.catches(patch.object(History, "git", no_rename), sha, "kept")
        self.commit("first=1\nsecond=2\nthird=3\nfourth=4\n", "renamed")
        self.expect(sha, "kept", remaining=4)
        def exact(history, oid, mode):
            if mode == b"000000":
                return cost.Counter(), b""
            data = history.git("cat-file", "blob", oid)
            return cost.Counter(data.splitlines()), data
        self.catches(patch.object(History, "lines", exact), sha, "kept")
        self.commit(LINES.replace("third", "changed"), "renamed")
        self.expect(sha, "partly_rewritten", remaining=3, remaining_share=.75)
        self.catches(patch.object(File, "update"), sha, "partly_rewritten")
        self.commit("new\n", "renamed")
        self.expect(sha, "mostly_rewritten", rewritten=4)
        self.catches(patch.object(File, "update"), sha, "mostly_rewritten")

    def test_squash_and_rebase_use_published_range(self):
        self.git("checkout", "-qb", "topic")
        self.commit(LINES)
        self.commit("new\n", "extra")
        self.git("checkout", "-q", "main")
        self.git("merge", "--squash", "topic")
        self.git("commit", "-qm", "squashed")
        sha = self.git("rev-parse", "HEAD")
        self.land(sha)
        self.expect(sha, "kept", added=5)
        self.catches(patch.object(History, "verify", side_effect=s.Unavailable), sha, "kept")
        self.git("checkout", "-qb", "more")
        self.commit("new one\n", "one")
        self.commit("new two\n", "two")
        self.git("checkout", "-q", "main")
        base = self.commit("unrelated\n", "other")
        self.git("rebase", "main", "more")
        self.git("checkout", "-q", "main")
        self.git("merge", "--ff-only", "more")
        sha = self.git("rev-parse", "HEAD")
        self.land(sha, task="t2", job="job2", base=base)
        self.expect(sha, "kept", added=2)
        with patch.object(History, "counts", return_value=(1, 1, 0)), self.assertRaises(AssertionError):
            self.expect(sha, "kept", added=2)

    def test_named_revert_and_wrong_branch(self):
        self.git("checkout", "-qb", "worker")
        self.commit(LINES)
        self.git("checkout", "-q", "main")
        self.git("merge", "--no-ff", "-qm", "merge", "worker")
        sha = self.git("rev-parse", "HEAD")
        self.land(sha)
        self.git("revert", "-m", "1", "--no-edit", sha)
        self.git("checkout", "-q", "worker")
        self.tick(1)
        self.assertEqual("reverted", self.record(sha)["state"])
        self.assertFalse(list(self.home.glob("outcomes-*.jsonl")))
        self.catches(patch.object(History, "reverted", return_value=False), sha, "reverted")

    def test_revert_undone_before_the_check(self):
        sha = self.commit(LINES)
        self.land(sha)
        self.git("revert", "--no-edit", sha)
        self.expect(sha, "reverted")
        self.git("revert", "--no-edit", "HEAD")
        self.git("commit", "--amend", "-qm", "Put it back\n\nThis reverts commit " + self.git("rev-parse", "HEAD^") + ".")
        self.expect(sha, "kept")
        self.git("revert", "--no-edit", "HEAD")
        self.expect(sha, "reverted")

    def test_landing_outlives_its_worktree(self):
        side = self.repo.with_name("side tree")
        self.git("worktree", "add", "-q", "--detach", str(side))
        sha = self.commit(LINES)
        s.register(self.db, self.home, str(side), "plan", "t1", "job1", self.receipt(sha), {})
        self.land(sha)
        self.assertEqual(1, self.db.execute("SELECT count(*) FROM checks").fetchone()[0])
        self.git("worktree", "remove", "--force", str(side))
        self.tick(14)
        self.assertEqual("kept", self.record(sha)["state"])

    def test_an_added_image_does_not_hide_the_code(self):
        (self.repo / "logo.png").write_bytes(b"\x89PNG\0\0")
        (self.repo / "big.txt").write_text("x\n" * 1_100_000)
        sha = self.commit(LINES)
        self.land(sha)
        self.expect(sha, "kept", added=4)
        only = self.commit("same\n", "other")
        (self.repo / "two.png").write_bytes(b"\0")
        self.git("add", "--all")
        self.git("commit", "-qm", "image")
        image = self.git("rev-parse", "HEAD")
        self.land(image, task="t2", job="job2", base=only)
        self.expect(image, "unknown")

    def test_follow_up_only_credits_the_same_plan_lines(self):
        sha = self.commit(LINES)
        self.land(sha)
        next_sha = self.commit("replacement\n")
        self.land(next_sha, task="t2", job="job2", base=sha)
        self.tick(14)
        self.expect(sha, "followed_up", [next_sha], followed_up=4, rewritten=0)
        self.expect(sha, "mostly_rewritten", [], followed_up=0)
        self.catches(patch.object(History, "advance"), sha, "followed_up", [next_sha])
        self.tick(15)
        self.assertEqual("followed_up", self.record(sha)["state"])

    def test_missing_history_never_means_rewritten(self):
        sha = self.commit(LINES)
        self.land(sha)
        self.git("checkout", "-qb", "old")
        self.git("branch", "-f", "main", self.base)
        self.expect(sha, "unknown")
        self.catches(patch.object(History, "verify", return_value=self.base), sha, "unknown")
        self.git("branch", "-f", "main", sha)
        shallow = self.repo / ".git/shallow"
        shallow.write_text(self.base + "\n")
        self.expect(sha, "unknown")
        shallow.unlink()
        self.expect(sha, "kept")
        lost = "a" * 40
        self.land(lost)
        self.expect(lost, "unknown")

    def test_due_crash_clock_move_timeout_and_cancel(self):
        sha = self.commit(LINES)
        self.land(sha)
        self.tick(0)
        self.assertEqual("waiting", self.record(sha)["state"])
        with patch.object(s, "check", side_effect=RuntimeError), self.assertRaises(RuntimeError):
            self.tick(1)
        self.assertEqual("waiting", self.record(sha)["state"])
        moved = self.repo.rename(self.repo.with_name("moved"))
        self.tick(1)
        self.assertTrue(self.record(sha)["unavailable"])
        moved.rename(self.repo)
        self.tick(0)
        self.assertEqual("day_one", self.record(sha)["state"])
        with patch.object(History, "counts", side_effect=AssertionError):
            self.tick(7)
        self.assertEqual("day_seven", self.record(sha)["state"])
        self.assertNotIn("unavailable", self.record(sha))
        with patch.object(History, "git", side_effect=subprocess.TimeoutExpired("git", 1)):
            self.tick(14)
        self.assertEqual("unknown", self.record(sha)["state"])
        second = self.commit("two\n")
        self.land(second)
        s.cancel(self.db, str(self.repo), second)
        self.tick(20)
        self.assertEqual("cancelled", self.record(second)["state"])

    def test_late_check_just_once(self):
        sha = self.commit(LINES)
        self.land(sha)
        self.land(sha)
        with patch.object(s, "check", wraps=s.check) as check:
            self.tick(21)
            self.tick(21)
            self.assertEqual([14], [call.args[2] for call in check.call_args_list])
            self.assertEqual("kept", self.record(sha)["state"])
            check.reset_mock()
            broken = self.commit("later\n")
            self.land(broken, task="t2", job="job2", base=sha)
            for day in (1, 7, 14):
                self.tick(day)
            with self.assertRaises(AssertionError):
                self.assertEqual([14], [call.args[2] for call in check.call_args_list])

    def shell(self, body, **env):
        return subprocess.check_output(["bash", "-c", body, "test", str(SCRIPTS)], cwd=self.repo,
                                       text=True, env=dict(self.env, **env)).strip()

    def test_receipt_cost_export_and_feedback(self):
        sha = self.commit(LINES)
        tasks = self.home / "plans/plan/tasks"
        tasks.mkdir(parents=True)
        (tasks / "t1.json").write_text(json.dumps(dict(jobs=["bad", "job1"], attempts=2,
                                                        model="requested", prompt="private prompt")))
        (tasks / "t2.json").write_text(json.dumps(dict(review_target="t1", jobs=["review"], state="done")))
        rows = [dict(run_id=job, lane="cx", model="actual", task_class="code", repo_key="123",
                     cost_usd="0.25", weekly_pct=0.5, wall_seconds=5) for job in ("bad", "job1", "review")]
        (self.home / "ledger.jsonl").write_text("broken\n" + "".join(json.dumps(r)+"\n" for r in rows))
        self.shell('SCRIPT_DIR="$1"; . "$1/lib/survival.sh"; . "$1/lib/jq-text.sh"; . "$1/factory-land.sh"; '
                   'root="$PWD"; plan=plan; tid=t1; jid=job1; intent="{}"; '
                   '_land_record "$OSRC_HOME/evidence.json" "$RECEIPT"', RECEIPT=json.dumps(self.receipt(sha)))
        self.assertNotIn(b"private prompt", (self.home / "land/survival.sqlite").read_bytes())
        def report(*args):
            return subprocess.check_output(["bash", str(SCRIPTS / "outsourcerer.sh"), "outcomes", *args],
                                           cwd=self.repo, env=self.env, text=True)
        first = json.loads(report("--json", "--repo", ".", "--since", "16"))
        self.assertEqual(first["groups"], json.loads(self.shell(
            'SCRIPT_DIR="$1"; . "$1/lib/survival.sh"; _survival_export'))["groups"])
        self.assertIn("too few to judge", report())
        self.assertEqual([], json.loads(report("--json", "--since", "1"))["groups"])
        self.assertEqual("code", json.loads(report("--json", "--by", "kind"))["groups"][0]["name"])
        self.assertEqual("cx", json.loads(report("--json", "--by", "lane"))["groups"][0]["name"])
        item = first["changes"][0]
        self.assertEqual(("actual", .75, 15, 2, 1, 1), tuple(item[k] for k in
            ("model", "cash_usd", "wall_seconds", "attempts", "review_rounds", "failed_tries")))
        self.assertIsNone(first["groups"][0]["weekly_pct_each"])
        self.assertEqual(1.5, cost.summarize("actual", [item]*5)["weekly_pct_each"])
        self.assertIsNone(cost.cash({"cost_usd": "~0"}))
        self.git("revert", "--no-edit", sha)
        os.environ["OSRC_LEARN_REVERTS"] = "1"
        self.tick(14)
        s.teach(self.home, self.record(sha))
        records = [r for p in self.home.glob("outcomes-*.jsonl") for r in cost.read_rows(p)]
        self.assertEqual(["reverted"], [r["outcome"] for r in records])
        g = json.loads(report("--json"))["groups"][0]
        self.assertEqual((0, .75, None), (g["finished"], g["cash_usd"], g["cash_usd_each"]))
        with (self.home / "outcomes.jsonl").open("w") as f:
            for job in ("job1", "two", "three"):
                f.write(json.dumps(dict(event="outcome", outcome="passed", run_id=job, model="actual",
                                        ts=records[0]["ts"], lane="cx", task_class="code", repo_key="123"))+"\n")
        fold = '. "$1/lib/verdict.sh"; _history_fold code 123 "$OSRC_HOME"/outcomes*.jsonl | sort'
        off = self.shell(fold)
        on = self.shell(fold, OSRC_LEARN_REVERTS="1")
        self.assertNotIn("|revert", off)
        self.assertIn("|3.00|2.00|repo|revert", on)
        self.assertEqual(off.splitlines()[1], on.splitlines()[1])
        self.assertNotIn("revert", self.shell(fold.replace("code 123", "simple 123"), OSRC_LEARN_REVERTS="1"))
        score = ('. "$1/lib/advise-score.sh"; printf "%s\\n" "P|a|actual|cx|mid" "$HISTORY" | '
                 'awk -F"|" -v OFS="|" -v thr=0 "$_OSRC_VW_AWK$_OSRC_SCORE_AWK"')
        self.assertIn("N|R|actual", self.shell(score, HISTORY=on))
        self.assertNotIn("N|R|", self.shell(score, HISTORY=off))
        (self.home / "ledger.jsonl").write_text(json.dumps(rows[1])+"\n")
        self.assertIsNone(json.loads(report("--json"))["groups"][0]["cash_usd"])

    def test_infrastructure_does_not_teach(self):
        os.environ["OSRC_LEARN_REVERTS"] = "1"
        blocked = dict(event="outcome", outcome="blocked", run_id="worker", reason="provider_error")
        (self.home / "outcomes.jsonl").write_text(json.dumps(blocked)+"\n")
        s.teach(self.home, dict(job="worker", verified_worker=True, sha=self.base,
                                model="m", lane="cx", kind="code", repo_key="123"))
        self.assertFalse(list(self.home.glob("outcomes-*.jsonl")))

    def test_usage_window_reset_and_stale_meter(self):
        self.assertEqual({"one", "two"}, cost.overlapping(
            {"cx": [(1, 10, "one"), (5, 9, "two"), (10, 20, "three")], "cc": [(1, 10, "elsewhere")]}))
        body = ('. "$1/lib/survival.sh"; _osrc_meter_windows(){ printf "codexwk\\t11.5\\t123\\t%s\\n" "$AGE"; }; '
                '_survival_usage cx "$PRE" "$(date +%s)"')
        self.assertEqual(0.5, json.loads(self.shell(body, AGE="10", PRE="11 123"))["weekly_pct"])
        for age, pre in [("601", "11 123"), ("10", "11 456"), ("10", "11.5 123")]:
            self.assertNotIn("weekly_pct", json.loads(self.shell(body, AGE=age, PRE=pre)))


if __name__ == "__main__":
    unittest.main()
