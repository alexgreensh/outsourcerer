"""Static checks for shipped scripts and hooks. Run with python3 -I."""
from pathlib import Path
import re
import sys

# A script filename puts its own directory first. Stdin, code and module
# launches instead search the caller's checkout unless isolated.
INLINE = re.compile(
    r"""\bpython3['"]?(?:\s+|\s*,\s*)['"]?"""
    r"""(?:-(?![a-zA-Z]*I)[a-zA-Z]+['"]?[,\s]+['"]?)*"""
    r"""-(?:c|m)?(?=[\s'"<;|)]|$)"""
)
# GNU awk refuses to start when -v uses one of its own words. The macOS and mawk versions accept them.
AWK_WORDS = re.compile(
    r"""\s-v\s*['"]?(and|asorti?|bindtextdomain|case|close|compl|dcn?gettext|default|eval|fflush|func|gensub"""
    r"""|include|isarray|length|load|lshift|mkbool|mktime|namespace|nextfile|or|patsplit|rshift|strftime"""
    r"""|strtonum|switch|systime|typeof|xor)="""
)
# Match specific fixed arguments, never exempt whole files or functions.
FIXED = {
    "outsourcerer.sh": (
        'printf \'%q\' "${OUTSOURCERER_DEPTH:-0}"',
        'printf \'%q\' "${OSRC_PROVIDER_ARG:-0}"',
        'printf \'%q\' "$OUTSOURCERER_MAX_DEPTH"',
        'printf \'%q\' "$PROVIDER"',
        'printf \'%q\' "$_ar_verb"',
    ),
    "factory-land.sh": ('printf %q "$jid"',),
    "lib/loop_ladder.sh": ('printf %q "$lid"',),
    "lib/cloudrun.sh": ('%q 2>/dev/null | grep -qxF -- %q',),
    "lib/perm.sh": (
        'printf \'%q\' "$1"',
        "MAX_THINKING_TOKENS=%q", " --resume %q", " --effort %q",
        "features.code_mode_host=%q", "model_reasoning_effort=%q",
    ),
}


def violations(path, source):
    function = ""
    logical = ""
    for number, raw in enumerate(source.splitlines(), 1):
        if raw.endswith("\\"):
            logical += raw[:-1] + " "
            continue
        raw, logical = logical + raw, ""
        line = raw.strip()
        if line.startswith("#"):
            continue
        if re.match(r"^\w+\(\)", line):
            function = line.split("(")[0]
        if (path == "lib/perm.sh" and function == "_osrc_perm_safe_cmds"
                and line in ("python3 -m pytest", "python3 -m unittest")):
            continue  # Permission profile data.
        if path == "lib/proof-detect.sh":
            line = line.replace('_osrc_pd_hit "python3 -m pytest -q"', "")
            # Isolated mode would also hide a pytest installed with pip --user.
            line = line.replace("python3 -c 'import sys; sys.path[:] = [p for p in sys.path if p]; import pytest'", "")
        if INLINE.search(line):
            yield number, "run tool Python with -I"
        if "printf" in line:
            for fixed in FIXED.get(path, ()):
                if path == "lib/perm.sh" and fixed.startswith("printf") and function != "_osrc_q":
                    continue
                line = line.replace(fixed, "")
            if "%q" in line:
                yield number, "quote text with _osrc_q"
        if "AbortSignal.any(" in line:
            yield number, "Node 22 can lose a combined signal, forward the abort instead"
        if "awk" in line and AWK_WORDS.search(line):
            yield number, "GNU awk reserves this variable name"
        if re.search(r"grep\b.*logged in", line, re.I):
            yield number, "use the shared login reader"


def main():
    scripts = Path(__file__).resolve().parents[1]
    hooks = scripts.parents[2] / "hooks"
    failed = False
    for root in (scripts, hooks):
        for path in sorted(root.rglob("*")):
            rel = path.relative_to(root)
            if "tests" in rel.parts or not path.is_file():
                continue
            if root == scripts and path.suffix not in {".sh", ".py", ".js", ".mjs", ".cjs"}:
                continue
            for number, reason in violations(rel.as_posix(), path.read_text(encoding="utf-8")):
                print(f"{rel}:{number}: {reason}")
                failed = True
    # http.server looks up its own name on start, which can hang for half a minute on a macOS runner.
    for path in sorted((scripts / "tests").iterdir()):
        if path.suffix in {".sh", ".py"}:
            source = path.read_text(encoding="utf-8")
            if re.search(r"(?<!Hub)HTTPServer\(\(", source) and "getfqdn" not in source:
                print(f"tests/{path.name}: set socket.getfqdn before starting a test server")
                failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
