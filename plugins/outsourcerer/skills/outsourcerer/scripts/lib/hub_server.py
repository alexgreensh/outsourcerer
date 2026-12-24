#!/usr/bin/env python3
"""Mission Control local server for outsourcerer hub serve.

Loopback only (127.0.0.1), Python 3 standard library only. GET / and
/assets/* are public static content (no data); every API route takes the
X-Hub-Token header.
Endpoints: GET / , GET /api/projects, GET /api/answers, POST /api/answers,
POST /api/refresh, POST /api/projects/<id>/status (Mark done / Move back). Re-exports every REFRESH_SECS seconds in a background
thread, but only while a page has polled within IDLE_SECS and only when
state under OSRC_HOME actually changed (idle dashboards cost no CPU).
"""
import argparse
import base64
import glob
import hashlib
import hmac
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import socketserver


class HubHTTPServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without the reverse-DNS lookup in server_bind. The stock bind calls
    socket.getfqdn(host), which can hang for many seconds on a macOS CI runner before the URL is
    printed (CI run 5: no URL after 24 s). The name is only used for logging; the bind address is it."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port

REFRESH_SECS = int(os.environ.get("OSRC_HUB_REFRESH_SECS") or 30)
SNAP_EXPORT_SECS = int(os.environ.get("OSRC_HUB_SNAP_SECS") or 12)   # inside a poll, which the page drops after 15 s
# A first GET /api/projects waits this long for the startup export, then answers {"starting": true}
# so the page (15 s fetch abort) keeps "Loading" and asks again instead of failing.
STARTING_WAIT = float(os.environ.get("OSRC_HUB_STARTING_WAIT") or 10)
IDLE_SECS = int(os.environ.get("OSRC_HUB_IDLE_SECS") or 300)
BUSY_SECS = 900   # exports may be crowded out or too slow this long before the page calls it a failure
_max = os.environ.get("OSRC_HUB_EXPORT_MAX") or ""   # the export's own hard limit; the server waits just past it
EXPORT_SECS = (int(_max) if _max.isdigit() and int(_max) > 0 else 600) + 30
LIMITS_SECS = max(5, int(os.environ.get("OSRC_HUB_LIMITS_SECS") or 15))
ANSWER_MAX = 16384
# Directories whose mtimes count as "state changed" for the refresh loop.
# Every tree the export reads must be here or a change under it never wakes
# a re-export (autodetach and review are included).
WATCH_DIRS = ("jobs", "hub", "owners", "remote", "autodetach", "review")
# Under hub/, only these hold user state the export reads; the rest is bookkeeping.
HUB_WATCH_SUBDIRS = ("decisions", "projects", "status", "seen")
WATCH_FILES = ("rate-limits.json",)
ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}--[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
# Project slugs, same rule as hub.sh _osrc_hub_slug_ok: no leading dot, <=128.
# Always fullmatch: re.match with "$" also accepts a trailing newline.
SLUG_RE = re.compile(r"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$")
HELLO_RE = re.compile(r"[0-9a-f]{32}")   # /hello nonce: 16 random bytes, hex
STATUS_PATH_RE = re.compile(r"^/api/projects/([^/]+)/status$")


def _write_small(path, text):
    """Atomic best-effort write of a small state file (never raises)."""
    try:
        tmp = "%s.tmp.%d" % (path, os.getpid())
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)
    except OSError:
        pass


class ExportBusy(RuntimeError):
    """Another export has the turn (exit code 75). The served copy stays good."""


