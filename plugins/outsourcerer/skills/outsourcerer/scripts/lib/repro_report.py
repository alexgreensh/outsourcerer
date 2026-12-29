"""Read one report outside the worker. Only indices into the captain's map can come back."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

LIB = Path(__file__).resolve().parent
ISSUE = re.compile(r"([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*)#([1-9][0-9]{0,9})")
LINK = re.compile(r"""(?i)(?:[a-z][a-z0-9+.-]{0,15}://|www\.)[^\s<>"')]+|!?\[[^\]\n]{0,150}\]\([^) \n]+\)|"""
                  r"""(?:^|\s)[^\s<>"']{1,160}\.(?:png|jpe?g|gif|webp|pdf|zip|log|mp4|mov|webm|txt)\b""")
QUESTIONS = ["Which screen and action led to the problem?",
             "What exact text or button was missing, covered or still visible?",
             "Which version and device were you using?"]
LIMIT = 65536


def read(source):
    if "file" in source:
        path = Path(source["file"])
        if not path.is_file() or path.is_symlink() or path.stat().st_size > LIMIT:
            raise ValueError("Choose a regular report file up to 64 KiB")
        with path.open("rb") as f:
            raw = f.read(LIMIT + 1)
    else:
        match = ISSUE.fullmatch(source["issue"])
        if not match:
            raise ValueError("Expected OWNER/REPO#N")
        # A fixed GitHub host and GET endpoint. No issue text, pagination or web links in argv.
        repo, number = match.groups()
        result = subprocess.run(["gh", "api", "--hostname", "github.com", "--method", "GET",
                                 f"repos/{repo}/issues/{number}", "--jq", "[.title,.body] | join(\"\\n\")"],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                env=dict(os.environ, GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1",
                                         GH_PAGER="cat"), timeout=15)
        if result.returncode:
            raise ValueError("GitHub issue read failed")
        raw = result.stdout
    if len(raw) > LIMIT:
        raise ValueError("Report exceeds 64 KiB")
    return raw.decode("utf-8").replace("\r\n", "\n")


def unpack(text, record):
    record["unopened"] = [m.group().strip() for m in LINK.finditer(text)]
    text = LINK.sub(" ", text)
    version = re.findall(r"(?im)^[ \t]*(?:reported )?version[ \t]*:[ \t]*([^\n]*)", text)
    job = re.findall(r"(?im)^[ \t]*job[ \t]*:[ \t]*([^\n]*)", text)
    if len(version) > 1 or len(job) > 1:
        return None
    if version:
        record["version"] = version[0].strip()
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._+-]{0,79}", record["version"]):
            return None
    if job:
        record["job"] = job[0].strip()
    return text


# jq has only the marked JSON on stdin and a fixed filter, with no module search path,
# model, shell, file arguments or network primitive. There is no worker-supplied program.
FILTER = """
.untrusted_report.lines as $lines |
[.targets | to_entries[] | .key as $index | .value as $target |
 select(any($lines[]; contains($target))) | $index]
"""


def sandbox(tree, jq):
    if sys.platform == "darwin":
        policy = """
        (version 1)
        (deny default)
        (allow process-exec (literal (param "JQ")))
        (allow sysctl-read file-read-metadata)
        (allow file-read* file-map-executable (subpath "/usr/lib") (subpath "/System")
          (subpath "/opt/homebrew") (subpath "/usr/local") (literal "/dev/null")
          (literal (param "JQ")) (subpath (param "TREE")))
        """
        return ["/usr/bin/sandbox-exec", "-D", "JQ=" + jq, "-D", "TREE=" + str(tree), "-p", policy, jq]
    if sys.platform.startswith("linux"):
        args = ["/usr/bin/bwrap", "--unshare-all", "--die-with-parent", "--new-session",
                "--ro-bind", str(tree), "/work", "--chdir", "/work", "--dev", "/dev"]
        for path in ("/usr", "/lib", "/lib64", "/etc/ld.so.cache"):
            if Path(path).exists():
                args.extend(["--ro-bind", path, path])
        return args + ["--", jq]
    raise ValueError("No supported worker sandbox on this system")


