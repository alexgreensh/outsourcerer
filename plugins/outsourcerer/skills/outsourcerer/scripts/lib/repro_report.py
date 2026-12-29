"""Read a report and look for one matching symptom in the base map."""
import os
from pathlib import Path
import re
import subprocess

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


def select(text, entries, job):
    rows = list(options(entries))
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
    entry, step, _ = rows[index]
    if not step[0].startswith("expect "):
        return dict(entry=dict(entry, steps=entry["steps"] + [step], proof=[]), symptom=cause)
    return dict(entry=dict(entry, proof=[step]), symptom=cause)
