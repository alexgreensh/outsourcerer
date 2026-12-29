"""A local, single-page Chrome DevTools client with bounded reads and writes."""
import base64
import hashlib
import http.client
import json
import os
import re
import socket
import struct
import time
from urllib.parse import urlsplit

HOST = "127.0.0.1"
MAX = 32 * 1024 * 1024


def left(end):
    seconds = end - time.monotonic()
    if seconds <= 0:
        raise TimeoutError("Deadline reached")
    return seconds


def local_get(port, path, end):
    conn = http.client.HTTPConnection(HOST, port, timeout=min(1, left(end)))
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        return response.status, response.read(2**20)
    finally:
        conn.close()


def endpoint(port, end):
    status, data = local_get(port, "/json/list", end)
    if status == 200:
        for tab in json.loads(data):
            if tab.get("type") != "page" or tab.get("url") != "about:blank":
                continue
            u = urlsplit(tab["webSocketDebuggerUrl"])
            if (u.scheme != "ws" or u.netloc != f"{HOST}:{port}"
                    or not re.fullmatch("/devtools/page/[a-zA-Z0-9_-]+", u.path)):
                raise ValueError("Unexpected browser endpoint")
            return u.path


def frame(data, opcode=1):
    n = len(data)
    size = bytes([n | 128]) if n < 126 else (
        struct.pack("!BH", 254, n) if n < 65536 else struct.pack("!BQ", 255, n))
    mask = os.urandom(4)
    return bytes([128 | opcode]) + size + mask + bytes(v ^ mask[i % 4] for i, v in enumerate(data))


class Page:
    def __init__(self, port, path, end):
        self.seq = 0
        self.errors = []
        self.events = set()
        self.sock = socket.create_connection((HOST, port), left(end))
        try:
            key = base64.b64encode(os.urandom(16)).decode()
            self.send((f"GET {path} HTTP/1.1\r\nHost: {HOST}:{port}\r\n"
                       "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                       f"Sec-WebSocket-Key: {key}\r\n\r\n").encode(), end)
            headers = bytearray()
            while not headers.endswith(b"\r\n\r\n"):
                headers.extend(self.read(1, end))
                if len(headers) > 16384:
                    raise ValueError("Oversized handshake")
            accept = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
            fields = {k.lower(): v.strip() for k, _, v in
                      (line.partition(b":") for line in bytes(headers).splitlines()[1:])}
            if (not headers.startswith(b"HTTP/1.1 101 ")
                    or fields.get(b"sec-websocket-accept") != base64.b64encode(accept)):
                raise ValueError("Browser refused the WebSocket handshake")
            for domain in ("Page", "Runtime", "Log"):
                self.call(domain + ".enable", end)
        except BaseException:
            self.sock.close()
            raise

    def send(self, data, end):
        self.sock.settimeout(left(end))
        self.sock.sendall(data)

    def read(self, size, end):
        buf = bytearray()
        while len(buf) < size:
            self.sock.settimeout(left(end))
            part = self.sock.recv(size - len(buf))
            if not part:
                raise ConnectionError("Browser closed the connection")
            buf.extend(part)
        return bytes(buf)

    def message(self, end):
        data = bytearray()
        first = True
        while True:
            flags, n = self.read(2, end)
            op = flags & 15
            if flags & 112 or n & 128:
                raise ValueError("Unexpected WebSocket flags")
            if n >= 126:
                n = int.from_bytes(self.read(2 if n == 126 else 8, end), "big")
            if n + len(data) > MAX or (op >= 8 and n > 125):
                raise ValueError("Oversized browser response")
            part = self.read(n, end)
            if op == 8:
                raise ConnectionError("Browser closed the page")
            if op == 9:
                self.send(frame(part, 10), end)
                continue
            if op == 10:
                continue
            if op != int(first):
                raise ValueError("Unexpected WebSocket frame")
            first = False
            data.extend(part)
            if flags & 128:
                return json.loads(data)

    def receive(self, end):
        msg = self.message(end)
        name, p = msg.get("method"), msg.get("params", {})
        if name in ("Inspector.detached", "Inspector.targetCrashed", "Target.targetCrashed"):
            raise ConnectionError("Browser page crashed or detached")
        if name:
            self.events.add(name)
        error = None
        if name == "Runtime.exceptionThrown":
            d = p["exceptionDetails"]
            error = d.get("exception", {}).get("description") or d.get("text", "Uncaught exception")
        if name == "Runtime.consoleAPICalled" and p.get("type") in ("error", "assert"):
            error = " ".join(str(a.get("value", a.get("description", "?"))) for a in p["args"])
        if name == "Log.entryAdded" and p["entry"]["level"] == "error":
            error = p["entry"]["text"] + " " + p["entry"].get("url", "").split("?")[0]
        if error is not None and len(self.errors) < 5:
            self.errors.append(error[:240] or "Console error")
        return msg

    def call(self, method, end, **params):
        self.seq += 1
        self.send(frame(json.dumps(dict(id=self.seq, method=method, params=params)).encode()), end)
        while True:
            reply = self.receive(end)
            if reply.get("id") == self.seq:
                if "error" in reply:
                    raise RuntimeError(method + " " + reply["error"]["message"])
                return reply["result"]

    def navigate(self, end, url=None):
        self.events.clear()
        if url:
            info = self.call("Page.navigate", end, url=url)
            if info.get("errorText"):
                raise ConnectionError(info["errorText"])
            if not info.get("loaderId"):
                return
        else:
            self.call("Page.reload", end, ignoreCache=True)
        while "Page.loadEventFired" not in self.events:
            self.receive(end)

    def evaluate(self, expression, end):
        r = self.call("Runtime.evaluate", end, expression=expression, returnByValue=True)
        if "exceptionDetails" in r:
            raise RuntimeError("Browser could not inspect the page")
        return r["result"]["value"]

    def screenshot(self, path, end):
        result = self.call("Page.captureScreenshot", end, format="png")
        data = base64.b64decode(result["data"], validate=True)
        if not data.startswith(b"\x89PNG\r\n\x1a\n"):
            raise ValueError("Invalid browser screenshot")
        path.write_bytes(data)
        return str(path)