def worker(tree, home, text, targets):
    home.mkdir()
    env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR") if k in os.environ}
    env.update(HOME=str(home), USERPROFILE=str(home), LC_ALL="C")
    jq = shutil.which("jq")
    if not jq or not Path(jq).is_absolute() or tree in Path(jq).resolve().parents:
        raise ValueError("The selection worker needs jq")
    packet = dict(untrusted_report=dict(lines=text.casefold().splitlines()), targets=targets)
    args = [sys.executable, "-I", "-B", str(LIB / "keycard.py"), "check", "", "",
            str(home / "no-grants.json"), *sandbox(tree, str(Path(jq).resolve())),
            "-L", str(home), "-c", FILTER]
    p = subprocess.run(args, cwd=tree, env=env, timeout=8, input=json.dumps(packet).encode(),
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if p.returncode:
        raise ValueError("Worker, sandbox or keycard failed")
    return json.loads(p.stdout)


def options(entries):
    for entry in entries:
        for step in entry["proof"]:
            if step[0] == "expect no console error":
                yield entry, step, "console error"
            elif step[0] == "expect nothing overflows sideways":
                yield entry, step, "overflow"
            else:
                yield entry, step, step[1].strip().casefold()
        for i, step in enumerate(entry["steps"]):
            if step[0] in ("click", "type", "wait for text"):
                yield dict(entry, steps=entry["steps"][:i]), step, step[1].strip().casefold()


def symptom(step, line, hit):
    if step[0] == "expect no console error":
        return "console" if not re.search(r"\bno console error", line) else None
    if step[0] == "expect nothing overflows sideways":
        return None if "no overflow" in line else "overflow"
    # A passing label and an unrelated missing one often share a sentence.
    before = line[:hit.start()].rstrip(" \t\"'“‘:")
    after = line[hit.end():].lstrip(" \t\"'”’:-")
    after = re.sub(r"^(?:(?:button|link|message|text) )?(?:(?:is|was|has) )?", "", after)
    if after.startswith(("not missing", "not covered", "not disabled", "not off screen")):
        return None
    if step[0] == "expect not visible":
        if re.match(r"still (?:there|visible|shows|appears|open|shown)|won't (?:close|disappear)", after):
            return "still visible"
    else:
        if step[0] in ("click", "type") and after.startswith("disabled"):
            return "disabled"
        if step[0] in ("expect visible", "click", "type"):
            for name in ("covered", "off screen"):
                if after.startswith(name):
                    return name
        if (re.match(r"(missing|gone|absent|invisible|not (?:found|visible|shown|there)|"
                     r"never (?:appears|shows)|doesn't (?:appear|show))\b", after)
                or re.search(r"\b(missing|cannot (?:find|see)|can't (?:find|see))(?: the)?$", before)):
            return "missing"
    return None


def select(tree, home, text, entries, job):
    rows = list(options(entries))
    targets = [t for _, _, t in rows]
    picks = worker(tree, home, text, targets)
    if (not isinstance(picks, list) or len(picks) > len(rows)
            or any(type(i) is not int or not 0 <= i < len(rows) for i in picks)):
        raise ValueError("Invalid worker answer")
    # Independently bind the claim to a named expectation and one symptom on the same line.
    matches = []
    lines = text.casefold().splitlines()
    for i, (entry, step, target) in enumerate(rows):
        if job is not None and entry["id"] != job:
            continue
        pattern = re.escape(target)
        if step[0] == "expect nothing overflows sideways":
            pattern += r"(?:s|ing)?"
        exact = re.compile(r"(?<!\w)" + pattern + r"(?!\w)")
        for line in lines:
            for hit in exact.finditer(line):
                cause = symptom(step, line, hit)
                if cause and (i, cause) not in matches:
                    matches.append((i, cause))
    if len(matches) != 1:
        return None
    index, cause = matches[0]
    if index not in picks:
        raise ValueError("Worker omitted the reported check")
    entry, step, _ = rows[index]
    if not step[0].startswith("expect "):
        return dict(entry=dict(entry, steps=entry["steps"] + [step], proof=[]), symptom=cause)
    return dict(entry=dict(entry, proof=[step]), symptom=cause)
