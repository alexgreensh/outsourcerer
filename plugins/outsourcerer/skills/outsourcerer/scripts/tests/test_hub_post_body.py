#!/usr/bin/env python3
"""test_hub_post_body.py -- a POST the hub turns away before reading its body ends the connection, so the
body is never taken for the next request. A POST it did read keeps the connection open."""
import json
import http.client
import importlib.util
import os
import socket
import sys
import tempfile
import threading
import types
import unittest

LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib")
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("hub_server", os.path.join(LIB, "hub_server.py"))
hs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hs)
TOKEN = "0123456789abcdef0123456789abcdef"
SMUGGLED = b"GET /hello?n=0123456789abcdef0123456789abcdef HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"


class PostBody(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        hub = types.SimpleNamespace(token=TOKEN, last_poll=0, assets_dir=self.tmp.name,
                                    script_hashes=lambda data=None: [], retired_key_ok=lambda k: False,
                                    write_answer=lambda body: (None, "refused"))
        self.httpd = hs.HubHTTPServer(("127.0.0.1", 0), hs.make_handler(hub))
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.stderr, sys.stderr = sys.stderr, open(os.devnull, "w")

    def tearDown(self):
        sys.stderr.close()
        sys.stderr = self.stderr
        self.httpd.shutdown()
        self.httpd.server_close()
        self.tmp.cleanup()

    def raw(self, path, headers, body):
        """Send one POST whose body looks like a request; return everything the server answers."""
        head = "POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s\r\n" % (path, self.port, "".join(h + "\r\n" for h in headers))
        out = b""
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as s:
            s.sendall(head.encode() + body)
            s.settimeout(3)
            try:
                while True:
                    d = s.recv(65536)
                    if not d:
                        return out, True
                    out += d
            except socket.timeout:
                return out, False

    def check_closed(self, path, headers, code, body=None):
        body = SMUGGLED % self.port if body is None else body
        out, closed = self.raw(path, headers + ["Content-Length: %d" % len(body)], body)
        self.assertTrue(out.startswith(b"HTTP/1.1 %d" % code), out[:80])
        self.assertEqual(out.count(b"HTTP/1.1 "), 1, "the body was answered as a request")
        self.assertIn(b"connection: close", out.lower())
        self.assertTrue(closed, "connection left open")

    def test_rejected_posts_close(self):
        self.check_closed("/api/answers", [], 403)
        self.check_closed("/api/answers", ["X-Hub-Token: " + TOKEN, "Origin: http://evil.example"], 403)
        self.check_closed("/reopen", [], 403)

    def test_oversized_body_closes_and_the_answer_arrives(self):
        self.check_closed("/api/answers", ["X-Hub-Token: " + TOKEN], 400, b"x" * (hs.ANSWER_MAX * 8))

    def test_chunked_body_closes(self):
        smuggled = SMUGGLED % self.port
        out, closed = self.raw("/api/answers", ["X-Hub-Token: " + TOKEN, "Transfer-Encoding: chunked"],
                               b"%x\r\n%s\r\n0\r\n\r\n" % (len(smuggled), smuggled))
        self.assertEqual(out.count(b"HTTP/1.1 "), 1)
        self.assertTrue(closed)

    def test_read_body_keeps_the_connection(self):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            socks = []
            for _ in range(2):
                c.request("POST", "/api/answers", b'{"a":1}', {"X-Hub-Token": TOKEN})
                r = c.getresponse()
                self.assertEqual((r.status, json.loads(r.read())),
                         (400, {"error": "refused", "reason": "Your answer could not be saved. Nothing was sent."}))
                self.assertIsNone(r.getheader("Connection"))
                socks.append(c.sock)
            self.assertIsNotNone(socks[0])
            self.assertIs(socks[0], socks[1])
        finally:
            c.close()


if __name__ == "__main__":
    unittest.main()
