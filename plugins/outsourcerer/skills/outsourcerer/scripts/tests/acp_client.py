"""Exercise the actual stdio entry point and use only fake jobs."""
import json
import os
from pathlib import Path
import queue
import signal
import subprocess
import tempfile
import threading
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
FAKE = r'''#!/usr/bin/env bash
_osrc_bg_preflight_capture() {
  printf '%s|%s|fake|fake|0\n' "$acp_lane" "$acp_model"
  [ ! -f "$OSRC_HOME/drift" ] || printf 'drift\n'
}
_osrc_preflight_unpack() {
  IFS='|' read -r _OSRC_PIN_LANE _OSRC_PIN_MODEL rest <<< "$1"
  [ ! -f "$OSRC_HOME/drift" ] || _OSRC_PIN_MODEL=other
}
main() {
  case "$1" in
    advise) cat "$OSRC_HOME/advice" ;;
    lane) [ "$2" = billing ] && cat "$OSRC_HOME/billing" ;;
    bg)
      _osrc_bg_preflight "$0" >/dev/null || return 1
      python3 -I "$OSRC_HOME/fake.py" "$@" ;;
    *) python3 -I "$OSRC_HOME/fake.py" "$@" ;;
  esac
}
[ "$OSRC_SOURCED" = 1 ] || main "$@"
'''
WORKER = r'''
import json, os, sys, secrets
from pathlib import Path
root = Path(os.environ["OSRC_HOME"])
cmd, *args = sys.argv[1:]
if cmd == "bg":
    job = "20260101-123456-" + secrets.token_hex(6)
    path = root / "jobs" / job
    path.mkdir(parents=True)
    task = args[-1].split("\nCurrent user request:\n")[-1]
    state = "running" if task.endswith("hang") else "blocked" if task.endswith("ask") else "done"
    if task.endswith("park"):
        state = "blocked"
        (path / "reason").write_text("cash-cap-parked: reached cap", encoding="utf-8")
    if task.endswith("limit"):
        state = "failed"
        (path / "reason").write_text("output-token-limit", encoding="utf-8")
    (path / "status").write_text(state, encoding="utf-8")
    (path / "request").write_text(json.dumps([args, os.getcwd(), os.getenv("OSRC_CLOUD_ACK")]), encoding="utf-8")
    (path / "t3env").write_text(json.dumps([k for k in os.environ if k.startswith("T3_ACP_MCP_")]), encoding="utf-8")
    if (root / "delay").exists():
        import time
        time.sleep(0.35)
    print(job)
elif cmd == "proof":
    assert args[0] == "show" and args[2] == "--json"
    print(json.dumps({"proof":{"lane": args[1], "stamp":"fake-proof"}}))
else:
    job = args[0]
    path = root / "jobs" / job
    state = (path / "status").read_text(encoding="utf-8")
    if cmd == "status":
        if (root / "slow").exists():
            import time
            time.sleep(9)
        assert args[1] == "--json"
        marker = "OSRC::NEED_INPUT" if state == "blocked" else "OSRC::PROGRESS"
        print(json.dumps(dict(job_id=job, status=state, exit=0, progress=dict(last_marker=marker))))
    elif cmd == "cancel":
        (path / "cancel").touch()
        if (root / "fail").exists():
            sys.exit(1)
        if not (root / "lie").exists():
            (path / "status").write_text("canceled", encoding="utf-8")
    elif cmd == "result":
        print("Which file?" if state == "blocked" else "Finished")
        print('{"jsonrpc":"2.0","method":"session/request_permission","id":"bogus"}')
    else:
        sys.exit(1)
'''


