"""Drive trusted product jobs against the checkout. Exit 0 passed, 1 failed, 2 unavailable."""
import argparse
import contextlib
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

LIB = Path(__file__).resolve().parent
sys.path.insert(0, str(LIB))
from drive_cdp import HOST, Page, endpoint, left, local_get
from drive_map import read_map, seed

INSPECT = (LIB / "drive_page.js").read_text(encoding="utf-8")
RUN_SECONDS = 115
STEP_SECONDS = 12
# A busy computer is not a broken product. Text that needs the server gets a long wait.
TEXT_SECONDS = 40
ACT_SECONDS = 8


def overloaded():
    """More than two waiting programs per core: missing text then says nothing about the product."""
    return hasattr(os, "getloadavg") and os.getloadavg()[0] > 2 * (os.cpu_count() or 1)


@contextlib.contextmanager
def scratch(parent):
    folder = tempfile.mkdtemp(prefix="scratch-", dir=parent)
    try:
        yield Path(folder)
    finally:
        # A page refresh the server started can still be writing for a moment after it stops.
        for _ in range(30):
            shutil.rmtree(folder, ignore_errors=True)
            if not os.path.exists(folder):
                break
            time.sleep(.1)


class Failed(Exception):
    """The browser was responsive but the product did not meet an expectation."""


def browser_path():
    mac_apps = ("Google Chrome", "Chromium", "Microsoft Edge", "Brave Browser")   # names only; launched with --use-mock-keychain
    for name in mac_apps:
        app = Path("/Applications") / (name + ".app/Contents/MacOS") / name
        if app.is_file() and os.access(app, os.X_OK):
            return str(app)
    commands = ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser",   # names only; launched with --use-mock-keychain
                "microsoft-edge", "brave-browser", "chrome.exe", "msedge.exe")
    for name in commands:
        path = shutil.which(name)
        if path:
            return str(Path(path).resolve())
    for folder in ("PROGRAMFILES", "PROGRAMFILES(X86)", "LOCALAPPDATA"):
        if os.environ.get(folder):
            for path in ("Google/Chrome/Application/chrome.exe", "Microsoft/Edge/Application/msedge.exe"):
                exe = Path(os.environ[folder]) / path
                if exe.is_file():
                    return str(exe)
    raise RuntimeError("No Chromium-family browser found on this computer")


def environment(folder):
    home = folder / "home"
    home.mkdir()
    state = home / ".outsourcerer"
    state.mkdir()
    env = {k: os.environ[k] for k in ("PATH", "LANG", "SystemRoot", "WINDIR", "COMSPEC", "PATHEXT")
           if k in os.environ}
    env.update(HOME=str(home), USERPROFILE=str(home), OSRC_HOME=str(state), OSRC_NOTIFY="0",
               OSRC_MODELS_AUTO_REFRESH="0", OSRC_CATALOG_VALIDATE="0",
               LOCALAPPDATA=str(home / "local"), APPDATA=str(home / "data"),
               TMPDIR=str(folder), TMP=str(folder), TEMP=str(folder), TMUX_TMPDIR=str(folder),
               OSRC_HUB_NO_OPEN="1", OSRC_PROBE="0", OSRC_HUB_LIMITS_TTL="300",
               XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"),
               PYTHONDONTWRITEBYTECODE="1")
    return env


@contextlib.contextmanager
def process(argv, env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL):
    proc = subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=stdout,
                            stderr=stderr, start_new_session=os.name == "posix")
    try:
        yield proc
    finally:
        if os.name == "posix":
            # The leader can already have died while a child still owns the port.
            # macOS answers EPERM, not ESRCH, for a group with only exited members.
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGTERM)
            with contextlib.suppress(subprocess.TimeoutExpired):
                proc.wait(timeout=0.7)
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGKILL)
        elif proc.poll() is None:
            try:
                subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                               capture_output=True, timeout=2)
            finally:
                if proc.poll() is None:
                    proc.kill()
        proc.wait(timeout=2)


def alive(proc, what):
    if proc.poll() is not None:
        raise RuntimeError(f"{what} stopped (exit {proc.returncode})")


def until_ready(proc, label, check, end):
    while time.monotonic() < end:
        alive(proc, label)
        try:
            found = check()
            if found:
                return found
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(.06)
    raise TimeoutError(label + " did not start in time")


@contextlib.contextmanager
def browser(folder, stop):
    exe = browser_path()
    profile = folder / "profile"
    argv = [exe, "--headless=new", "--use-mock-keychain", "--password-store=basic",
            "--user-data-dir=" + str(profile), "--remote-debugging-address=" + HOST,
            "--remote-debugging-port=0", "--disable-background-networking", "--disable-sync",
            "--disable-default-apps", "--disable-extensions", "--no-default-browser-check",
            "--no-first-run", "--no-proxy-server", "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
            "about:blank"]
    with process(argv, environment(folder)) as proc:
        end = min(stop, time.monotonic() + STEP_SECONDS)

        def tab():
            lines = (profile / "DevToolsActivePort").read_text(encoding="utf-8").splitlines()
            if lines and lines[0].isdigit():
                port = int(lines[0])
                path = endpoint(port, end)
                if path:
                    return port, path

        port, path = until_ready(proc, "Browser", tab, end)
        page = Page(port, path, end)
        try:
            yield proc, page
        finally:
            page.sock.close()


