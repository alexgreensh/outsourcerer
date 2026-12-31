"""Run from test_budgets.sh against a private gh stub and fake clock."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import github_budget as budget


class Allowance(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=os.environ["HOME"])
        self.addCleanup(scratch.cleanup)
        env = patch.dict(os.environ, OSRC_HOME=scratch.name)
        env.start()
        self.addCleanup(env.stop)
        self.home = Path(scratch.name)
        (self.home / "remote").mkdir()
        self.path = budget.record_path(self.home, 1)
        self.lanes = ["lane%03d" % i for i in range(100)]
        for lane in self.lanes:
            (self.home / "remote" / (lane + ".json")).write_text('{"transport":"gh"}')

    def sample(self, remaining, reset, limit=5000):
        core = dict(limit=limit, remaining=remaining, reset=reset)
        (self.home / "rate").write_text(json.dumps({"resources": {"core": core}}))

    def turn(self, lane, now, mode="turn", interval=60):
        return budget.admit(self.path, lane, mode, now, interval, 1)

    def record(self):
        return json.loads(self.path.read_text())

    def probes(self):
        return (self.home / "probes").read_text().splitlines()

    def test_hundred_watchers_in_fixed_scan_order(self):
        # Two background calls left and two minutes until reset.
        self.sample(52, 10120)
        served = []
        for now in (10000, 10060):
            served.extend(lane for lane in self.lanes if self.turn(lane, now))
        self.assertEqual(served, self.lanes[:2])
        self.assertEqual(list(self.record()["queue"]), self.lanes[2:] + self.lanes[:1])
        self.assertEqual(self.record()["remaining"], 50)
        self.assertFalse(self.turn(self.lanes[1], 10119, "follow"))
        self.assertTrue(self.turn(self.lanes[1], 10119, "interactive"))
        self.assertEqual(self.record()["remaining"], 49)
        self.assertEqual(self.probes(), ["probe"])
        self.sample(5000, 13720)
        for now in (10120, 10180):
            served.extend(lane for lane in self.lanes if self.turn(lane, now))
        self.assertEqual(served[:100], self.lanes)
        self.assertEqual(self.probes(), ["probe", "probe"])

    def test_sparse_turns_and_removed_waiter(self):
        self.sample(52, 10400)
        self.assertTrue(self.turn("one", 10000))
        self.assertFalse(self.turn(self.lanes[0], 10060))
        self.assertFalse(self.turn(self.lanes[1], 10199))
        (self.home / "remote" / "lane000.json").unlink()
        self.assertTrue(self.turn(self.lanes[1], 10200))

    def test_refresh_preserves_sparse_turn(self):
        self.sample(52, 11200)
        self.assertTrue(self.turn("lane000", 10000))
        self.sample(51, 11200)
        self.assertFalse(self.turn("lane001", 10300))
        self.assertTrue(self.turn("lane001", 10600))

    def test_corrupt_and_expired_records(self):
        self.sample(1, 12000)
        self.path.parent.mkdir()
        for junk in ("{", "[]", '{"remaining":9999}', '{"limit":"oops"}'):
            self.path.write_text(junk)
            self.assertFalse(self.turn("lane000", 10000))
            self.assertEqual(self.record()["remaining"], 1)
        self.sample(3000, 14000)
        self.assertFalse(self.turn("lane000", 10299))
        self.assertTrue(self.turn("lane000", 10300))
        self.assertEqual(self.record()["read_at"], 10300)
        self.assertEqual(len(self.probes()), 5)

    def test_stalled_probe_bounded_and_coalesced(self):
        (self.home / "hang").touch()
        started = time.monotonic()
        for lane in self.lanes[:3]:
            self.turn(lane, 10000)
        self.assertLess(time.monotonic() - started, 4)
        self.assertEqual(self.probes(), ["probe"])
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.home / "probe.pid").read_text()), 0)
        (self.home / "hang").unlink()
        self.sample(5000, 12000)
        self.assertTrue(self.turn("lane001", 10060))

    def test_outage_and_expired_sign_in_stay_visible(self):
        self.sample(4000, 13600)
        self.assertTrue(self.turn("lane000", 10000))
        with patch.object(budget, "probe", return_value=None):
            polls = [now for now in range(10300, 13600, 60) if self.turn("lane000", now)]
        self.assertGreater(len(polls), 45)   # about one try a minute, never silence
        self.assertTrue(self.turn("lane000", 13620))

    def test_outage_does_not_spend_the_reserve(self):
        self.sample(50, 13600)
        self.assertFalse(self.turn("lane000", 10000))
        with patch.object(budget, "probe", return_value=None):
            self.assertFalse(any(self.turn("lane000", now) for now in range(10300, 13500, 60)))

    def test_server_without_limits_serves_every_lane(self):
        with patch.object(budget, "gh", return_value=(1, b"", b"gh: Not Found (HTTP 404)")):
            for now in range(10000, 10300, 60):
                self.assertTrue(all(self.turn(lane, now) for lane in self.lanes[:20]))

    def test_rate_limit_reply_pauses_background_calls(self):
        self.sample(4000, 13600)
        self.assertTrue(self.turn("lane000", 10000))
        data = self.record()
        data.update(slots=0, retry=10060, next=10060, cool=10060)
        self.path.write_text(json.dumps(data))
        self.assertFalse(self.turn("lane000", 10030))
        self.assertTrue(self.turn("lane000", 10070))

    def test_identity_is_local_and_opaque(self):
        with patch.dict(os.environ, GH_TOKEN="different"):
            self.assertNotEqual(self.path, budget.record_path(self.home, 1))
        with patch.dict(os.environ, GH_HOST="example.org"):
            self.assertNotEqual(self.path, budget.record_path(self.home, 1))
        with patch.dict(os.environ, GH_TOKEN="", STUB_USER="local-login"):
            named = budget.record_path(self.home, 1)
            os.environ["STUB_USER"] = "another-login"
            self.assertNotEqual(named, budget.record_path(self.home, 1))
            self.assertRegex(named.name, r"^[0-9a-f]{64}\.json$")
        self.turn("lane000", 10000)
        self.assertNotIn("fixture-only", str(self.path) + self.path.read_text())

    def test_two_processes_one_probe_one_turn(self):
        self.sample(51, 11000)
        readers = [subprocess.Popen([sys.executable, "-I", budget.__file__, str(self.home),
                                    lane, "turn", "10000", "60", "2", "repos/o/r/commits/main"],
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                   for lane in self.lanes[:2]]
        for reader in readers:
            out, err = reader.communicate(timeout=6)
            self.assertEqual(err, b"")
            self.assertNotIn(b"fixture-only", out)
        self.assertEqual(sorted(r.returncode for r in readers), [0, budget.DEFER])
        self.assertEqual(self.probes(), ["probe"])
        self.assertEqual((self.home / "calls").read_text(), "poll\n")
        self.assertEqual(self.record()["remaining"], 50)
        self.assertEqual(len(self.record()["queue"]), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
