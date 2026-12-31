"""Check task launch sites, including commands assembled for another terminal."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
# Match engine command forms, not a list of today's files or line numbers.
WORKER = re.compile(
    r"""(?:^|[\s(;|&])['"]?(?:[\w./-]+/)?(?:codex\s+(?:cloud\s+)?exec\b|"""
    r"""(?:claude|devin|agy|gemini|cursor-agent|pi)\s+(?:[^\n]*?\s)?(?:-p\b|--print\b|--cloud\b)|"""
    r"""droid\s+exec\b|oz\s+agent\s+run\b|hermes\s+(?:chat\b|.*?-z\b)|"""
    r"""opencode\s+(?:.*?\s)?run\b|cline\s+.*(?:--plan|--auto-approve|\$wrapped)|"""
    r"""(?:claude|codex|devin|agy|pi|droid|opencode|cline|hermes)\s+--model\b)"""
)
WRAPPED = re.compile(r'(?:_keycard_exec\s|"\$\{KEYCARD_CMD\[@\]\}")')
BUILD = re.compile(r'^(?:local )?(?:cmd|SESSION_LAUNCH|LAUNCH|launch)=.*')
SKIP = re.compile(r'^(?:\{\s*|\w+\)\s*|then\s+|else\s+)?(?:#|echo |printf |die |_route_refuse )')


def bypass(line):
    line = line.split("  #", 1)[0].strip()
    if SKIP.match(line):
        return False
    # A complete line is important: "wrapped ... ; codex exec" is two launches.
    if re.match(r"^(?:exec |nohup )?(?:codex|claude|devin|agy|hermes|droid|pi|opencode|cline)(?:$| +-[^-])", line):
        return True
    for segment in re.split(r"\s*(?:;|&&|\|\|)\s*", line):
        segment = segment.lstrip()
        if SKIP.match(segment) or "--help" in segment:
            continue
        if BUILD.match(segment) or not WORKER.search(segment):
            continue
        if not WRAPPED.search(segment):
            return True
    return False


def check():
    for snippet in ("codex exec -m x task", "env FOO=bar claude -p task",
                    'devin --model "$model" -p "$prompt"', "nohup opencode run -m x",
                    "agy -p task", "exec droid exec task", "pi -p msg", "oz agent run task"):
        if not bypass(snippet):
            raise SystemExit("launch check missed a synthetic bypass")
    errors = []
    for path in ROOT.rglob("*.sh"):
        if "tests" in path.relative_to(ROOT).parts:
            continue
        source = path.read_text().replace("\\\n", " ")
        for n, line in enumerate(source.splitlines(), 1):
            if bypass(line):
                errors.append(f"{path.name} logical line {n}")
    for file, required in {
        "run-or-model.sh": ['exec "${KEYCARD_CMD[@]}" claude'],
        "run-or-codex.sh": ['exec "${KEYCARD_CMD[@]}" codex exec'],
        "lib/keycard.sh": ['_keycard_vector "$lane"', 'KEYCARD_CMD=(python3 -I', '"${KEYCARD_CMD[@]}" "$@"'],
        "lib/lane-opencode.sh": ['_keycard_exec opencode env'],
        "lib/plan-probe-tui.sh": ['_keycard_vector "$id"'],
        "lib/plan-probe.sh": ['_keycard_vector agy'],
        "lib/cloudrun.sh": ['cmd=("${KEYCARD_CMD[@]}" "${cmd[@]}")'],
        "lib/leanlaunch.sh": ['_session_launch_short "$pane_command"'],
        "outsourcerer.sh": ['pane_command="$(_keycard_pane', 'launch="$(_keycard_pane',
                            'LAUNCH=("${KEYCARD_CMD[@]}" "${LAUNCH[@]}")',
                            '_keycard_exec cursor "$cur"', '_keycard_exec http curl', '_keycard_second "$1" "$2"'],
        "lib/loop_runtime.sh": ["_keycard_vector check"],
    }.items():
        for needle in required:
            if needle not in (ROOT / file).read_text():
                errors.append(f"{file} missing {needle}")
    if errors:
        sys.exit("Check unfiltered engine launches in " + ", ".join(errors))


if __name__ == "__main__":
    check()