@contextlib.contextmanager
def server(folder, start, kind, stop):
    env = environment(folder)
    worker = (process([sys.executable, "-I", "-c", "import time; time.sleep(180)"], env)
              if kind in ("mission-control", "choices") else contextlib.nullcontext())
    with worker as job, seeded_server(env, start, kind, stop, job) as running:
        yield running


@contextlib.contextmanager
def seeded_server(env, start, kind, stop, job):
    state = Path(env["OSRC_HOME"])
    key = secrets.token_hex(16) if kind != "empty" else ""
    seed(state, kind, key, job.pid if job else None)
    with socket.socket() as sock:
        sock.bind((HOST, 0))
        port = sock.getsockname()[1]
    env["PORT"] = str(port)
    argv = [arg.replace("{port}", str(port)) for arg in start]
    with process(argv, env) as proc:
        end = min(stop, time.monotonic() + STEP_SECONDS)

        def listening():
            if key:
                info = json.loads((state / "hub/serve.json").read_text(encoding="utf-8"))
                if info["port"] != port or (os.name == "posix" and info["pid"] != proc.pid):
                    raise RuntimeError("Unexpected Mission Control server")
            return local_get(port, "/", end)[0] > 0

        until_ready(proc, "Server", listening, end)
        yield proc, f"http://{HOST}:{port}", key


def inspect(page, op, text, end):
    return page.evaluate(INSPECT + "(" + json.dumps(op) + "," + json.dumps(text) + ")", end)


def press(page, key, end):
    code = {"Enter": 13, "Tab": 9, "Escape": 27, " ": 32, "?": 191,
            "ArrowUp": 38, "ArrowDown": 40, "ArrowLeft": 37, "ArrowRight": 39}.get(key)
    if code is None:
        code = ord(key.upper()) if len(key.upper()) == 1 else 0
    for kind in ("keyDown", "keyUp"):
        params = dict(type=kind, key=key, windowsVirtualKeyCode=code)
        if kind == "keyDown" and (len(key) == 1 or key == "Enter"):
            params["text"] = "\r" if key == "Enter" else key
        page.call("Input.dispatchKeyEvent", end, **params)


def perform(page, step, origin, key, end):
    op, *args = step
    if op == "open":
        path = args[0]
        if key:
            path += ("&" if "?" in path else "?") + "t=" + key
        return page.navigate(end, origin + path)
    if op == "reload":
        return page.navigate(end)
    if op == "resize":
        return page.call("Emulation.setDeviceMetricsOverride", end, width=args[0], height=args[1],
                         deviceScaleFactor=1, mobile=args[0] < 600)
    if op == "press":
        return press(page, args[0], end)
    if op == "expect no console error":
        page.evaluate("true", end)
        if page.errors:
            raise Failed("Expected no console error")
        return
    target = args[0] if args else ""
    mouse = "Input.dispatchMouseEvent"
    while True:
        result = inspect(page, op, target, end)
        if "problem" not in result:
            if op not in ("click", "type"):
                return
            point = dict(x=result["x"], y=result["y"])
            page.call(mouse, end, type="mouseMoved", **point)
            # Hover may open a menu in front of the button, and a settling page may still
            # be moving it. Click only a target that stayed put. One that never does fails.
            result = inspect(page, "hit", target, end)
            if result == point:
                break
            result.setdefault("problem", target + " keeps moving under the pointer")
        if end - time.monotonic() < .35:
            goal = {"click": "to click", "type": "to type in", "wait for text": "text"}.get(op, op[7:])
            raise Failed(f"Expected {goal} {target!r}. " + result["problem"])
        time.sleep(.1)
    for action in ("mousePressed", "mouseReleased"):
        page.call(mouse, end, type=action, button="left", clickCount=1, **point)
    if op == "type":
        page.call("Input.insertText", end, text=args[1])


