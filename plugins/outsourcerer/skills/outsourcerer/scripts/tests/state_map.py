"""Compare docs/STATE-MACHINES.md with the states the code writes. Prints one line per problem.

usage: state_map.py <map.md> <scripts-dir>
"""
import pathlib
import re
import sys

WORD = r"([a-z][a-z_-]*\??)"
JSON_STATE = r'(?<!check)\.state *= *\\?"' + WORD + r'\\?"'
# How each machine writes its state in the code.
WRITES = {
    "remote_check": r'\.check(?:\.state=|=\{[^}]*?state:)"' + WORD + '"',
    "owner": r'\bowner_state="?' + WORD,
    "owner_view": r"(?:printf '|_OLS_ST=)" + WORD + r"\b",
    "stop_guard": r'decision:"' + WORD + '"',
    "send_queue": r'\.(msg|sending)\b',
    "cloud_start": r'\$\d\.(orphan)\b',
    "proof_round": r'\.(stopped) = \(\.fails >= \$max\)',
    "lease": r'\b(?:lease_)?state[:=]\s*"' + WORD + '"',
    "plan_mode": r'\.mode = "' + WORD + r'"|_pa_enroll "\$[^"]+" (on|check)\b',
    "plan_view": r'\bPA_ST=' + WORD,
    "team": r'team\["state"\] = "' + WORD + '"',
    "team_worker": r'worker\["state"\] = "' + WORD + '"',
    "acp_session": r'\bsession\.state = "' + WORD + r'"',
    "t3": r'phase\(job, info, "' + WORD + r'"|state, note = "' + WORD + r'"',
    "discovery": r'\bresult\["state"\] = "' + WORD + r'"',
    "hub_answer": r'\breturn "' + WORD + r'"',
    "difference": r'coverage\["assignment"\] = "' + WORD + r'"',
    "room_lifetime": r"\broomState = '" + WORD + "'",
    "room_record": r"\brecordState = '" + WORD + "'",
    "room_notice": r"\bnoticeState = '" + WORD + "'",
    "room_member": r"\.memberState = '" + WORD + "'",
    "room_invite": r"\.inviteState = '" + WORD + "'",
    "room_message": r"\.messageState = '" + WORD + "'",
    "room_question": r"(?:questionState:\s*|question\(key, name, )'" + WORD + "'",
    "room_agent": r"\bagentState\s*(?:=(?!=)|:)\s*'" + WORD + "'",
    "consent": r'\bOSRC_CLOUD_CONSENT=' + WORD + r'\b',
    "sweep": r'\bstate = "' + WORD + r'"',
    "inventory": r'row\["group"\] = "' + WORD + r'"',
    "folder": r'\b\w+\["state"\]\s*=\s*"' + WORD + r'"',
    "waitfor": r'record\["state"\] = "' + WORD + r'"',
    "observation": r'verdict = "' + WORD + '"',
    "admission": r'_osrc_admit_record ' + WORD + r'\b',
    "devin_harvest": r'_dv_harvest_warn ' + WORD + r'\b',
    "load_plan": r'\bstate = "' + WORD + r'"|\breturn "' + WORD + r'", \w+, ""',
    "card": r'\bstatus="' + WORD + r'"',
    "job": r'echo "?' + WORD + r'"? > "\$(?:jd|1)/status"',
    "loop_ladder": r'data\["phase"\] = "' + WORD + r'"',
    "loop": r"(?:\bstate=\"" + WORD + r"\"|printf '" + WORD + r"\\n' > \"\$(?:d|ldir)/state\")",
    "verdict": r"printf '?(passed|failed|blocked)\b",
    "task": JSON_STATE,
    "rules": r'\["state"\] = "' + WORD + r'"',
    "decision_memory": r'\bstate = "' + WORD + r'"',
    "review": JSON_STATE,
    "sent": JSON_STATE,
    "hosted": JSON_STATE,
    "lane": r"printf (live|ready|done|failed|gone)\b",
}
# Only these functions count, where the same words mean something else in the rest of the file.
INSIDE = {"loop": {"cmd_loop", "cmd_loop_escalate", "_loop_claim", "_loop_ladder_launch", "_loop_ladder_open"},
          "hub_answer": {"answer_state"}}
