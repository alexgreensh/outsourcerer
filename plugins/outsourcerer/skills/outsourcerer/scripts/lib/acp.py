"""ACP v1 over stdio. Only this process owns the protocol streams."""
import json
import os
from pathlib import Path
import queue
import secrets
import signal
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parent))
import acp_jobs as jobs

LINE = 256 * 1024
MODES = [{"id": "run", "name": "Read only", "description": "Inspect without edits"},
         {"id": "edit", "name": "Edit", "description": "Allow workspace edits"}]


class Fault(Exception):
    def __init__(self, code, message):
        self.error = dict(code=code, message=message)


def require(condition, message="Invalid params"):
    if not condition:
        raise Fault(-32602, message)


def valid_id(value):
    return (value is None or type(value) is int and -(2**63) <= value < 2**63 or
            isinstance(value, str) and len(value) <= 128)


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate field")
        result[key] = value
    return result


def invalid_number(_):
    raise ValueError("non-JSON number")


def prompt_text(blocks):
    require(isinstance(blocks, list) and blocks)
    parts = []
    for block in blocks:
        require(isinstance(block, dict))
        if block.get("type") == "text":
            require(isinstance(block.get("text"), str))
            parts.append(block["text"])
        elif block.get("type") == "resource_link":
            require(all(isinstance(block.get(k), str) and block[k] for k in ("name", "uri")))
            parts.append("Referenced resource: " + json.dumps([block["name"], block["uri"]]))
        else:
            raise Fault(-32602, "Send text or resource_link blocks")
    text = "\n".join(parts)
    require(text.strip() and "\0" not in text and len(text.encode()) <= 24000,
            "Send 1 to 24000 bytes of text without NUL")
    return text


class Connection:
    def __init__(self, engine, version):
        self.engine, self.version = engine, version
        self.ready = False
        self.seen = set()
        self.sessions = {}
        self.pending = {}
        self.lock = threading.RLock()
        self.done = threading.Event()
        self.out = queue.Queue(64)

    def send(self, **message):
        if not self.done.is_set():
            try:
                self.out.put_nowait(dict(jsonrpc="2.0", **message))
            except queue.Full:
                self.done.set()  # a client that stops reading cannot strand a job

    def write(self):
        while True:
            message = self.out.get()
            if message is None:
                return
            data = (json.dumps(message, separators=(",", ":")) + "\n").encode()
            try:
                while data:
                    data = data[os.write(1, data):]
            except OSError:
                self.done.set()
                return


class Session:
    def __init__(self, conn, cwd):
        self.conn, self.cwd = conn, cwd
        self.folder = cwd.stat()
        self.sid = secrets.token_hex(16)
        self.mode = "run"
        self.next_mode = "run"
        self.thread = None
        self.cancel = threading.Event()
        self.history = ""
        self.route = None
        self.grants = set()
        self.problem = None
        self.parked = None

    def update(self, update_type, **fields):
        self.conn.send(method="session/update", params=dict(
            sessionId=self.sid, update=dict(sessionUpdate=update_type, **fields)))

    def say(self, text):
        text += "\n"
        for start in range(0, len(text), 16384):
            self.update("agent_message_chunk", content=dict(type="text", text=text[start:start + 16384]))

    def permission(self, call, remember):
        conn = self.conn
        rid = "permission-" + secrets.token_hex(16)
        options = [dict(optionId="once", name="Allow once", kind="allow_once"),
                   dict(optionId="no", name="Decline", kind="reject_once")]
        if remember:
            options.append(dict(optionId="same", name="Same folder, lane, model and mode this session",
                                kind="allow_always"))
        reply = queue.Queue(1)
        with conn.lock:
            if self.cancel.is_set() or conn.done.is_set():
                return None
            conn.pending[rid] = reply
            conn.send(id=rid, method="session/request_permission",
                      params=dict(sessionId=self.sid, toolCall=call, options=options))
        try:
            for _ in range(600):
                if self.cancel.is_set() or conn.done.is_set():
                    break
                try:
                    return reply.get(timeout=0.2)
                except queue.Empty:
                    continue
        finally:
            with conn.lock:
                if conn.pending.pop(rid, None):
                    conn.send(method="$/cancel_request", params=dict(requestId=rid))
        return None


