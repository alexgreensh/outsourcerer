"""Exercise a detached CLI hub and real choice gate in a private home."""
import atexit
import contextlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

scripts = Path(__file__).resolve().parents[1]
engine = str(scripts / "outsourcerer.sh")
home = Path(os.environ["HOME"]) / "live"
job = home / "jobs/j1"
job.mkdir(parents=True)
(home / "owners/captain").mkdir(parents=True)
(job / "status").write_text("running", encoding="utf-8")
# Supervise reconciles a job without a PID as failed after its startup grace period.
# A worker ancestor would make the orchestrator CLI a worker too.
job_process = subprocess.Popen(["sleep", "900"])
atexit.register(job_process.wait)
atexit.register(job_process.terminate)
(job / "pid").write_text(str(job_process.pid), encoding="utf-8")
(job / "meta.json").write_text(json.dumps(dict(id="j1", cwd=str(home))), encoding="utf-8")
env = dict(PATH=os.environ["PATH"], HOME=str(home), OSRC_HOME=str(home), TMPDIR=str(home),
           CLAUDE_CODE_SESSION_ID="captain", OSRC_HEARTBEAT_DISABLED="1", OSRC_HUB_NO_OPEN="1",
           OSRC_NOTIFY="0", OSRC_MODELS_AUTO_REFRESH="0", OSRC_BLIND_TURN_GUARD="0")
worker = dict(env, OSRC_JOB_DIR=str(job))


def run(*args, who=env, fail=False):
    p = subprocess.run(args, cwd=home, env=who, capture_output=True, stdin=subprocess.DEVNULL,
                       encoding="utf-8", timeout=60)
    assert bool(p.returncode) == fail, (args, p.stdout, p.stderr)
    return p.stderr if fail else p.stdout.strip()


def gate(blocked):
    msg = run(sys.executable, "-I", str(scripts / "lib/choices.py"), str(home),
              "gate", "{}", "", "", "j1", fail=blocked)
    if blocked:
        assert "Landing blocked" in msg, msg


@contextlib.contextmanager
def server():
    with (home / "log").open("w", encoding="utf-8") as log:
        proc = subprocess.Popen([engine, "hub", "serve", "--port", "0", "--no-open"], cwd=home,
                                env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=log)
        try:
            for _ in range(300):
                record = home / "hub/serve.json"
                if record.exists():
                    info = json.loads(record.read_text(encoding="utf-8"))
                    if info["pid"] == proc.pid:
                        break
                if proc.poll() is not None:
                    raise AssertionError((home / "log").read_text(encoding="utf-8"))
                time.sleep(.1)
            else:
                raise AssertionError("Detached server did not start")
            key = (home / "hub/token").read_text(encoding="utf-8").strip()

            def api(body=None, status=200):
                req = urllib.request.Request("http://127.0.0.1:%d/api/choices" % info["port"],
                    None if body is None else json.dumps(body).encode(), {"X-Hub-Token": key})
                try:
                    response = urllib.request.urlopen(req, timeout=45)
                except urllib.error.HTTPError as exc:
                    response = exc
                with response:
                    data = json.load(response)
                    assert response.status == status, data
                    return data
            yield api
        finally:
            # Stop this fixture's export children before the scratch home goes away.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=10)


def delivery():
    event = run(engine, "supervise", "--once")
    answers = json.loads(run(engine, "hub", "answers", "--json"))
    assert len(answers) == 1 and "--relay-choices " + answers[0]["id"] in event, (event, answers)
    return (engine, "hub", "answers", "--relay-choices", answers[0]["id"])


first = run(engine, "choice", "add", "--choice", "Keep data", "--undo", "no", who=worker)
untapped = run(engine, "choice", "add", "--choice", "Keep backup", "--undo", "no", who=worker)
gate(True)
with server() as api:
    view = api()
    assert {r["id"] for r in view["blocking"]} == {first, untapped}
    later = run(engine, "choice", "add", "--choice", "Keep index", "--undo", "yes", who=worker)
    reply = dict(seen=view["token"], answered=[first], flags=[])
    assert api(reply)["ok"] and api(reply)["ok"]
    assert api()["arrivals"]
gate(True)
with server() as api:
    assert api()["reply"] == "waiting"
    relay = delivery()
    assert "registered orchestrator" in run(*relay, who=worker, fail=True)
    gate(True)
    path = home / "hub/answers/choices.json"
    original = json.loads(path.read_text(encoding="utf-8"))
    for invalid in [dict(ids=[later]), dict(seen="missing")]:
        path.write_text(json.dumps(dict(original, **invalid)), encoding="utf-8")
        run(*relay, fail=True)
        assert api()["reply"] == "refused"
        assert [r["id"] for r in api()["open"]] == [later]
    path.write_text(json.dumps(original), encoding="utf-8")
    run(*relay)
    # Commit won but the relay died before stamping the JSON. Cancel must lose.
    path.write_text(json.dumps(original), encoding="utf-8")
    api({"cancel":original["id"]}, 409)
    assert api()["reply"] == "recorded"
    gate(True)
    assert [r["id"] for r in api()["blocking"]] == [untapped]
    # A child left behind by a timed-out shell cannot approve an identical resend.
    retry = dict(seen=api()["token"], answered=[untapped], flags=[])
    api(retry)
    expired = delivery()[-1]
    api({"cancel":expired})
    api(retry)
    current = delivery()
    delayed = [engine, "choice", "review", "--seen", retry["seen"], "--answered", untapped,
               "--flags-stdin", "--said", "Send one reply"]
    result = subprocess.run(delayed, cwd=home, env=dict(env, OSRC_CHOICE_REPLY=expired),
                            input="{}", capture_output=True, encoding="utf-8", timeout=60)
    assert result.returncode and "no longer waiting" in result.stderr, result
    gate(True)
    run(*current)
    gate(False)
    after = api()
    assert after["reply"] == "recorded" and [x["id"] for x in after["open"]] == [later]
    api(reply, 409)
    words = 'שמור "this"\nplease'
    api(dict(seen=after["token"], answered=[later], flags=[dict(id=later, words=words)]))
    relay = delivery()
    run(engine, "choice", "withdraw", later, who=worker)
    assert "Choices changed" in run(*relay, fail=True)
    assert api()["reply"] == "refused"
    assert not api()["flagged"]
    final = run(engine, "choice", "add", "--choice", "One more", "--undo", "yes", who=worker)
    api(dict(seen=api()["token"], answered=[final], flags=[dict(id=final, words=words)]))
    run(*delivery())
    row = api()["flagged"][0]
    assert row["flag"] == words and row["review_receipt"]["said"] == words
print("PASS detached hub, restart, worker refusal, owner relay, landing gate, stale tab and exact flags")