class Hub:
    def __init__(self, osrc_home, engine, page_path, token):
        self.osrc_home = osrc_home
        self.engine = engine
        self.page_path = page_path
        # Vendored assets (fonts, licences) live next to the page and are the
        # only files served without a token — they are static and read-only.
        self.assets_dir = os.path.join(
            os.path.dirname(os.path.abspath(page_path)), "hub-assets")
        self.token = token
        self.answers_dir = os.path.join(osrc_home, "hub", "answers")
        os.makedirs(self.answers_dir, mode=0o700, exist_ok=True)
        # Mark done overrides go to hub/status/<slug>.json (write_status); hub export
        # merges them last, so no card write can undo a status the user set.
        self.export_file = os.path.join(osrc_home, "hub", "export.json")
        self.cache = None          # {"generated_at": int, "projects": [...]}
        self.plans_finished = 0.0
        self.cache_ts = 0.0
        self.export_error = ""
        self.export_error_at = 0   # when exports started failing (the page says "export failing since")
        self.busy_since = 0        # exports crowded out or too slow since then
        self.export_took = self.export_end = 0.0   # the last full export, finished or not: seconds it ran, when it ended
        self.inline_after = 0.0    # no export inside a page request before this time
        self.lock = threading.Lock()
        self.export_lock = threading.Lock()
        self.last_poll = time.time()
        self.last_state_mtime = -1.0
        self._scan = {}            # path -> mtime from the latest state_mtime walk
        self._prev_scan = {}       # the scan absorbed by the last export
        # Set once the first export has finished (ok or not). main() prints the URL before that
        # export runs (a slow export kept the URL back past the CI wait); data requests wait here.
        self.first_export = threading.Event()
        self.warming = False       # serving the last saved export while the startup export runs
        self.fresh_export = threading.Event()   # the startup export itself finished (warm start or not)
        # CSP hashes for the page's inline <script> blocks, computed lazily so
        # script-src can drop 'unsafe-inline'. The page file can be
        # replaced under a running server (an upgrade), so the hash is never
        # frozen at startup: GET / hashes the exact bytes it serves, other routes
        # use a cache keyed by the page's (mtime, size).
        self._hash_key = None
        self._hashes = []
        self.tab_seen = 0.0
        self.record = lambda: None   # main() sets it: put serve.json back when it is gone
        self.keys_file = os.path.join(osrc_home, "hub", "keys.json")
        self.remember_key()

    # Keys this OSRC_HOME's hubs have served, as salted SHA-256 (never the key itself), in
    # hub/keys.json (0600): [{salt, hash, current, retired_at}]. A key stops being current when a hub
    # starts with a different one; it is accepted by /reopen for KEY_TTL after that, newest KEY_KEEP only.
    # Hours, not days: a restart with a new key must soon revoke old URLs left in scrollback, shell
    # history or a shared screenshot. A tab older than this reopens with `outsourcerer mc`.
    KEY_TTL = 12 * 3600
    KEY_KEEP = 5

    @staticmethod
    def _key_hash(salt, key):
        return hashlib.sha256((salt + ":" + key).encode("utf-8", "replace")).hexdigest()

    def _load_keys(self):
        try:
            with open(self.keys_file, encoding="utf-8") as f:
                keys = json.load(f)
            return [k for k in keys if isinstance(k, dict) and k.get("salt") and k.get("hash")]
        except (OSError, ValueError):
            return []

    def _is_key(self, entry, key):
        return hmac.compare_digest(self._key_hash(entry["salt"], key), entry["hash"])

    def remember_key(self):
        now = int(time.time())
        keys = []
        for k in self._load_keys():
            if self._is_key(k, self.token):
                continue
            if k.get("current"):
                k["current"] = False
                k["retired_at"] = now
            if now - int(k.get("retired_at") or 0) < self.KEY_TTL:
                keys.append(k)
        salt = os.urandom(16).hex()
        keys = keys[-(self.KEY_KEEP - 1):] + [{"salt": salt, "hash": self._key_hash(salt, self.token), "current": True}]
        tmp = "%s.tmp.%d" % (self.keys_file, os.getpid())
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(keys, f)
            os.replace(tmp, self.keys_file)
        except OSError:
            pass

    def retired_key_ok(self, key):
        """True when <key> is a key an earlier hub served here, retired less than KEY_TTL ago."""
        if not key or len(key) > 256:
            return False
        now = int(time.time())
        for k in self._load_keys():
            if not k.get("current") and now - int(k.get("retired_at") or 0) < self.KEY_TTL and self._is_key(k, key):
                return True
        return False

    def note_tab(self):
        """A tab fetched data with the current token. The engine reads hub/tab.seen to decide
        whether work starting should pop Mission Control (lib/mc_alive.sh). Throttled to 10 s."""
        now = time.time()
        if now - self.tab_seen < 10:
            return
        self.tab_seen = now
        _write_small(os.path.join(self.osrc_home, "hub", "tab.seen"), "%d\n" % int(now))

    @staticmethod
    def _hashes_of(data):
        return [
            "sha256-" + base64.b64encode(hashlib.sha256(m.group(1)).digest()).decode()
            for m in re.finditer(rb"<script>(.*?)</script>", data, re.S)
        ]

    def script_hashes(self, data=None):
        # data given: hash exactly those bytes (the response being sent). Otherwise
        # read page_path, cached on (mtime, size) so an upgraded page never keeps
        # serving the startup hash — a stale hash makes the browser block the
        # inline script and the page hangs on 'Loading your projects'.
        if data is not None:
            return self._hashes_of(data)
        try:
            st = os.stat(self.page_path)
            key = (st.st_mtime_ns, st.st_size)
        except OSError:
            return []
        if self._hash_key == key:
            return self._hashes
        try:
            with open(self.page_path, "rb") as f:
                page = f.read()
        except OSError:
            return []
        self._hash_key = key
        self._hashes = self._hashes_of(page)
        return self._hashes

    def state_mtime(self):
        # Newest mtime anywhere state can live; cheap walk, no file reads. The per-path
        # map is kept so a later change can be attributed to a single project (incremental
        # merge in _projects_snapshot) instead of paying for a full export every edit.
        best = 0.0
        scan = {}
        for name in WATCH_FILES:
            p = os.path.join(self.osrc_home, name)
            try:
                scan[p] = os.path.getmtime(p)
                best = max(best, scan[p])
            except OSError:
                pass
        for sub in WATCH_DIRS:
            root = os.path.join(self.osrc_home, sub)
            for dirpath, dirnames, filenames in os.walk(root):
                if dirpath == root and sub == "hub":
                    # Everything else under hub/ is export/server bookkeeping (caches,
                    # titles, probes, token, export.json); their writes must not wake
                    # another export or an export would chain forever.
                    dirnames[:] = [d for d in dirnames if d in HUB_WATCH_SUBDIRS]
                for n in filenames:
                    if sub == "hub" and dirpath == root:
                        continue
                    p = os.path.join(dirpath, n)
                    try:
                        scan[p] = os.path.getmtime(p)
                        best = max(best, scan[p])
                    except OSError:
                        continue
        self._scan = scan
        return best

    _IGNORE = 0   # _slug_for_path sentinel: our own bookkeeping, never blocks a merge

    def _slug_for_path(self, path):
        # The project a changed state file belongs to, _IGNORE for server-written
        # bookkeeping (caches, token, answers, the export file itself), None when the
        # path can't be attributed (forces a full export).
        rel = os.path.relpath(path, self.osrc_home)
        parts = rel.split(os.sep)
        if len(parts) < 2:
            return self._IGNORE
        if parts[0] == "hub":
            if parts[1] in ("decisions", "projects", "status") and len(parts) == 3 \
                    and parts[2].endswith(".json"):
                slug = parts[2][:-5]
                return slug if SLUG_RE.fullmatch(slug) else None
            if parts[1] == "seen" and len(parts) >= 3:
                slug = parts[2]
                return slug if SLUG_RE.fullmatch(slug) else None
            return self._IGNORE   # hub/cache, titles-v4, answers, token, export.json
        if parts[0] == "owners":
            if len(parts) < 3:
                return None       # a slug dir itself appeared or vanished
            slug = parts[1]
            return slug if SLUG_RE.fullmatch(slug) else None
        if parts[0] in ("jobs", "remote", "autodetach", "review"):
            lane = parts[1]
            for owner in glob.glob(os.path.join(self.osrc_home, "owners", "*", lane)):
                slug = os.path.basename(os.path.dirname(owner))
                if SLUG_RE.fullmatch(slug):
                    return slug
            return self._IGNORE   # lane no project claims: nothing to merge into
        return None               # WATCH_FILES and anything unexpected

    def _single_changed_slug(self):
        # One slug when every changed path since the last absorbed scan belongs to the
        # same project (and that project is in the served list), else None.
        slugs = set()
        prev = self._prev_scan
        scan = self._scan
        for p, m in scan.items():
            if prev.get(p) != m:
                s = self._slug_for_path(p)
                if s is self._IGNORE:
                    continue
                if s is None:
                    return None
                slugs.add(s)
        for p in prev:
            if p not in scan:
                s = self._slug_for_path(p)
                if s is self._IGNORE:
                    continue
                if s is None:
                    return None
                slugs.add(s)
        if len(slugs) != 1:
            return None
        slug = slugs.pop()
        with self.lock:
            cached = self.cache
        # A card that merges several sessions (one project) is rebuilt by a full export only:
        # a one-session export would drop the other sessions' lanes from it.
        ids = {p.get("id") for p in cached.get("projects", [])
               if len(p.get("members") or []) < 2} if cached else set()
        return slug if slug in ids else None

    def _engine_export(self, args, timeout, patient=False, **extra):
        env = dict(os.environ, OSRC_HOME=self.osrc_home, **extra)
        env.setdefault("OSRC_HUB_FAST", "1")   # settled-project cache + stale-while-revalidate limits (hub-perf.sh)
        # A background refresh steps aside early for another export: the time left is for its own run.
        if not patient:
            env.setdefault("OSRC_HUB_EXPORT_WAIT", str(max(3, min(60, int(timeout // 5)))))
        env["OSRC_HUB_CALLER_PID"] = str(os.getpid())   # this server dies: its export ends with it
        try:
            proc = subprocess.run([self.engine, "hub", "export"] + args, capture_output=True, encoding="utf-8",
                                  errors="replace", timeout=timeout, env=env)
        except subprocess.TimeoutExpired:
            raise ExportBusy("an export did not finish within %d s" % timeout) from None
        if proc.returncode != 0:
            msg = (proc.stderr or proc.stdout or "export failed").strip()[:300]
            raise (ExportBusy if proc.returncode == 75 else RuntimeError)(msg)
        return proc.stdout

    def _merge_project_export(self, slug, timeout):
        # Rebuild just this project and splice it into the served snapshot. The periodic
        # refresh loop still runs full exports, so a merged doc self-corrects (e.g. a
        # project that dropped out of the visible list) within REFRESH_SECS + 10.
        doc = json.loads(self._engine_export(["--project", slug], timeout))
        if not isinstance(doc, dict) or not isinstance(doc.get("projects"), list):
            raise RuntimeError("export output is not a SCHEMA document")
        pj = doc["projects"][0] if doc["projects"] else None
        if isinstance(pj, dict):   # only this project is new; the doc keeps the age of the rest
            pj = dict(pj, generated_at=int(time.time()))
        with self.lock:
            data = dict(self.cache)
            projects = [pj if isinstance(pj, dict) and p.get("id") == slug else p
                        for p in data.get("projects", [])]
            if pj is None:
                projects = [p for p in data.get("projects", []) if p.get("id") != slug]
            data["projects"] = projects
        data["exported_at"] = int(time.time())
        data = self._with_status(data)
        self._safe_write("", "export.json", data)
        with self.lock:
            self.cache = data   # one project only: a failing full export stays failing, and stays due
        self.last_state_mtime = self.state_mtime()
        self._prev_scan = self._scan
        return data

    def run_export(self, timeout=EXPORT_SECS, force=False, check_plans=False):
        requested = time.monotonic()
        deadline = requested + timeout
        if check_plans and not self.fresh_export.wait(timeout):
            raise ExportBusy("the first export is still running")
        if not self.export_lock.acquire(timeout=max(0, deadline - time.monotonic())):
            raise ExportBusy("another export is still running")
        try:
            if check_plans and self.plans_finished >= requested:
                return self.cache
            timeout = deadline - time.monotonic()   # one limit for the wait and the export
            if timeout <= 0:
                raise ExportBusy("another export took all the time there was")
            began = time.monotonic()
            try:
                data = self._export(timeout, force, check_plans)
            finally:
                self.export_end = time.monotonic()
                if not check_plans:   # a plans check also asks every plan's meter: no measure of an export
                    self.export_took = self.export_end - began
            if check_plans:
                self.plans_finished = time.monotonic()
            return data
        finally:
            self.export_lock.release()

    def _export(self, timeout, force, check_plans):
        env = {"OSRC_HUB_REFRESH": "1"} if force else {}
        if check_plans:
            env.update(OSRC_HUB_CHECK_PLANS="1", OSRC_PROBE_SYNC="1", OSRC_PROBE_TTL="0",
                       OSRC_PROBE_TTL_CODEX="0", OSRC_PROBE_TTL_AGY="0",
                       OSRC_PROBE_TTL_DEVIN="0", OSRC_PROBE_TTL_DROID="0")
        data = json.loads(self._engine_export([], timeout, patient=check_plans, **env))
        if not isinstance(data, dict) or "projects" not in data:
            raise RuntimeError("export output is not a SCHEMA document")
        data["exported_at"] = int(time.time())
        data = self._with_status(data)
        self._safe_write("", "export.json", data)
        with self.lock:
            self.cache = data
            self.cache_ts = time.time()
            was, self.export_error, self.export_error_at, self.busy_since = self.export_error, "", 0, 0
        if was:
            print("hub: export works again", file=sys.stderr, flush=True)
        self.last_state_mtime = self.state_mtime()
        self._prev_scan = self._scan
        return data

    def refresh_loop(self):
        while True:
            self.record()   # a second hub that stopped may have taken this one's serve.json with it
            try:
                # A slow export (a large fleet, a loaded machine) rests twice as long as it ran, 10 min at most.
                rested = time.monotonic() - self.export_end >= min(600, 2 * self.export_took)
                if time.time() - self.last_poll > IDLE_SECS:
                    self.busy_since = 0   # nobody watches: the next crowded spell is counted from its own start
                elif rested and (self.state_mtime() != self.last_state_mtime or time.time() - self.cache_ts > REFRESH_SECS + 10):
                    self.run_export()
            except Exception as e:  # keep serving last good cache; surface the error
                self.note_error(e)
            time.sleep(REFRESH_SECS)

    def limits_loop(self):
        # Plans move on their own clocks; a full export is too slow to carry them. While a tab is
        # watching, re-read only the plans card and splice it into the served document.
        while True:
            time.sleep(LIMITS_SECS)
            try:
                if time.time() - self.last_poll > IDLE_SECS or not self.first_export.is_set():
                    continue
                # Never beside an export: one engine at a time. A running export carries the plans itself.
                if not self.export_lock.acquire(blocking=False):
                    continue
                try:
                    env = dict(os.environ, OSRC_HOME=self.osrc_home, OSRC_HUB_FAST="1")
                    proc = subprocess.run([self.engine, "hub", "limits"], capture_output=True, encoding="utf-8",
                                          errors="replace", timeout=60, env=env)
                finally:
                    self.export_lock.release()
                if proc.returncode != 0:
                    continue
                doc = json.loads(proc.stdout)
                rows = doc.get("limits") if isinstance(doc, dict) else None
                if not isinstance(rows, list):
                    continue
                with self.lock:
                    if self.cache is not None and self.cache.get("limits") != rows:
                        self.cache = dict(self.cache, limits=rows)
            except Exception:
                pass   # the full export still carries the plans; this loop only makes them sooner

    def note_error(self, e):
        """Record a failed export; returns what the page should say about it ("" for nothing)."""
        with self.lock:
            msg, seen = str(e)[:300], self.export_error
            if isinstance(e, ExportBusy) and self.cache is not None:
                self.busy_since = self.busy_since or time.time()
                if time.time() - self.busy_since < BUSY_SECS:
                    return seen
            self.export_error = msg
            self.export_error_at = self.export_error_at or int(time.time())
        if msg != seen:   # once per reason, not once per try
            print("hub: export failing: " + msg, file=sys.stderr, flush=True)
        return msg

    def load_saved(self):
        """Warm start: serve the last export.json this hub wrote while the first export runs, so a
        restart never shows an endless "Loading" (a cold export took about a minute, 0.16.3)."""
        try:
            if os.path.islink(self.export_file) or not os.path.isfile(self.export_file) \
                    or os.path.getsize(self.export_file) > 16 * 1024 * 1024:
                return False
            with open(self.export_file, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError):
            return False
        if not isinstance(data, dict) or not isinstance(data.get("projects"), list):
            return False
        with self.lock:
            self.cache = data
            self.cache_ts = time.time()
            self.warming = True
        return True

    def _with_status(self, data):
        # A warm snapshot can predate a saved click, including after a failed export.
        projects = []
        for project in data.get("projects", []):
            slug = project.get("id")
            if isinstance(slug, str) and SLUG_RE.fullmatch(slug):
                rec = self._read_project_file("status", slug)
                if rec.get("shippedBy") == "user":
                    project = dict(project, **{k: rec[k] for k in
                                   ("shippedAt", "shippedBy", "prevStatus") if k in rec})
                    project["status"] = "shipped"
                elif rec.get("restoredBy") == "user" and project.get("status") == "shipped":
                    card = self._read_card(slug)
                    same_card = ("cardStatus" in rec and card.get("status") == rec["cardStatus"]
                                 and card.get("shippedAt") == rec.get("cardShippedAt"))
                    if same_card or (project.get("shippedBy") == "user" and card.get("status") != "shipped"):
                        status = card.get("status")
                        if not status or status == "shipped":
                            status = rec.get("prevStatus") or "building"
                        project = dict(project, status=status)
                        for key in ("shippedBy", "shippedAt", "prevStatus"):
                            project.pop(key, None)
            projects.append(project)
        return dict(data, projects=projects)

    def projects_payload(self):
        data, error = self._projects_snapshot()
        return self._with_status(data), error

    def _projects_snapshot(self):
        self.first_export.wait(timeout=95)   # the startup export, not a second one racing it
        with self.lock:
            cached = self.cache
        if cached is not None:
            # A state change since the last export re-exports inline: per-project caches make it an
            # incremental export, so a card/decision edit lands in seconds, not on the poll tick.
            # Where exports take longer than a request may wait, the refresh loop alone brings the news.
            if not self.export_lock.locked() and time.time() >= self.inline_after and self.state_mtime() != self.last_state_mtime:
                try:
                    slug = self._single_changed_slug()
                    if slug is None and self.export_took > SNAP_EXPORT_SECS:
                        return cached, self.export_error
                    if slug is not None:
                        return self._merge_project_export(slug, timeout=SNAP_EXPORT_SECS), ""
                    return self.run_export(timeout=SNAP_EXPORT_SECS), ""
                except Exception as e:
                    if isinstance(e, ExportBusy):
                        self.inline_after = time.time() + 120
                    said = self.note_error(e)
                    with self.lock:
                        return self.cache, said
            return cached, self.export_error
        try:
            return self.run_export(), ""
        except Exception as e:
            said = self.note_error(e)
            with self.lock:
                if self.cache is not None:
                    return self.cache, said
            return {"generated_at": int(time.time()), "projects": []}, str(e)[:300]

    def answers(self):
        out = {}
        try:
            names = os.listdir(self.answers_dir)
        except OSError:
            return out
        for n in names:
            if not n.endswith(".json"):
                continue
            try:
                with open(os.path.join(self.answers_dir, n), encoding="utf-8") as f:
                    out[n[:-5]] = json.load(f)
            except Exception:
                continue
        return out

    def write_answer(self, body):
        if not isinstance(body, dict):
            return None, "body must be a JSON object"
        aid = body.get("id")
        if not isinstance(aid, str) or not ID_RE.fullmatch(aid):
            return None, "bad answer id"
        choice, note = ("" if body.get(k) is None else body[k] for k in ("choice", "note"))
        # The page offers "your own answer" in the note, so a note alone is a full
        # answer (a typed-only answer used to 400 and vanish). One of the two
        # must carry text.
        if not isinstance(choice, str) or len(choice) > 4000:
            return None, "bad choice"
        if not isinstance(note, str) or len(note) > 4000:
            return None, "bad note"
        if not choice.strip() and not note.strip():
            return None, "empty answer"
        rec = {
            "project": str(body.get("project") or "")[:200],
            "decision": str(body.get("decision") or "")[:200],
            "question": str(body.get("question") or "")[:2000],
            "choice": choice.strip()[:4000],
            "note": note.strip()[:4000],
            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        try:
            self._safe_write("answers", aid + ".json", rec)
        except OSError as e:
            return None, "cannot write answer: %s" % str(e)[:200]
        return rec, None

    # ---- symlink-safe writes ----------------------------------------------------------------
    # Every file the server writes lives in <osrc_home>/hub[/<sub>]. A planted symlink (the
    # folder, the target, or a guessable temp name) must never redirect a write: the folder
    # must resolve to exactly where it should be, the temp file is created exclusively with
    # a random name (mkstemp, mode 600), and a symlinked target is refused.
    def _safe_dir(self, sub):
        parts = ("hub", sub) if sub else ("hub",)
        d = os.path.join(self.osrc_home, *parts)
        want = os.path.join(os.path.realpath(self.osrc_home), *parts)
        os.makedirs(d, mode=0o700, exist_ok=True)
        if os.path.islink(d) or os.path.realpath(d) != want:
            raise OSError("refusing %s: it is a symlink or resolves outside OSRC_HOME" % d)
        os.chmod(d, 0o700)
        return d

    def _safe_write(self, sub, name, obj):
        d = self._safe_dir(sub)
        path = os.path.join(d, name)
        if os.path.islink(path):
            raise FileExistsError("refusing %s: it is a symlink" % path)
        fd, tmp = tempfile.mkstemp(dir=d, prefix="." + name + ".", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(obj, f)
            os.replace(tmp, path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return path

    def write_status(self, slug, body):
        """POST /api/projects/<slug>/status {status: "shipped"|"restore"}.

        Returns (http_code, payload). The slug must match SLUG_RE AND name a
        project in the current export, so a request can never create a file
        for something that does not exist."""
        if not SLUG_RE.fullmatch(slug or ""):
            return 400, {"error": "bad project id"}
        if not isinstance(body, dict) or body.get("status") not in ("shipped", "restore"):
            return 400, {"error": "status must be shipped or restore"}
        payload, _err = self.projects_payload()
        cur = next((p for p in payload.get("projects", [])
                    if isinstance(p, dict) and p.get("id") == slug), None)
        if cur is None:
            return 404, {"error": "no such project"}
        now = time.time()
        iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
        prev = cur.get("prevStatus") if cur.get("status") == "shipped" else cur.get("status")
        if not prev or prev == "shipped":
            prev = "building"
        if body["status"] == "shipped":
            rec = {"status": "shipped", "shippedAt": iso, "shippedBy": "user",
                   "prevStatus": prev}
        else:
            # Move back: remember what the card said about shipping at
            # click time. The restore holds through any number of card rewrites
            # (orchestrators rewrite the whole card to bump pct or the stamp) and
            # yields only when the card says something new about shipping: a
            # different status or shippedAt than it had when the user clicked.
            card = self._read_card(slug)
            rec = {"restoredBy": "user", "restoredAt": iso, "prevStatus": prev,
                   "cardStatus": card.get("status"), "cardShippedAt": card.get("shippedAt")}
        try:
            self._safe_write("status", slug + ".json", rec)
        except OSError as e:
            return 409, {"error": str(e)[:300]}
        proj = self._with_status({"projects": [cur]})["projects"][0]
        return 200, {"ok": True, "override": rec, "project": proj}

    def _read_card(self, slug):
        return self._read_project_file("projects", slug)

    def _read_project_file(self, folder, slug):
        directory = os.path.join(self.osrc_home, "hub", folder)
        path = os.path.join(directory, slug + ".json")
        try:
            if os.path.islink(directory) or os.path.islink(path):
                return {}
            with open(path, encoding="utf-8", opener=lambda p, flags:
                      os.open(p, flags | os.O_NONBLOCK | os.O_NOFOLLOW)) as f:
                if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                    return {}
                card = json.load(f)
            return card if isinstance(card, dict) else {}
        except (OSError, ValueError):
            return {}


def make_handler(hub):
    class Handler(BaseHTTPRequestHandler):
        server_version = "outsourcerer-hub/1"
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            # Never log the token: strip the WHOLE query string off the request
            # line (a %-encoded key would dodge a literal 't=' scrub).
            line = re.sub(r"\?\S*", "", fmt % args)
            sys.stderr.write("[hub] %s\n" % line)

        def _host_ok(self):
            # Exact host:port match, lower-cased first: "LOCALHOST" passes, a
            # missing port or a userinfo trick ("127.0.0.1:P@evil") does not.
            host = (self.headers.get("Host") or "").split(",")[0].strip().lower()
            port = self.server.server_address[1]
            return host in ("127.0.0.1:%d" % port, "localhost:%d" % port, "[::1]:%d" % port)

        def _token_ok(self):
            # X-Hub-Token is the only credential, and it only guards data
            # routes. GET / and /assets/* are static and carry no state, so
            # they need none — which is what keeps a reload working after the
            # page strips ?t= from the address bar. ?t= itself
            # is read by the page's own script into sessionStorage; the server
            # never reads it, so a token never sits in an API URL or a log
            # line. No cookie exists.
            t = self.headers.get("X-Hub-Token", "")
            # compare_digest needs bytes on both sides; a non-ASCII token must not raise.
            return hmac.compare_digest(t.encode("utf-8", "replace"), hub.token.encode("utf-8"))

        def _post_origin_ok(self):
            # A browser POST must come from this server's own page. Origin is the
            # strong signal; Sec-Fetch-Site catches browsers that omit it. Absent
            # headers pass: non-browser clients send neither and the token gates.
            origin = (self.headers.get("Origin") or "").strip().lower()
            port = self.server.server_address[1]
            if origin and origin not in ("http://127.0.0.1:%d" % port,
                                         "http://localhost:%d" % port,
                                         "http://[::1]:%d" % port):
                return False
            sfs = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
            return not sfs or sfs in ("same-origin", "none")

        def _sec_headers(self, hashes=None):
            # Strict CSP: everything the page loads comes from this server.
            # The inline script is whitelisted by hash rather than
            # 'unsafe-inline'; inline style stays allowed
            # because style attributes pepper the markup and hashes cannot
            # cover those. Nothing remote is reachable regardless.
            if hashes is None:
                hashes = hub.script_hashes()
            script_src = "script-src 'self'"
            if hashes:
                script_src += " " + " ".join("'%s'" % h for h in hashes)
            self.send_header(
                "Content-Security-Policy",
                "default-src 'self'; %s; "
                "style-src 'self' 'unsafe-inline'; font-src 'self'; "
                "img-src 'self' data:; connect-src 'self'; "
                "object-src 'none'; frame-ancestors 'none'; base-uri 'none'" % script_src)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")

        def parse_request(self):
            # A body no route read must not be taken for the next request on this connection.
            ok = super().parse_request()
            self._unread = ok and ("Transfer-Encoding" in self.headers or any(
                v.strip() != "0" for v in self.headers.get_all("Content-Length") or ()))
            return ok

        def _send(self, data, ctype, code=200, hashes=None):
            self.send_response(code)
            self._sec_headers(hashes)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            if self._unread: self.send_header("Connection", "close")   # also ends the connection here
            self.end_headers()
            self.wfile.write(data)
            if self._unread:
                try:   # take in what is still arriving: closing on it would reset the answer away
                    self.connection.settimeout(1)
                    self.rfile.read(ANSWER_MAX * 64)
                except OSError: pass

        def _send_json(self, obj, code=200):
            self._send(json.dumps(obj).encode(), "application/json", code)

        def _send_asset(self, path):
            # /assets/<name> serves the vendored hub-assets directory only:
            # realpath containment + a small extension allowlist, so no
            # traversal and no engine/source files ever leave through it.
            base = os.path.realpath(hub.assets_dir)
            rel = urllib.parse.unquote(path[len("/assets/"):])
            full = os.path.realpath(os.path.join(base, rel))
            ext = os.path.splitext(full)[1].lstrip(".").lower()
            ctype = {"woff2": "font/woff2",
                     "js": "text/javascript; charset=utf-8",
                     "css": "text/css; charset=utf-8",
                     "txt": "text/plain; charset=utf-8"}.get(ext)
            if (not ctype or full == base
                    or not full.startswith(base + os.sep)
                    or not os.path.isfile(full)):
                return self._send_json({"error": "not found"}, 404)
            with open(full, "rb") as f:
                self._send(f.read(), ctype)

        def _deny(self):
            self._send_json({"error": "forbidden"}, 403)

        REOPEN_DENIED = {"error": "unknown key",
                         "text": "This tab's key is not one this Mission Control issued. Run outsourcerer mc to open the current one."}

        def _reopen(self):
            # POST /reopen with X-Hub-Old-Token: a tab holding a key an earlier hub here served (and
            # retired within KEY_TTL, 12 h) gets the current page URL. A browser POST from this server's own
            # page only (Origin or Sec-Fetch-Site must say so: curl and scripts send neither), loopback Host
            # (do_POST). A script with no old key, or an unknown one, gets 403 and nothing else.
            if not hub.retired_key_ok((self.headers.get("X-Hub-Old-Token") or "").strip()):
                return self._send_json(self.REOPEN_DENIED, 403)
            self._send_json({"url": "/?t=" + urllib.parse.quote(hub.token)})

        def do_GET(self):
            if not self._host_ok():
                return self._deny()
            u = urllib.parse.urlparse(self.path)
            path = u.path
            if path == "/reopen":
                return self._send_json(self.REOPEN_DENIED, 403)   # POST with the old key only
            if path == "/hello":
                # Identity without the token: HMAC(token, "osrc-hub-hello:" + nonce). `mc` checks it before
                # it reuses a hub, so a process that took a probed port never receives the token.
                n = urllib.parse.parse_qs(u.query).get("n", [""])[0]
                if not HELLO_RE.fullmatch(n):
                    return self._send_json({"error": "bad nonce"}, 400)
                return self._send_json({"proof": hmac.new(hub.token.encode("utf-8"), ("osrc-hub-hello:" + n).encode(),
                                                          hashlib.sha256).hexdigest()})
            if path.startswith("/assets/"):
                # A font fetch means a page is open — count it as a poll so the
                # idle timer reflects real use.
                hub.last_poll = time.time()
                return self._send_asset(path)
            if path in ("/", "/index.html"):
                # The page is a static shell with no data, same as the fonts:
                # served without the token so a reload (which stripped ?t=)
                # and a bare URL still render. With no token the page itself
                # says to open the link `hub serve` printed; the API behind
                # it stays header-token only.
                hub.last_poll = time.time()
                try:
                    with open(hub.page_path, "rb") as f:
                        data = f.read()
                except OSError:
                    return self._send_json({"error": "page missing"}, 500)
                # Hash the exact bytes about to be served: an upgraded page file
                # must never keep the hash it had at server start.
                return self._send(data, "text/html; charset=utf-8", hashes=hub.script_hashes(data))
            if not self._token_ok():
                return self._deny()
            hub.last_poll = time.time()
            hub.note_tab()
            if path == "/api/projects":
                if not hub.first_export.wait(timeout=STARTING_WAIT):
                    return self._send_json({"generated_at": int(time.time()), "projects": [], "starting": True})
                payload, err = hub.projects_payload()
                if err:   # the page reads both: "Not live: export failing since HH:MM"
                    payload = dict(payload, export_error=err, export_error_since=hub.export_error_at or int(time.time()))
                if hub.warming:   # a restart serving the last run's export.json until its first export lands
                    payload = dict(payload, warming=True)
                self._send_json(payload)
            elif path == "/api/answers":
                self._send_json(hub.answers())
            else:
                self._send_json({"error": "not found"}, 404)

        def do_POST(self):
            if urllib.parse.urlparse(self.path).path == "/reopen":
                if not self._host_ok() or not self._post_origin_ok():
                    return self._deny()
                sfs = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
                if not (self.headers.get("Origin") or sfs == "same-origin"):
                    return self._send_json(self.REOPEN_DENIED, 403)
                return self._reopen()
            if not self._host_ok() or not self._token_ok() or not self._post_origin_ok():
                return self._deny()
            hub.last_poll = time.time()
            u = urllib.parse.urlparse(self.path)
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                n = 0
            if n < 0 or n > ANSWER_MAX:
                return self._send_json({"error": "bad body"}, 400)
            raw = self.rfile.read(n) if n > 0 else b""
            self._unread = "Transfer-Encoding" in self.headers
            if u.path == "/api/refresh":
                # Refresh carries no payload; the page POSTs it empty.
                end = time.monotonic() + EXPORT_SECS   # the page waits 645 s
                try:
                    if u.query == "plans":
                        data = hub.run_export(300, check_plans=True)
                    elif hub.fresh_export.wait(EXPORT_SECS):
                        data = hub.run_export(end - time.monotonic())
                    else:
                        raise ExportBusy("the first export is still running")
                except ExportBusy as e:   # not a failure: the last good copy, marked
                    if hub.cache is None:
                        return self._send_json({"error": str(e)[:300]}, 503)
                    return self._send_json(dict(hub._with_status(hub.cache), busy=True))
                except Exception as e:
                    return self._send_json({"error": str(e)[:300]}, 500)
                return self._send_json(data)
            if n <= 0:
                return self._send_json({"error": "bad body"}, 400)
            try:
                body = json.loads(raw.decode("utf-8", "replace"))
            except Exception:
                return self._send_json({"error": "bad json"}, 400)
            m = STATUS_PATH_RE.fullmatch(u.path)
            if m:
                code, out = hub.write_status(urllib.parse.unquote(m.group(1)), body)
                return self._send_json(out, code)
            if u.path == "/api/answers":
                rec, err = hub.write_answer(body)
                if err:
                    return self._send_json({"error": err}, 400)
                return self._send_json({"ok": True, "answer": rec})
            self._send_json({"error": "not found"}, 404)

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bind", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--page", required=True)
    ap.add_argument("--engine", required=True)
    ap.add_argument("--state-home", "--osrc-home", dest="osrc_home", required=True)   # both names: see mc_alive.sh
    ap.add_argument("--no-open", action="store_true")
    ap.add_argument("--scan", type=int, default=0,
                    help="try the next free port, up to N after --port")
    args = ap.parse_args()

    token = os.environ.get("OSRC_HUB_TOKEN") or os.urandom(16).hex()
    hub = Hub(args.osrc_home, args.engine, args.page, token)

    # Fixed default port for a bookmarkable URL; --scan lets it slide to
    # the next free port and we say so (an explicit --port stays strict).
    httpd = None
    last_err = None
    for port in range(args.port, args.port + args.scan + 1):
        try:
            httpd = HubHTTPServer((args.bind, port), make_handler(hub))
            break
        except OSError as e:
            last_err = e
    if httpd is None:
        raise SystemExit("hub serve: no free port in %d..%d: %s"
                         % (args.port, args.port + args.scan, last_err))
    port = httpd.server_address[1]
    if port != args.port:
        sys.stderr.write("[hub] port %d busy — serving on %d instead\n" % (args.port, port))
    url = "http://127.0.0.1:%d/?t=%s" % (port, urllib.parse.quote(token))
    # Who serves this OSRC_HOME, so work starting can open the page once per hub process.
    # engine+ver let `mc` spot a hub still running an older install's code and restart it.
    serve_json = os.path.join(args.osrc_home, "hub", "serve.json")
    eng_rp = os.path.realpath(args.engine)
    ver = ""
    try:
        with open(eng_rp, "r", encoding="utf-8", errors="replace") as ef:
            m = re.search(r'^OSRC_VERSION="([^"]+)"', ef.read(65536), re.M)
            ver = m.group(1) if m else ""
    except OSError:
        pass
    record = json.dumps({"pid": os.getpid(), "port": port, "started": int(time.time()), "engine": eng_rp, "ver": ver}) + "\n"
    hub.record = lambda: os.path.exists(serve_json) or _write_small(serve_json, record)
    _write_small(serve_json, record)
    print("[outsourcerer] hub: %s" % url, flush=True)

    # The URL is out first; the first export then runs in the background and the first
    # /api/projects waits for it (projects_payload), so the first page load is still not empty.
    def first_then_loop():
        if hub.load_saved():
            hub.first_export.set()   # the saved copy answers at once; the fresh export replaces it
        try:
            hub.run_export()
        except Exception as e:
            hub.note_error(e)
            sys.stderr.write("[hub] initial export failed (will retry): %s\n" % e)
        finally:
            with hub.lock:
                hub.warming = False
            hub.first_export.set()
            hub.fresh_export.set()
            sys.stderr.write("[hub] startup export done\n")
            sys.stderr.flush()
        hub.refresh_loop()
    threading.Thread(target=first_then_loop, daemon=True).start()
    threading.Thread(target=hub.limits_loop, daemon=True).start()

    if not args.no_open and os.environ.get("OSRC_HUB_NO_OPEN") != "1":
        try:
            webbrowser.open(url)
        except Exception:
            pass
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
