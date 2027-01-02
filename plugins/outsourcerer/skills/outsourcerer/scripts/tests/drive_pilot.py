"""Run the fixed clean and planted cases sequentially in disposable local clones."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
SCRIPTS = HERE.parent.relative_to(ROOT)
CASES = {
    "01-covered-send": "home queue",
    "02-wrong-handler": "home queue",
    "03-wide-phone": "queue home",
    "04-missing-asset": "home csp",
    "05-stale-answer": "home queue",
    "06-count": "attn queue",
    "07-dead-link": "queue home",
    "08-lost-keys": "attn",
    "09-stuck-help": "attn",
    "10-hidden-reset": "tanks plan_refresh",
}


def invoke(cwd, env, log, command):
    started = time.monotonic()
    p = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, errors="replace")
    log.write_text(p.stdout + p.stderr)
    return p.returncode, p.stdout, time.monotonic() - started


def suites(repo, env, out, tests):
    caught = False
    for name in tests:
        code, text, _ = invoke(repo, env, out / (name + ".log"),
                               ["nice", "-n", "19", "bash", str(SCRIPTS / f"tests/test_hub_{name}.sh")])
        if code not in (0, 1) or any(line.startswith("SKIP:") for line in text.splitlines()):
            return "unknown"
        caught |= code == 1
    return "yes" if caught else "no"


def drive(repo, env, out):
    code, text, elapsed = invoke(repo, env, out / "drive.log",
                                 ["bash", str(SCRIPTS / "outsourcerer.sh"), "drive", "--all", "--json"])
    try:
        result = json.loads(text)
        if code == 1 and result["result"] == "failed":
            return "yes", elapsed
        product = json.loads((repo / ".outsourcerer/product-map.json").read_text(encoding="utf-8"))
        if code == 0 and result["result"] == "passed" and len(result["entries"]) == len(product["entries"]):
            return "no", elapsed
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return "unknown", elapsed


def main():
    for tool in ("git", "bash", "nice", "jq", "node"):
        if not shutil.which(tool):
            sys.exit("Missing pilot prerequisite " + tool)
    home = Path(os.environ.get("OSRC_HOME") or Path.home() / ".outsourcerer").resolve()
    home.mkdir(exist_ok=True, parents=True)
    out = Path(tempfile.mkdtemp(prefix="drive-pilot-", dir=home))
    print("Logs and screenshots", out)
    print(f"{'case':23} {'suite caught':14} {'drive caught':14} drive seconds", flush=True)
    extra = clean = alarms = unknown = 0
    times = []
    all_tests = sorted({t for s in CASES.values() for t in s.split()})
    for name in [f"clean-{i+1:02}" for i in range(10)] + list(CASES):
        row = out / name
        row.mkdir()
        with tempfile.TemporaryDirectory(dir=row) as tmp:
            repo = Path(tmp) / "copy"
            env = {k: os.environ[k] for k in ("PATH", "LANG", "SystemRoot", "WINDIR") if k in os.environ}
            env.update(HOME=tmp, OSRC_HOME=str(row / "state"), TMPDIR=tmp, GIT_CONFIG_NOSYSTEM="1",
                       OSRC_NOTIFY="0", OSRC_MODELS_AUTO_REFRESH="0")
            subprocess.run(["git", "clone", "--quiet", "--local", "--shared", str(ROOT), str(repo)],
                           check=True, env=env)
            if name in CASES:
                # Keep origin/HEAD as the trusted map even in the edited copy.
                subprocess.run(["git", "checkout", "-qb", "drive-pilot-case"], check=True, cwd=repo, env=env)
                patch = HERE / "drive_breakages" / (name + ".patch")
                subprocess.run(["git", "apply", "--directory=" + SCRIPTS.as_posix(), str(patch)],
                               check=True, cwd=repo, env=env)
                suite = suites(repo, env, row, CASES[name].split())
            else:
                suite = suites(repo, env, row, all_tests) if name == "clean-01" else "-"
            caught, elapsed = drive(repo, env, row)
            print(f"{name:23} {suite:14} {caught:14} {elapsed:6.2f}", flush=True)
            if name == "clean-01" and suite != "no":
                sys.exit("Existing suites did not pass cleanly. Comparison unavailable.")
            if name.startswith("clean"):
                clean += caught == "no"
                alarms += caught == "yes"
                times.append(elapsed)
            else:
                extra += suite == "no" and caught == "yes"
            unknown += "unknown" in (suite, caught)
    print(f"Extra catches {extra}/10, clean {clean}/10, false alarms {alarms}, "
          f"longest clean run {max(times):.2f}s, inconclusive rows {unknown}")
    return int(not (extra >= 3 and clean == 10 and max(times) < 120 and unknown == 0))


if __name__ == "__main__":
    sys.exit(main())
