"""Offline loopback peer. Never discovers, launches or drives a real browser."""
import base64
from contextlib import contextmanager
import copy
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
import urllib.request
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(LIB))
import drive
import drive_map
from drive_cdp import Page, endpoint

socket.getfqdn = lambda *a: "localhost"   # a reverse lookup can hang for half a minute on a macOS runner

PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
# The served page needs the same guard, in its own process.
SERVE = ("import runpy, socket; socket.getfqdn = lambda *a: 'localhost'; "
         "runpy.run_module('http.server', run_name='__main__', alter_sys=True)")
DOC = dict(start=[sys.executable, "-I", "-c", SERVE, "{port}", "--bind", "127.0.0.1"],
           entries=[dict(id="answer", what="Answer", where="Home", paths=["ui/*"],
                         steps=[["open", "/"], ["resize", 360, 780], ["wait for text", "Question"],
                                ["click", "Answer"], ["type", "Note", "Soon"], ["press", "Enter"], ["reload"]],
                         proof=[["expect text", "Sent"], ["expect visible", "Inbox"],
                                ["expect not visible", "Answer"], ["expect nothing overflows sideways"],
                                ["expect no console error"]])])


class Peer(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_frame(self, item):
        data = json.dumps(item).encode()
        size = bytes([len(data)]) if len(data) < 126 else struct.pack("!BH", 126, len(data))
        self.wfile.write(b"\x81" + size + data)

    def read_frame(self):
        header = self.rfile.read(2)
        if not header:
            return
        assert header[0] == 129 and header[1] & 128
        n = header[1] & 127
        if n >= 126:
            n = int.from_bytes(self.rfile.read(2 if n == 126 else 8), "big")
        mask = self.rfile.read(4)
        return json.loads(bytes(x ^ mask[i % 4] for i, x in enumerate(self.rfile.read(n))))

    def do_GET(self):
        if self.path == "/json/list":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps([dict(type="page", url="about:blank",
                webSocketDebuggerUrl=f"ws://127.0.0.1:{self.server.server_port}/devtools/page/fake")]).encode())
            return
        assert self.path == "/devtools/page/fake"
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        accept = base64.b64encode(hashlib.sha1(key.encode()).digest())
        self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n"
                         b"Upgrade: websocket\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        while True:
            msg = self.read_frame()
            if not msg:
                return
            m, p = msg["method"], msg["params"]
            self.server.calls.append((m, p))
            mode = self.server.mode
            reply = {}
            if m in ("Page.navigate", "Page.reload"):
                if mode == "crash":
                    return
                if mode == "hang":
                    self.rfile.read(1)
                    return
                self.send_frame(dict(method="Page.loadEventFired"))
                reply = {"loaderId": "1"}
            if m == "Runtime.evaluate":
                expr = p["expression"]
                value = {}
                if expr == "true":
                    if mode == "console":
                        self.send_frame(dict(method="Runtime.consoleAPICalled",
                                             params=dict(type="error", args=[dict(value="script failed")])))
                    value = True
                elif expr.endswith('("summary","")'):
                    value = "Answer disabled"
                elif any(expr.endswith(f'("{op}","{target}")') for op in ("hit", "click", "type")
                         for target in ("Answer", "Note")):
                    value = {"x": 42, "y": 18}
                    if mode == "covered" and expr.endswith('("hit","Answer")'):
                        value = {"problem": "Answer covered by panel"}
                elif mode and ('("' + mode + '",') in expr:
                    value = {"problem": "broken " + mode}
                reply = dict(result=dict(value=value))
            if m == "Page.captureScreenshot":
                reply = dict(data=PNG)
            self.send_frame(dict(id=msg["id"], result=reply))


@contextmanager
def peer(mode):
    with ThreadingHTTPServer(("127.0.0.1", 0), Peer) as srv:
        srv.calls, srv.mode = [], mode
        t = threading.Thread(target=srv.serve_forever, args=(.01,), daemon=True)
        t.start()
        try:
            end = time.monotonic() + 30
            port = srv.server_port
            page = Page(port, endpoint(port, end), end)
            try:
                yield srv.calls, page
            finally:
                page.sock.close()
        finally:
            srv.shutdown()
            t.join(1)