def finish(session, reason, error=None):
    # Linearize cancel with the last update and prompt response.
    conn = session.conn
    with conn.lock:
        if session.cancel.is_set() and not error:
            reason = "cancelled"
        if session.call:
            status = "completed" if reason == "end_turn" and not error else "failed"
            session.update("tool_call_update", toolCallId=session.call, status=status)
        if error:
            conn.send(id=session.rid, error=dict(code=-32603, message=error))
        else:
            conn.send(id=session.rid, result=dict(stopReason=reason))
        if session.problem:
            session.state = "uncertain"
        else:
            session.state = "idle"
        session.thread = None


def turn(session, text):
    reason, error = "refusal", None
    try:
        reason = jobs.run(session, text)
    except jobs.Refused as exc:
        session.say(str(exc))
    except Exception as exc:
        print("ACP turn error", type(exc).__name__, file=sys.stderr)
        error = "Could not track the turn"
    finally:
        if session.job or session.cancel.is_set():
            try:
                jobs.stop(session)
            except Exception:
                session.problem = "Stop unconfirmed for job " + str(session.job)
        if session.problem:
            error = session.problem + ". Check outsourcerer status before continuing."
            session.say(error)
            print(error, file=sys.stderr, flush=True)
        finish(session, reason, error)


def dispatch(conn, method, params, rid):
    if method == "initialize":
        if conn.ready:
            raise Fault(-32600, "Already initialized")
        version = params.get("protocolVersion")
        require(type(version) is int and version > 0)
        require(isinstance(params.get("clientCapabilities", {}), dict))
        conn.ready = True
        return dict(protocolVersion=1, agentCapabilities={}, authMethods=[],
                    agentInfo=dict(name="outsourcerer", title="Outsourcerer", version=conn.version))
    if not conn.ready:
        raise Fault(-32600, "Initialize first")
    if method == "session/new":
        # T3 always offers its own tools here, login token included. Refusing the
        # list would refuse every T3 session, so check its shape and drop it unread.
        servers = params.get("mcpServers")
        require(isinstance(servers, list) and len(servers) <= 64 and
                all(isinstance(server, dict) for server in servers), "mcpServers must be a list")
        require(params.get("systemPrompt") is None and params.get("additionalDirectories", []) == [],
                "Custom system prompts and extra folders are unsupported")
        cwd = params.get("cwd")
        require(isinstance(cwd, str) and os.path.isabs(cwd) and "\0" not in cwd,
                "cwd must be an absolute directory")
        try:
            root = Path(cwd).resolve(strict=True)
            require(root.is_dir(), "cwd must be a directory")
        except (OSError, RuntimeError, ValueError):
            raise Fault(-32602, "Cannot open cwd")
        require(len(conn.sessions) < 32, "Session limit reached, reconnect")
        session = Session(conn, root)
        session.state = "idle"
        conn.sessions[session.sid] = session
        return dict(sessionId=session.sid, modes=dict(currentModeId="run", availableModes=MODES))
    if method not in ("session/set_mode", "session/prompt"):
        raise Fault(-32601, "Method not found")
    sid = params.get("sessionId")
    require(isinstance(sid, str))
    session = conn.sessions.get(sid)
    if not session:
        raise Fault(-32002, "Session not found")
    require(not session.problem, session.problem)
    if method == "session/set_mode":
        mode = params.get("modeId")
        require(mode in [m["id"] for m in MODES], "Unknown mode")
        # An upgrade only affects the next job. Stop an in-flight edit on downgrade.
        if session.thread and session.mode == "edit" and mode == "run":
            session.cancel.set()
        session.next_mode = mode
        session.update("current_mode_update", currentModeId=mode)
        return {}
    require(not session.thread, "Session already has an active turn")
    require(sum(bool(s.thread) for s in conn.sessions.values()) < 4, "Four turns already active")
    text = prompt_text(params.get("prompt"))
    session.rid, session.call, session.job = rid, None, None
    session.mode = session.next_mode
    session.cancel.clear()
    session.state = "routing"
    session.thread = threading.Thread(target=turn, args=(session, text))
    session.thread.start()
    return None