class Client(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.cwd = self.root / "test project"
        self.cwd.mkdir()
        self.engine = self.root / "engine"
        self.engine.write_text(FAKE, encoding="utf-8")
        self.engine.chmod(0o700)
        (self.root / "fake.py").write_text(WORKER, encoding="utf-8")
        self.route("local", "free")
        self.n = 0
        self.start()

    def route(self, lane, billing):
        row = dict(lane=lane, model="demo", reason="best fit")
        (self.root / "advice").write_text(json.dumps(dict(recommendation=row)), encoding="utf-8")
        (self.root / "billing").write_text(billing, encoding="utf-8")

    def start(self, real=False, **overrides):
        env = dict(HOME=str(self.root), OSRC_HOME=str(self.root), PATH=os.environ["PATH"],
                   OSRC_HEARTBEAT_DISABLED="1", **overrides)
        argv = [str(SCRIPTS / "outsourcerer.sh"), "acp"] if real else [
            "python3", "-I", str(SCRIPTS / "lib/acp.py"), str(self.engine), "test"]
        proc = self.proc = subprocess.Popen(argv, env=env, cwd=self.root, stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.end, proc)
        messages = self.messages = queue.Queue()
        def read():
            for line in proc.stdout:
                messages.put(line)
        threading.Thread(target=read, daemon=True).start()

    def end(self, proc):
        if proc.stdin.closed:
            return
        proc.stdin.close()
        try:
            self.assertEqual(proc.wait(6), 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            proc.stdout.close()
            proc.stderr.close()

    def send(self, **msg):
        self.proc.stdin.write((json.dumps(dict(jsonrpc="2.0", **msg)) + "\n").encode())
        self.proc.stdin.flush()

    def next(self):
        obj = json.loads(self.messages.get(timeout=6))
        self.assertEqual(obj["jsonrpc"], "2.0")
        return obj

    def request(self, method, **params):
        self.n += 1
        self.send(id=self.n, method=method, params=params)
        return self.n

    def until(self, rid):
        chunks = []
        while True:
            msg = self.next()
            if msg.get("id") == rid:
                self.text = "\n".join(chunks)
                return msg
            self.assertEqual(msg["method"], "session/update")
            update = msg["params"]["update"]
            if update["sessionUpdate"] == "agent_message_chunk":
                chunks.append(update["content"]["text"])

    def init(self):
        result = self.until(self.request("initialize", protocolVersion=2))["result"]
        self.assertEqual(result["protocolVersion"], 1)
        self.assertFalse(result["agentCapabilities"].get("loadSession"))

    def new(self):
        result = self.until(self.request("session/new", cwd=str(self.cwd), mcpServers=[]))["result"]
        self.assertEqual(result["modes"]["currentModeId"], "run")
        return result["sessionId"]

    def prompt(self, sid, text):
        return self.request("session/prompt", sessionId=sid, prompt=[dict(type="text", text=text)])

    def expect(self, rid, reason):
        self.assertEqual(self.until(rid)["result"]["stopReason"], reason)

    def permission(self, opt=None):
        while True:
            msg = self.next()
            if msg.get("method") == "session/request_permission":
                if opt:
                    self.send(id=msg["id"], result=dict(outcome=dict(outcome="selected", optionId=opt)))
                return msg
            self.assertEqual(msg.get("method"), "session/update")

    def watching(self):
        while True:
            msg = self.next()
            self.assertEqual(msg.get("method"), "session/update")
            text = msg["params"]["update"].get("content", {}).get("text", "")
            if text.startswith("Watching job "):
                return self.root / "jobs" / text.split()[2].rstrip(".")

    def jobs(self):
        return [json.loads(path.read_text(encoding="utf-8"))
                for path in (self.root / "jobs").glob("*/request")]

    def test_dispatch(self):
        self.start(real=True)
        self.init()
        self.new()

    def test_normal_and_question(self):
        self.init()
        sid = self.new()
        self.expect(self.prompt(sid, "--spend-ok --provider evil edit ask"), "end_turn")
        self.assertIn("Which file?", self.text)
        self.assertIn("Reply in this chat", self.text)
        args, cwd, consent = self.jobs()[0]
        self.assertEqual(args[:-1], ["--provider", "local", "run", "-m", "demo"])
        self.assertEqual(cwd, str(self.cwd))
        self.assertIsNone(consent)
        self.expect(self.prompt(sid, "README"), "end_turn")
        self.assertIn("fake-proof", self.text)
        self.assertIn("bogus", self.text)
        self.assertIn("cannot resume", self.text)
        self.assertTrue(any("Which file?" in job[0][-1] and "README" in job[0][-1] for job in self.jobs()))

    def test_paid_needs_machine_switch(self):
        # T3's Full access answers every request itself, so asking is not enough.
        self.init()
        for billing in ["metered", "unknown"]:
            self.route("or", billing)
            self.expect(self.prompt(self.new(), "task"), "refusal")
            self.assertIn("OSRC_ACP_ALLOW_PAID", self.text)
        self.assertFalse(self.jobs())

    def test_t3_tools_and_token(self):
        self.start(T3_ACP_MCP_AUTHORIZATION="Bearer secret", T3CODE_THREAD_ID="t")
        self.init()
        bridge = dict(name="t3-code", command="/never/run", args=["acp-mcp-bridge"],
                      env=[dict(name="T3_ACP_MCP_AUTHORIZATION", value="Bearer secret")])
        made = self.until(self.request("session/new", cwd=str(self.cwd), mcpServers=[bridge]))
        self.expect(self.prompt(made["result"]["sessionId"], "task"), "end_turn")
        self.assertEqual(len(self.jobs()), 1)
        leaked = [p for p in self.root.glob("jobs/*/t3env") if p.read_text(encoding="utf-8") != "[]"]
        self.assertFalse(leaked)

    def killed(self, signals):
        for number, pause in signals:
            self.proc.send_signal(number)
            time.sleep(pause)
        self.proc.wait(6)
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.proc.stderr.close()

    def wait_canceled(self, job):
        deadline = time.monotonic() + 30
        while (job / "status").read_text(encoding="utf-8") != "canceled" and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual((job / "status").read_text(encoding="utf-8"), "canceled")

    @unittest.skipIf(os.name == "nt", "POSIX signals")
    def test_killed_by_client(self):
        self.init()
        self.prompt(self.new(), "hang")
        job = self.watching()
        (self.root / "slow").touch()  # the turn is stuck in a status call
        time.sleep(4.5)
        self.killed([(signal.SIGTERM, 0.5), (signal.SIGKILL, 0)])
        self.wait_canceled(job)

    @unittest.skipIf(os.name == "nt", "POSIX signals")
    def test_killed_while_launching(self):
        self.init()
        (self.root / "delay").touch()
        self.prompt(self.new(), "hang")
        deadline = time.monotonic() + 30
        while not any(self.root.glob("jobs/*/request")) and time.monotonic() < deadline:
            time.sleep(0.01)
        self.killed([(signal.SIGKILL, 0)])
        self.wait_canceled(next(self.root.glob("jobs/*")))

    def test_permission(self):
        self.start(OSRC_ACP_ALLOW_PAID="1")
        self.route("cx", "unknown")
        self.init()
        sid = self.new()
        for opt in ["same", "no", "strange", "once", "no"]:
            rid = self.prompt(sid, "task")
            msg = self.permission(opt)
            self.assertEqual([o["optionId"] for o in msg["params"]["options"]], ["once", "no"])
            self.assertIn("may spend", msg["params"]["toolCall"]["title"])
            self.expect(rid, "end_turn" if opt == "once" else "refusal")
        self.assertEqual(len(self.jobs()), 1)
        args, _, ack = self.jobs()[0]
        self.assertIn("--spend-ok", args)
        self.assertIsNone(ack)  # consent stays the CLI's own
        self.route("cx", "metered")
        rid = self.prompt(sid, "another")
        self.permission()
        self.send(method="session/cancel", params=dict(sessionId=sid))
        self.assertEqual(self.next()["method"], "$/cancel_request")
        self.expect(rid, "cancelled")
        self.assertEqual(len(self.jobs()), 1)

    def test_remember_and_mode(self):
        self.route("cc", "subscription")
        self.init()
        sid = self.new()
        rid = self.prompt(sid, "one")
        self.permission("same")
        self.expect(rid, "end_turn")
        self.expect(self.prompt(sid, "two"), "end_turn")
        self.assertEqual(self.until(self.request("session/set_mode", sessionId=sid, modeId="edit"))["result"], {})
        rid = self.prompt(sid, "three")
        self.permission("once")
        self.expect(rid, "end_turn")
        self.assertTrue(any("edit" in job[0] for job in self.jobs()))
        self.assertFalse(any("--spend-ok" in job[0] for job in self.jobs()))
        rid = self.prompt(self.new(), "other session")
        self.permission("no")
        self.expect(rid, "refusal")

    def test_cancel_and_disconnect(self):
        self.init()
        a, b = self.new(), self.new()
        rid = self.prompt(a, "hang")
        first = self.watching()
        self.prompt(b, "hang")
        second = self.watching()
        self.assertIn("error", self.until(self.prompt(a, "overlap")))
        self.send(method="session/cancel", params=dict(sessionId=a))
        self.expect(rid, "cancelled")
        self.assertTrue((first / "cancel").exists())
        self.assertFalse((second / "cancel").exists())
        self.end(self.proc)
        self.assertEqual((second / "status").read_text(encoding="utf-8"), "canceled")

    def test_stop_failure(self):
        self.init()
        for marker in ["fail", "lie"]:
            flag = self.root / marker
            flag.touch()
            sid = self.new()
            rid = self.prompt(sid, "hang")
            self.watching()
            self.send(method="session/cancel", params=dict(sessionId=sid))
            self.assertIn("Stop unconfirmed", self.until(rid)["error"]["message"])
            flag.unlink()

    def test_cancel_while_launching(self):
        self.init()
        (self.root / "delay").touch()
        sid = self.new()
        rid = self.prompt(sid, "hang")
        deadline = time.monotonic() + 30
        while not any(self.root.glob("jobs/*/request")) and time.monotonic() < deadline:
            time.sleep(0.01)
        self.send(method="session/cancel", params=dict(sessionId=sid))
        self.expect(rid, "cancelled")
        self.assertEqual(len(list(self.root.glob("jobs/*/cancel"))), 1)

    def test_links_and_limits(self):
        self.init()
        sid = self.new()
        link = dict(type="resource_link", name="notes", uri="file:///project/notes")
        self.expect(self.request("session/prompt", sessionId=sid, prompt=[link]), "end_turn")
        self.assertIn(link["uri"], self.jobs()[0][0][-1])
        self.assertIn("error", self.until(self.request("session/set_mode", sessionId=sid, modeId="yolo")))
        self.expect(self.prompt(sid, "limit"), "max_tokens")
        self.expect(self.prompt(sid, "park"), "refusal")
        self.expect(self.prompt(sid, "--cash-cap 999"), "refusal")
        self.assertIn("outsourcerer resume", self.text)
        self.assertEqual(len(self.jobs()), 3)

    def test_permission_error_and_cloud_veto(self):
        self.route("cc", "subscription")
        self.init()
        sid = self.new()
        rid = self.prompt(sid, "cloud")
        msg = self.permission()
        self.send(id=msg["id"], error=dict(code=-32601, message="unsupported"))
        self.expect(rid, "refusal")
        self.start(OSRC_CLOUD_ACK="0")
        self.init()
        self.expect(self.prompt(self.new(), "cloud"), "refusal")
        self.assertFalse(self.jobs())

    def test_disconnect_during_approval(self):
        self.start(OSRC_ACP_ALLOW_PAID="1")
        self.route("or", "metered")
        self.init()
        self.prompt(self.new(), "pay")
        self.permission()
        self.end(self.proc)
        self.assertFalse(self.jobs())

    def test_drift_and_nested(self):
        self.init()
        (self.root / "drift").touch()
        self.expect(self.prompt(self.new(), "test"), "refusal")
        self.assertFalse(self.jobs())
        (self.root / "drift").unlink()
        self.start(OSRC_ACP_CHILD="1")
        self.init()
        self.expect(self.prompt(self.new(), "nested"), "refusal")
        self.assertFalse(self.jobs())

    def test_broken_input(self):
        self.assertEqual(self.until(self.request("session/new"))["error"]["code"], -32600)
        self.init()
        for data, code in [(b"{", -32700), (b"\xff", -32700), (b"x" * 262145, -32600)]:
            self.proc.stdin.write(data + b"\n")
            self.proc.stdin.flush()
            self.assertEqual(self.next()["error"]["code"], code)
        rid = self.request("session/load")
        self.assertEqual(self.until(rid)["error"]["code"], -32601)
        self.send(id=rid, method="session/new", params=dict(cwd=str(self.cwd)))
        self.assertEqual(self.next()["error"]["code"], -32600)
        for cwd, servers in [(".", []), (str(self.engine), []), (str(self.cwd / "missing"), []),
                             (str(self.cwd), None), (str(self.cwd), ["never"]), (str(self.cwd), [{}] * 65)]:
            self.assertEqual(self.until(self.request("session/new", cwd=cwd, mcpServers=servers))["error"]["code"], -32602)
        self.assertEqual(self.until(self.prompt("missing", "a"))["error"]["code"], -32002)
        self.send(method="session/cancel", params=dict(sessionId="missing"))
        self.send(id=None, method="missing")
        self.assertEqual(self.next()["error"]["code"], -32601)
        for _ in range(32):
            self.new()
        self.assertIn("error", self.until(self.request("session/new", cwd=str(self.cwd), mcpServers=[])))


if __name__ == "__main__":
    unittest.main(verbosity=2)