class Drive(unittest.TestCase):
    def test_phone_choices(self):
        root = LIB.parents[5]
        doc = json.loads((root / drive_map.MAP).read_text(encoding="utf-8"))
        entry, = drive_map.select(doc, ["choices-phone"], None)
        self.assertIn(["resize", 360, 780], entry["steps"])
        with tempfile.TemporaryDirectory() as folder:
            start = ["bash", str(LIB.parent / "outsourcerer.sh"), "hub", "serve", "--no-open", "--port", "{port}"]
            with drive.server(Path(folder), start, entry["seed"], time.monotonic() + 60) as (_, url, key):
                state = Path(folder) / "home/.outsourcerer"
                pid = int((state / "jobs/job-alerts/pid").read_text(encoding="utf-8"))
                self.assertNotEqual(pid, os.getpid())

                def choices(body=None):
                    request = urllib.request.Request(url + "/api/choices",
                        None if body is None else json.dumps(body).encode(), {"X-Hub-Token": key})
                    with urllib.request.urlopen(request, timeout=35) as response:
                        return json.load(response)
                view = choices()
                self.assertEqual(view["blocking"][0]["undo"], "no")
                self.assertTrue(any(len(r["choice"].split()[0]) > 80 for r in view["open"]))
                self.assertTrue(choices(dict(seen=view["token"], answered=[view["blocking"][0]["id"]], flags=[]))["ok"])
                self.assertEqual(choices()["reply"], "waiting")

    def test_mouse_keys_and_evidence(self):
        with peer("") as (calls, page):
            row = self.interact(page)
        self.assertEqual(row["result"], "passed", row)
        self.assertEqual([(p["type"], p["x"], p["y"]) for m, p in calls if m == "Input.dispatchMouseEvent"],
                         [(a, 42, 18) for a in ("mouseMoved", "mousePressed", "mouseReleased")] * 2)
        self.assertIn(("Input.insertText", {"text": "Soon"}), calls)
        self.assertEqual([p["type"] for m, p in calls if m == "Input.dispatchKeyEvent"], ["keyDown", "keyUp"])
        self.assertIn(("Page.reload", {"ignoreCache": True}), calls)
        self.assertTrue(any(m.startswith("Emulation.") and p["width"] == 360 for m, p in calls))
        self.assertEqual(Path(row["screenshot"]).read_bytes(), base64.b64decode(PNG))

    def interact(self, page, seconds=8, load=0):
        with patch.object(drive, "TEXT_SECONDS", 1), patch.object(drive, "ACT_SECONDS", 1), \
                patch.object(drive.os, "getloadavg", lambda: (load, 0, 0), create=True):
            return drive.drive_one(page, DOC["entries"][0], "http://127.0.0.1:9", "", lambda: None,
                                   time.monotonic() + seconds, Path.home())

    def test_slow_is_not_broken(self):
        with peer("covered") as (_, page):
            row = self.interact(page, .8)
        self.assertEqual(row["result"], "could_not_check", row)
        self.assertIn("Ran out of time", row["reason"])
        # Missing text on an overloaded computer proves nothing. A covered button still does.
        for mode, load, expected in (("expect text", 9999, "could_not_check"), ("expect text", 0, "failed"),
                                     ("covered", 9999, "failed")):
            with self.subTest(mode=mode, load=load), peer(mode) as (_, page):
                self.assertEqual(self.interact(page, load=load)["result"], expected)

    def test_negative_controls(self):
        for mode in ("covered", "console", "wait for text", "expect text", "expect visible",
                     "expect not visible", "expect nothing overflows sideways"):
            with self.subTest(mode=mode), peer(mode) as (calls, page):
                if mode.startswith(("expect", "wait")):
                    step = next(s for k in ("steps", "proof") for s in DOC["entries"][0][k] if s[0] == mode)
                    with self.assertRaisesRegex(drive.Failed, mode):
                        drive.perform(page, step, "", "", time.monotonic() + .3)
                    continue
                row = self.interact(page)
                self.assertEqual(row["result"], "failed")
                self.assertIn("Answer disabled", row["page"])
                self.assertTrue(Path(row["screenshot"]).exists())
                if mode == "covered":
                    self.assertIn("covered", row["reason"])
                    self.assertFalse(any(p.get("type") == "mousePressed" for m, p in calls))
                else:
                    self.assertIn("script failed", row["console"])

    def test_closed_steps_and_paths(self):
        self.assertEqual(drive_map.select(DOC, [], ["ui/a"]), DOC["entries"])
        self.assertEqual(drive_map.select(DOC, [], ["other"]), [])
        for bad in (["javascript", "alert(1)"], ["open", "//elsewhere"], ["open", "/\\elsewhere"],
                    ["shell", "whoami"], ["resize", -1, 400], ["type", "Note"]):
            doc = copy.deepcopy(DOC)
            doc["entries"][0]["steps"].append(bad)
            with self.subTest(step=bad), self.assertRaises(ValueError):
                drive_map.validate(doc)
        with self.assertRaises(ValueError):
            drive_map.select(DOC, ["missing"], None)

    def test_transport(self):
        for mode in ("hang", "crash"):
            with self.subTest(mode=mode), peer(mode) as (_, page):
                with self.assertRaises((ConnectionError, TimeoutError, socket.timeout)):
                    page.navigate(time.monotonic() + .25, "about:blank")

    def test_process_cleanup(self):
        with tempfile.TemporaryDirectory() as folder:
            env = drive.environment(Path(folder))
            self.assertNotEqual(env["HOME"], os.environ["HOME"])
            self.assertNotEqual(env["OSRC_HOME"], os.environ["OSRC_HOME"])
            self.assertEqual(env["OSRC_HUB_NO_OPEN"], "1")
            with self.assertRaises(KeyboardInterrupt):
                with drive.process([sys.executable, "-I", "-c", "import time; time.sleep(20)"], env) as proc:
                    raise KeyboardInterrupt()
            self.assertIsNotNone(proc.poll())
            # A server that already exited must not turn a finished run into an error.
            with drive.process([sys.executable, "-I", "-c", ""], env) as proc:
                time.sleep(.5)
            with self.assertRaisesRegex(RuntimeError, "Server stopped"):
                drive.alive(proc, "Server")

    def test_run_and_no_browser(self):
        @contextmanager
        def fake(folder, stop):
            with peer("") as (_, page):
                yield SimpleNamespace(poll=lambda: None), page

        with patch.object(drive, "read_map", return_value=(DOC, DOC["entries"])), \
                tempfile.TemporaryDirectory() as d:
            args = SimpleNamespace(list=False)
            with patch.object(drive, "browser", fake):
                r = drive.run(args, Path(d), "")
                self.assertEqual(r["states"], ["starting", "ready", "driving", "passed", "stopped"], r)
                self.assertFalse(list(Path(d).glob("*/scratch-*")))
            with patch.object(drive, "browser_path", side_effect=RuntimeError("No browser")):
                r = drive.run(args, Path(d), "")
                self.assertEqual(r["result"], "could_not_check")
                self.assertEqual(r["states"][-1], "stopped")

    def test_trust_brief_proof(self):
        old = os.getcwd()
        with tempfile.TemporaryDirectory() as d:
            try:
                os.chdir(d)
                self.proof_fixture()
            finally:
                os.chdir(old)

    def proof_fixture(self):
        def git(*args):
            return subprocess.check_output(["git", *args], text=True).strip()

        git("init", "-q")
        git("symbolic-ref", "HEAD", "refs/heads/base")
        git("config", "user.email", "test@example.invalid")
        git("config", "user.name", "Test")
        path = Path(drive_map.MAP)
        path.parent.mkdir()
        path.write_text(json.dumps(DOC))
        git("add", ".")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        git("checkout", "-qb", "worker")
        path.write_text(json.dumps(dict(DOC, start=["never", "{port}"])))
        Path("ui").mkdir()
        Path("ui/widget").touch()
        git("add", ".")
        git("commit", "-qm", "lane")
        args = SimpleNamespace(entries=[], changed="base")
        self.assertEqual(drive_map.read_map(args, None, {})[0], DOC)
        with self.assertRaisesRegex(ValueError, "Launch script differs"):
            drive_map.check_launcher(Path.cwd(), base, ["bash", drive_map.MAP])
        args.changed = "HEAD"
        with self.assertRaises(ValueError):
            drive_map.read_map(args, None, {})
        self.assertEqual(drive_map.read_map(args, base, {})[0], DOC)
        script = """
        set -e
        _state_lock_acquire() { :; }; _state_lock_release() { :; }   # the engine's lock; one writer here
        source "$1/proof.sh"
        source "$1/drive.sh"
        _osrc_drive_hint
        _osrc_proof_guards() { return 0; }
        _osrc_drive_proof() { echo '{"result":"failed","entries":[{"screenshot":"evidence.png"}]}'; }
        _osrc_proof_exec worker "$PWD" "$(git rev-parse HEAD)" "$2" review "manual" test
        """
        hint = subprocess.check_output(["bash", "-c", script, "fixture", str(LIB), base], text=True)
        self.assertEqual(hint.count("outsourcerer drive --list"), 1)
        record = json.loads((Path(os.environ["OSRC_HOME"]) / "proof/worker/proof.json").read_text())
        self.assertTrue(record["ok"])
        self.assertIn("drive", record)
        self.assertEqual(record["drive"]["entries"][0]["screenshot"], "evidence.png")