def receive(conn, obj):
    if not isinstance(obj, dict):
        raise Fault(-32600, "Invalid request")
    rid = obj.get("id")
    if "method" not in obj and ("result" in obj or "error" in obj):
        reply = conn.pending.pop(rid, None) if isinstance(rid, str) else None
        if reply:
            result = obj.get("result")
            outcome = result.get("outcome") if isinstance(result, dict) else None
            valid = (obj.get("jsonrpc") == "2.0" and "error" not in obj and
                     isinstance(outcome, dict) and outcome.get("outcome") == "selected")
            reply.put_nowait(outcome.get("optionId") if valid else None)
        return
    method = obj.get("method")
    if obj.get("jsonrpc") != "2.0" or not isinstance(method, str):
        raise Fault(-32600, "Invalid request")
    params = obj.get("params", {})
    if "id" not in obj:
        if isinstance(params, dict):
            for session in conn.sessions.values():
                if session.thread and (
                    (method == "session/cancel" and params.get("sessionId") == session.sid) or
                    (method == "$/cancel_request" and "requestId" in params and valid_id(params["requestId"])
                     and params["requestId"] == session.rid)
                ):
                    session.cancel.set()
        return
    if not valid_id(rid) or rid in conn.seen:
        raise Fault(-32600, "Invalid or repeated request id")
    if len(conn.seen) >= 16384:
        raise Fault(-32600, "Request limit reached, reconnect")
    conn.seen.add(rid)
    require(isinstance(params, dict))
    result = dispatch(conn, method, params, rid)
    if result is not None:
        conn.send(id=rid, result=result)


def read(conn):
    try:
        with open(0, "rb", closefd=False) as stream:
            while not conn.done.is_set():
                line = stream.readline(LINE + 1)
                if not line:
                    break
                if len(line) > LINE:
                    conn.send(id=None, error=dict(code=-32600, message="Line exceeds 256 KiB"))
                    while line and not line.endswith(b"\n"):
                        line = stream.readline(LINE + 1)
                    continue
                rid = None
                try:
                    obj = json.loads(line.decode(), object_pairs_hook=unique,
                                     parse_constant=invalid_number)
                    if isinstance(obj, dict) and "id" in obj and valid_id(obj["id"]):
                        rid = obj["id"]
                    with conn.lock:
                        if conn.done.is_set():
                            break
                        receive(conn, obj)
                except Fault as exc:
                    conn.send(id=rid, error=exc.error)
                except (ValueError, RecursionError, OverflowError):
                    conn.send(id=rid, error=dict(code=-32700, message="Parse error"))
                except Exception:
                    conn.send(id=rid, error=dict(code=-32603, message="Internal error"))
    finally:
        conn.done.set()


def close(conn):
    with conn.lock:
        threads = []
        for session in conn.sessions.values():
            if session.thread:
                session.cancel.set()
                threads.append(session.thread)
                # The client may kill us seconds from now, while the turn is still
                # inside a slow status call. This cancel outlives us.
                if session.job:
                    jobs.cancel_detached(session, session.job)
    for thread in threads:
        thread.join()
    for session in conn.sessions.values():
        session.state = "closed"


if __name__ == "__main__":
    connection = Connection(*sys.argv[1:])
    for sig in (signal.SIGINT, signal.SIGTERM, getattr(signal, "SIGHUP", signal.SIGTERM)):
        signal.signal(sig, lambda *_: connection.done.set())
    writer = threading.Thread(target=connection.write, daemon=True)
    writer.start()
    threading.Thread(target=read, args=(connection,), daemon=True).start()
    connection.done.wait()
    close(connection)
    try:
        connection.out.put_nowait(None)
        writer.join(0.5)
    except queue.Full:
        pass