# Lines that write some machine's state; a file with one must be on the map.
ANY_WRITE = re.compile(JSON_STATE + r'|(?:echo|printf)[^|#]*> *"\$\w+/(?:state|status)"')
HEAD = re.compile(r"<!-- machine: (\w+); files: ([^;]+); start: (\S+); final: ([^;]*?)(?:; derived: ([^;]*?))? -->")


def code_lines(path):
    text = path.read_text(encoding="utf-8", errors="replace")
    return [line for line in text.splitlines() if not line.lstrip().startswith("#")]


def written(machine, files):
    found = set()
    for path in files:
        function = ""
        for line in code_lines(path):
            opened = re.match(r"def (\w+)\(" if path.suffix == ".py" else r"(\w+)\(\)", line)
            function = opened[1] if opened else function
            if machine in INSIDE and function not in INSIDE[machine]:
                continue
            for match in re.finditer(WRITES[machine], line):
                found.update(group for group in match.groups() if group)
    return found


def rows(block):
    for line in block.splitlines():
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if line.startswith("|") and len(cells) == 4 and cells[0] != "From" and not cells[0].startswith("-"):
            yield cells


def check(doc, scripts):
    text = doc.read_text(encoding="utf-8")
    sources = [p for p in scripts.glob("*.sh")] + [p for p in (scripts / "lib").glob("*.sh")]
    functions = set(re.findall(r"^(\w+)\(\)", "\n".join(p.read_text(encoding="utf-8", errors="replace") for p in sources), re.M))
    heads = list(HEAD.finditer(text))
    for path in (scripts / "lib/room").glob("*.mjs"):
        functions.update(re.findall(r"^\s*(?:export )?(?:async )?function (\w+)\(", path.read_text(encoding="utf-8"), re.M))
    problems = [f"{name}: machine missing from the map" for name in WRITES if name not in {h[1] for h in heads}]
    for index, head in enumerate(heads):
        name, start, final, derived = head[1], head[3], set(head[4].split()), set((head[5] or "").split())
        if name not in WRITES:
            problems.append(f"{name}: no rule for finding its writes")
            continue
        end = text.find("\n## ", head.end())
        table = list(rows(text[head.end(): end if end > 0 else len(text)]))
        states = {start} | final | {row[0] for row in table} | {row[2] for row in table}
        files = [scripts / f for f in head[2].split()]
        code = written(name, files)
        owners = functions.copy()
        for path in files:
            if path.suffix == ".py":
                source = path.read_text(encoding="utf-8")
                owners.update(re.findall(r"^def (\w+)\(", source, re.M))
                if name == "folder":
                    # Saving new merge evidence appends a claim without changing its state.
                    documented = {row[3].strip("`") for row in table}
                    for body in re.split(r"(?m)^def ", source)[1:]:
                        writer = body.partition("(")[0]
                        if re.search(r"(?m)^ +append\(stream,", body) and writer not in documented:
                            problems.append(f"folder: journal writer '{writer}' missing from the map")
        problems += [f"{name}: the code writes '{s}', the map does not have it" for s in sorted(code - states)]
        problems += [f"{name}: the map has '{s}', nothing writes it" for s in sorted(states - code - derived)]
        reached, left = {start}, True
        while left:
            left = {row[2] for row in table if row[0] in reached} - reached
            reached |= left
        problems += [f"{name}: '{s}' cannot be reached from '{start}'" for s in sorted(states - reached)]
        exits = {row[0] for row in table if row[2] != row[0]}
        if final:
            problems += [f"{name}: '{s}' has no way out and is not final" for s in sorted(states - exits - final)]
        for row in table:
            owner = row[3].strip("`")
            if owner not in owners:
                problems.append(f"{name}: {row[0]} -> {row[2]} names '{owner}', which is not a function")
    for path in sources:
        relative = path.relative_to(scripts).as_posix()
        if f"`{relative}`" not in text and not any(relative in h[2].split() for h in heads):
            if any(ANY_WRITE.search(line) for line in code_lines(path)):
                problems.append(f"{relative}: writes a state and is not on the map")
    return problems


if __name__ == "__main__":
    found = check(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
    print("\n".join(found) or "OK")
    sys.exit(1 if found else 0)