class Sensitivity(unittest.TestCase):
    """Run the affected assertion against one broken copy. An import error never counts."""

    def test_pilot_counts_current_map(self):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import drive_pilot
        root = drive_pilot.ROOT
        entries = json.loads((root / ".outsourcerer/product-map.json").read_text(encoding="utf-8"))["entries"]
        for rows, expected in ((entries, "no"), (entries[:-1], "unknown")):
            result = json.dumps(dict(result="passed", entries=rows))
            with patch.object(drive_pilot, "invoke", return_value=(0, result, 1)):
                self.assertEqual(drive_pilot.drive(root, {}, root), (expected, 1))

    def test_break_each_check(self):
        cases = [
            ("drive.py", '("mousePressed", "mouseReleased")', '("mousePressed",)', "mouse_keys_and_evidence"),
            ("drive.py", 'if result == point:', 'if True:', "negative_controls"),
            ("drive.py", 'and overloaded()', 'and False', "slow_is_not_broken"),
            ("drive.py", 'cut = stop - time.monotonic() < .4', 'cut = False', "slow_is_not_broken"),
            ("drive.py", 'if page.errors:', 'if False:', "negative_controls"),
            ("drive.py", 'if "problem" not in result:', 'if True:', "negative_controls"),
            ("drive_map.py", 'if op == "open" and not', 'if False and not', "closed_steps_and_paths"),
            ("drive_map.py", 'git("show", sha + ":" + MAP)', 'Path(MAP).read_text()', "trust_brief_proof"),
            ("drive_cdp.py", 'self.events.clear()', 'return', "transport"),
            ("drive.py", 'HOME=str(home),', 'HOME=os.environ["HOME"],', "process_cleanup"),
            ("drive.py", 'transition("passed")', 'transition("failed")', "run_and_no_browser"),
            ("proof.sh", "if declare -F _osrc_drive_proof", "if false && declare -F _osrc_drive_proof",
             "trust_brief_proof"),
        ]
        for file, old, new, test in cases:
            with self.subTest(change=old), tempfile.TemporaryDirectory() as d:
                root = Path(d)
                lib, tests = root / "lib", root / "tests"
                lib.mkdir()
                tests.mkdir()
                for source in [*LIB.glob("drive*.*"), LIB / "proof.sh", LIB / "lane-files.sh"]:
                    shutil.copy(source, lib)
                path = lib / file
                code = path.read_text()
                self.assertEqual(code.count(old), 1)
                path.write_text(code.replace(old, new))
                target = tests / "offline.py"
                shutil.copy(__file__, target)
                env = dict(os.environ, OSRC_HOME=str(root / "state"), HOME=str(root))
                p = subprocess.run([sys.executable, "-I", "-B", str(target), "Drive.test_" + test],
                                   capture_output=True, text=True, timeout=60, env=env)
                self.assertEqual(p.returncode, 1, p.stderr)
                self.assertIn("FAIL: test_" + test, p.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
