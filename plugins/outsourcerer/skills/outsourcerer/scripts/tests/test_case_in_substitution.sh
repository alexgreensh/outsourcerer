#!/usr/bin/env bash
# macOS bash 3.2 ends $( ) at the first unmatched ")", so an unbalanced case pattern inside one
# breaks only when that line runs, and bash -n stays quiet.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
if ! command -v python3 >/dev/null 2>&1; then echo "SKIP: python3 is required"; exit 0; fi
S="$(cd "$(dirname "$0")/.." && pwd -P)"
python3 -I - "$S" <<'PY'
import pathlib, re, subprocess, sys


def quoted(text, i):
    # Return the index after the closing double quote.
    while i < len(text):
        if text[i] == "\\":
            i += 2
        elif text[i] == '"':
            return i + 1
        elif text.startswith("$(", i):
            i = substitution(text, i + 2)
        else:
            i += 1
    return i


def substitution(text, i):
    # Match parentheses the way bash 3.2 does, knowing nothing about case.
    depth = 1
    while i < len(text):
        c = text[i]
        if c == "\\":
            i += 2
            continue
        if c == "'":
            end = text.find("'", i + 1)
            i = len(text) if end < 0 else end + 1
            continue
        if c == '"':
            i = quoted(text, i + 1)
            continue
        if c == "#" and text[i - 1] in " \t\n;":
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
            continue
        depth += (c == "(") - (c == ")")
        i += 1
        if not depth:
            return i
    return i


def broken(text):
    lines = []
    for m in re.finditer(r"(?<!\\)\$\((?!\()", text):
        if text.rfind("\n", 0, m.start()) < text.rfind("#", 0, m.start()) and \
                text[text.rfind("\n", 0, m.start()) + 1:m.start()].lstrip().startswith("#"):
            continue
        body = text[m.end():substitution(text, m.end()) - 1]
        if re.search(r"(?:^|[;&|(\n]|\b(?:do|then|else)\b)\s*case\s.*?\sin\b", body, re.S) and \
                subprocess.run(["bash", "-n"], input=body, text=True, encoding="utf-8", capture_output=True).returncode:
            lines.append(text.count("\n", 0, m.start()) + 1)
    return lines


assert broken('x="$( case "$t" in a) echo 1 ;; esac )"\n') == [1]
assert broken('x=$(if y; then\ncase $t in *z*) echo 1;; esac; fi)\n') == [1]
assert not broken('x="$( case "$t" in (a) echo ")" ;; esac )"\n')
assert not broken('case "$t" in a) x="$(echo 1)" ;; esac\n')
root = pathlib.Path(sys.argv[1])
bad = ["{}:{}".format(p.relative_to(root), n) for p in sorted(root.rglob("*.sh")) if p.name != "test_case_in_substitution.sh"
       for n in broken(p.read_text(encoding="utf-8"))]
print("\n".join("FAIL: unbalanced case pattern inside $( ): " + b for b in bad) or "PASS: every case inside $( ) works on bash 3.2")
sys.exit(bool(bad))
PY