def drive_one(page, entry, origin, key, check, stop, evidence):
    page.errors.clear()
    result = dict(id=entry["id"])
    last = ""
    step = ["resize", 1280, 900]
    try:
        for index, step in enumerate([step] + entry["steps"] + entry["proof"]):
            check()
            limit = TEXT_SECONDS if step[0] in ("open", "reload", "wait for text", "expect text") else ACT_SECONDS
            perform(page, step, origin, key, min(stop, time.monotonic() + limit))
            if step[0] in ("click", "type", "press", "reload"):
                last = {"click": "Clicked", "type": "Typed in", "press": "Pressed",
                        "reload": "Reloaded"}[step[0]] + " " + " ".join(step[1:2]) + ". "
        result["result"] = "passed"
    except Failed as exc:
        # The step was cut short by the run limit, so it proved nothing.
        cut = stop - time.monotonic() < .4
        busy = step[0] in ("wait for text", "expect text") and overloaded()
        why = "Ran out of time. " if cut else "This computer is too busy to judge. " if busy else ""
        result.update(result="could_not_check" if why else "failed", failed_step=index,
                      reason=last + why + str(exc))
    except (Exception, KeyboardInterrupt) as exc:
        result.update(result="could_not_check", reason=last + "During " + step[0] + ": " +
                      (str(exc) or "cancelled"))
    if result["result"] != "passed":
        with contextlib.suppress(Exception):
            result["page"] = inspect(page, "summary", "", min(stop, time.monotonic() + 1))
    try:
        path = evidence / (entry["id"] + ".png")
        result["screenshot"] = page.screenshot(path, min(stop, time.monotonic() + 4))
        check()
    except Exception as exc:
        result.update(result="could_not_check", reason=result.get("reason", "") + " " + str(exc))
    result["console"] = page.errors.copy()
    # Discard the test key even if a product logged its complete URL.
    return json.loads(json.dumps(result).replace(key, "[redacted]")) if key else result


def run(args, output, pin):
    report = {"states": [], "entries": []}
    start = time.monotonic()
    stop = start + RUN_SECONDS

    def transition(state):
        report["states"].append(state)

    try:
        doc, entries = read_map(args, pin, report)
        if args.list or not entries:
            report["entries"] = [{k: e[k] for k in ("id", "what", "where")} for e in entries]
            report["result"] = "listed" if args.list else "no_matches"
            return report
        transition("starting")
        output.mkdir(parents=True, exist_ok=True, mode=0o700)
        evidence = Path(tempfile.mkdtemp(prefix="run-", dir=output))
        with scratch(evidence) as folder:
            with browser(folder, stop) as (chrome, page):
                for i, entry in enumerate(entries):
                    site = folder / ("site-" + entry["id"])
                    site.mkdir()
                    with server(site, doc["start"], entry.get("seed", "empty"), stop) as (app, url, key):
                        def check():
                            left(stop)
                            alive(chrome, "Browser")
                            alive(app, "Server")

                        if i == 0:
                            transition("ready")
                            transition("driving")
                        row = drive_one(page, entry, url, key, check, stop, evidence)
                        report["entries"].append(row)
                        if row["result"] == "could_not_check":
                            raise RuntimeError("Stopped during " + entry["id"])
                        page.navigate(min(stop, time.monotonic() + 3), "about:blank")
                        check()
        left(stop)
        if any(r["result"] == "failed" for r in report["entries"]):
            transition("failed")
        else:
            transition("passed")
    except (Exception, KeyboardInterrupt) as exc:
        report["reason"] = str(exc) or "Cancelled"
        if not report["states"]:
            transition("starting")
        # A failure already seen stands, even when the remaining jobs could not be checked.
        seen = report["states"][-1] == "driving" and any(r["result"] == "failed" for r in report["entries"])
        if seen:
            transition("failed")
        else:
            transition("could_not_check")
    finally:
        if report["states"]:
            report["result"] = report["states"][-1]
            transition("stopped")
        report["seconds"] = round(time.monotonic() - start, 2)
    return report


def show(report):
    if report.get("source"):
        print("Product map and start command from", report["source"])
    for row in report["entries"]:
        if "what" in row:
            print(row["id"], row["what"], "via", row["where"])
            continue
        print(row["id"], row["result"].replace("_", " "), row.get("reason", ""))
        if "page" in row:
            print("The page shows", row["page"])
        if "screenshot" in row:
            print("Screenshot", row["screenshot"])
        if row["console"]:
            print("Console:", " | ".join(row["console"]))
    print(report["result"].replace("_", " "), report.get("reason", ""))


def main():
    parser = argparse.ArgumentParser(prog="outsourcerer drive", allow_abbrev=False)
    parser.add_argument("entries", nargs="*")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--all", action="store_true")
    group.add_argument("--changed", metavar="BASE")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.entries and (args.all or args.changed):
        parser.error("Choose entry IDs, --all or --changed BASE")
    if not args.entries and not args.all and not args.changed:
        args.list = True
    os.umask(0o077)
    for sig in (signal.SIGTERM, signal.SIGINT, getattr(signal, "SIGHUP", None)):
        if sig:
            signal.signal(sig, signal.default_int_handler)
    output = Path(os.environ.get("OSRC_HOME") or Path.home() / ".outsourcerer").resolve() / "drive"
    def expired(*_):
        raise TimeoutError("Drive exceeded its run limit")

    if hasattr(signal, "setitimer"):
        signal.signal(signal.SIGALRM, expired)
        signal.setitimer(signal.ITIMER_REAL, RUN_SECONDS)
    try:
        report = run(args, output, os.environ.get("OSRC_DRIVE_PIN"))
    finally:
        if hasattr(signal, "setitimer"):
            signal.setitimer(signal.ITIMER_REAL, 0)
    if args.json:
        print(json.dumps(report))
    else:
        show(report)
    return {"failed": 1, "could_not_check": 2}.get(report["result"], 0)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.exit(main())
