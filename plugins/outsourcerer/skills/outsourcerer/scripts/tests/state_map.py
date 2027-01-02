"""Compare docs/STATE-MACHINES.md with the states the code writes. Prints one line per problem.

usage: state_map.py <map.md> <scripts-dir>
"""
import ast
import pathlib
import re
import sys

WORD = r"([a-z][a-z_-]*\??)"
JSON_STATE = r'(?<!check)\.state *= *\\?"' + WORD + r'\\?"'
# How each machine writes its state in the code.
WRITES = {
    "background": r'result="(started)"|(?P<finished>row.update\(finished=)',
    "supervise_stop": (r'(?P<starting>born="\$\(_sv_birth "\$\$")'
                       r'|(?P<waiting>mktemp "\$wdir/ready\.)'
                       r'|(?P<requested>mv "\$ticket" "\$dir/stop\.)'
                       r'|(?P<stopped>mv "\$stopmark" "\$wdir/done\.)'
                       r'|(?P<finished>rm -f "\$w" "\$wdir/armed\.\$\$" "\$ticket")'
                       r'|(?P<failed>signalled=1)'),
    "result": (r'state="(pending)"|\["state"\] = "(read)"|(?P<handled>del records\[key\])'),
    "task_clock": r'(?P<waiting>"ready_since": min\()|(?P<inactive>if reason == "ready" else None)',
    "survival": r'\["state"\] = "' + WORD + '"',
    "fleet_main": r'_main_state ' + WORD + r'|(?P<expired>keep = retained_mains\(mains\))',
    "fleet_message": r'_main_receipt ' + WORD + r'|(?P<expired>os\.unlink\(path\))',
    "drive": r'\btransition\("' + WORD + r'"\)',
    "repro": r'\btransition\("' + WORD + r'"\)',
    "main_wait": r'wait\["phase"\] = "' + WORD + '"',
    "watcher": r'\b_ws_state=' + WORD + r'\b',
    "screen_cache": (r'(?P<fresh>mv -f "\$pf\.\$\$" "\$pf")'
                     r'|(?P<stale>hub/cache/scr/\.wanted)'),
    "strays": r'(?P<traced>mv -f "\$new" "\$1/children")|(?P<none>: > "\$1/children"|mv -f "\$new" "\$1/children\.none")',
    "export": (r'(?P<warming>self\.warming = True)|(?P<running>self\.export_lock\.acquire)'
               r'|(?P<cached>self\.cache = data)|(?P<failed>self\.export_error = msg)'),
    "probe": (r'(?P<fresh>mv -f "\$f\.\$\$" "\$f")|(?P<failed>"ok":false)'
              r'|(?P<stale>_osrc_probe_refresh_bg "\$id")|(refresh_failed):'),
    "proof_stamp": r'(?P<passed>\bok=true)|(?P<failed>\bok=false)|(?P<missing>_osrc_proof_locked "\$1" _osrc_proof_clear_lane)',
    "session_consent": r"printf '(granted):",
    "wake": r'(?P<queued>_state_append "\$OSRC_WAKE_QUEUE")|(?P<acked>_state_append "\$OSRC_WAKE_ACK")',
    "connection": r'S\.(dead) = true|(?P<live>S\.lastGood = now\(\))',
    "cleanup_ack": r'cleanup/(ask-ack)',
    "reminder": r'hub/(card-nag)|underused\.(seen)',
    "escalation": r'\bstatus(?::| = )"' + WORD + '"',
    "landing": r'_land_json ' + WORD + r'|verdict:"(conflict|landed)"|\bverdict=(conflict|merge_failed)\b|\.delivered=\\"' + WORD + r'|\.(land_intent)=',
    "plan_clash": r'(?P<clean>return \[\])|(?P<clash>return \[p.decode)|(?P<sent>: > "\$sent")',
    "done_cache": r'\bstate=' + WORD,
    "registry": r'_session_registry_append (?:start|effort|end) \S+ \S+ \S+ ' + WORD,
    "obligation": r'state:"(pending)",pid:\$pid,pid_start:\$start|_obligation_append "\$\w+" "\$\w+" ' + WORD,
    "inbox": r'\$1\.(read)\b',
    "screen": r'(?:_osrc_scr_set |OSRC_SCR_STATE=)' + WORD,
    "allowance": r'\bstate=' + WORD,
    "account_reserve": r'(?P<off>name = "off")|(?P<protected>replace\(path, name\))',
    "github_turn": (r'(?P<queued>queue\[lane\] = now)|(?P<idle>del queue\[lane\])'
                    r'|(?P<expired>del queue\[first\])'),
    "github_reading": r'(?P<fresh>data\.update\(rate, read_at=now)|(?P<retry>data\["retry"\] = now \+ RETRY|retry=retry)',
    "park": r'_posture_set "\$lane" "(down)"',
    "limit_claim": r'_osrc_limit_take ' + WORD + r'|\.step="' + WORD + '"',
    "disk_pause": (r'\.(resuming)\.|_osrc_disk_keepalive "\$jd" "(paused)\b'
                   r'|(?P<recorded>_osrc_disk_rec_write "\$copy" "\$content")'),
    "diskcode": r'(?P<offered>> "\$d/override\.code")|(?P<used>> "\$d/override\.taken\.\$code")',
    "cleanup": r"printf '([A-Z]+)\\t",
    "orch_view": r'\bstate=' + WORD,
    "project_report": r"(?<=\|)" + WORD + r"(?=[|)])",
    "hub_audience": r'(?:\["ask"\] = "|ask="| if owner else ")' + WORD + '"',
    "shipping": r'''(?:\["status"\] = |["']?status["']?:\s*)["']''' + WORD,
    "refresh": r"dataset\.state = '" + WORD,
    "advice": r'(?:\\nstatus=|meta\.update\(status=")' + WORD,
    "remote_check": r'\.check(?:\.state\s*=\s*|\s*=\s*\{[^}]*?state:\s*)"' + WORD + r'"|(?P<absent>\bcheck:\s*null\b)',
    "owner": r'(?P<owned>: > "\$OSRC_HOME/owners/\$s/\$1")',
    "owner_view": r"(?:printf '|_OLS_ST=)" + WORD + r"\b",
    "stop_guard": r'decision:"' + WORD + '"',
    "send_queue": (r'\.(msg)\b|tag="(claimed|submitting)\.'
                   r'|_sendq_review "\$\w+" (uncertain|damaged)\b|_sendq_move .*"\$review/(dropped)"'),
    "cloud_start": r'\$\d\.(orphan)\b|_cloudrun_claim_write "\$\w+" "\$\w+" ' + WORD,
    "proof_round": r'\.(stopped) = \(\.fails >= \$max\)',
    "lease": r'(?P<held>holder:\$h,ttl:\$ttl,until:)',
    "plan_mode": r'\.mode = "' + WORD + r'"|_pa_enroll "\$[^"]+" (on|check)\b',
    "plan_view": r'\bPA_ST=' + WORD,
    "team": r'team\["state"\] = "' + WORD + '"',
    "team_worker": r'worker\["state"\] = "' + WORD + '"',
    "acp_session": r'\bsession\.state = "' + WORD + r'"',
    "t3": r'phase\(job, info, "' + WORD + r'"|state, note = "' + WORD + r'"',
    "discovery": r'\bresult\["state"\] = "' + WORD + r'"',
    "choice_reply": r'(?:rec\["state"\] = |relayed_by="page", state=)"' + WORD + r'"(?: if .* else "' + WORD + r'")?',
    "hub_answer": r'\breturn "' + WORD + r'"',
    "difference": r'coverage\["assignment"\] = "' + WORD + r'"',
    "sharing": r'\b(?:decision|share)=' + WORD,
    "finding": r'"finding": "' + WORD + '"',
    "bench_sharing": r'run\["state"\] = "' + WORD + '"',
    "room_lifetime": r"\broomState = '" + WORD + "'",
    "room_record": r"\brecordState = '" + WORD + "'",
    "room_notice": r"\bnoticeState = '" + WORD + "'",
    "room_member": r"\.memberState = '" + WORD + "'",
    "room_invite": r"\.inviteState = '" + WORD + "'",
    "room_message": r"\.messageState = '" + WORD + "'",
    "room_question": r"(?:questionState:\s*|question\(key, name, )'" + WORD + "'",
    "room_agent": r"\bagentState\s*(?:=(?!=)|:)\s*'" + WORD + "'",
    "consent": r'\bOSRC_CLOUD_CONSENT=' + WORD + r'\b',
    "sweep": (r'\bstate = "' + WORD + r'"|confirmation = "disk sweep ' + WORD + r'"'
              r'|(?:save\(file, |stream\.write\()b"disk sweep ' + WORD + r'\\n"'),
    "inventory": r'row\["group"\] = "' + WORD + r'"',
    "folder": r'\b\w+\["state"\]\s*=\s*"' + WORD + r'"',
    "waitfor": r'record\["state"\] = "' + WORD + r'"',
    "observation": r'verdict = "' + WORD + '"',
    "admission": r'_osrc_admit_record ' + WORD + r'\b',
    "devin_harvest": r'_dv_harvest_warn ' + WORD + r'\b',
    "load_plan": r'\bstate = "' + WORD + r'"|\breturn "' + WORD + r'", \w+, ""',
    "card_life": r'\bstate = "' + WORD + r'"(?: if .* else "' + WORD + '")?',
    "question_life": r'\breturn "' + WORD + r'"|(?P<current>\breturn "", 0\b)',
    "card": r'\bstatus="' + WORD + r'"',
    "job": r'echo "?' + WORD + r'"? > "\$(?:jd|1)/status"',
    "loop_ladder": r'data\["phase"\] = "' + WORD + r'"',
    "loop": r"(?:\bstate=\"" + WORD + r"\"|printf '" + WORD + r"\\n' > \"\$(?:d|ldir)/state\")",
    "model_evidence": r'\bstate=' + WORD,
    "verdict": r"printf '?(passed|failed|blocked)\b",
    "task": JSON_STATE,
    "rules": r'\["state"\] = "' + WORD + r'"',
    "mistakes": r'(?:\["status"\] = "|setdefault\("status", "|update\(status=")' + WORD + r'"',
    "decision_memory": r'\bstate = "' + WORD + r'"',
    "choices": r'\bstate = "' + WORD + r'"',
    "choice_files": r'(?P<recorded>dict\(data, files=files\))',
    "review": JSON_STATE + r'|\bstate:"(queued)"',
    "sent": JSON_STATE + r'|(?P<local>_bg_on="")',
    "hosted": JSON_STATE + r'|_mhost_end "\$id" ' + WORD,
    "lane": r"printf (live|ready|done|failed|gone)\b",
}
# Only these functions count, where the same words mean something else in the rest of the file.
INSIDE = {"card_life": {"life", "settle"}, "question_life": {"question_left"},
          "plan_clash": {"combine", "_plan_clash_events"},
          "loop": {"cmd_loop", "cmd_loop_escalate", "_loop_claim", "_loop_ladder_launch", "_loop_ladder_open"},
          "hub_answer": {"answer_state"}, "project_report": {"cmd_hub_report"}}
# What a person sees as waiting or working. Each needs an answer to "and when its session ends?".
SHOWN = {"result", "project_report", "card", "hub_audience", "card_life", "question_life", "orch_view", "main_wait",
         "fleet_main", "registry", "job", "task", "review", "lane", "hub_answer", "choice_reply",
         "remote_check", "t3", "connection"}
# Lines that write some machine's state; a file with one must be on the map.
ANY_WRITE = re.compile(
    r'\.(?:state|status|phase)\s*=(?!=)|[{,]\s*["\x27]?(?:state|status|phase)["\x27]?\s*:\s*["$]'
    r'|(?:echo|printf)[^|#]*>+\s*["\x27]?[^ \n;]+/(?:state|status|phase)\b'
    r'|(?:\\n|\b)(?:state|status|phase)=["\x27]?[a-z][a-z_-]*\b')
FIELD = r'(?:state|status|phase|\w+_(?:state|status|phase)|\w+(?:State|Status|Phase))'
JS_WRITE = re.compile(
    rf'''(?:\b{FIELD}|\[\s*['"]{FIELD}['"]\s*\])\s*(?:=|\?\?=|\|\|=|&&=)(?!=|>)'''
    rf'''|[{{,]\s*(?:['"]{FIELD}['"]|{FIELD})\s*:'''
    rf'''|\.set\s*\(\s*['"]{FIELD}['"]\s*,'''
    r'''|\b(?:append|write)File(?:Sync)?\s*\([^,;]*?['"\x60/](?:state|status|phase)['"\x60]''')
JS_EXT = {".js", ".mjs", ".cjs"}
HEAD = re.compile(r"<!-- machine: (\w+); files: ([^;]+); start: (\S+); final: ([^;]*?)(?:; derived: ([^;]*?))? -->")


def python_writer(source):
    """Distinguish stores from lookups, comparisons, annotations and comments."""
    def field(name):
        return isinstance(name, str) and re.fullmatch(FIELD, name)

    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Dict) and any(field(getattr(k, "value", None)) for k in node.keys):
            return True
        if isinstance(node, ast.keyword) and field(node.arg):
            return True
        if isinstance(getattr(node, "ctx", None), ast.Store):
            if isinstance(node, ast.Attribute) and field(node.attr):
                return True
            if isinstance(node, ast.Name) and field(node.id):
                return True
            if isinstance(node, ast.Subscript):
                key = node.slice
                if sys.version_info < (3, 9) and isinstance(key, ast.Index):
                    key = key.value
                if field(getattr(key, "value", None)):
                    return True
        if isinstance(node, ast.Call):
            call = getattr(node.func, "attr", getattr(node.func, "id", ""))
            if call in {"write_text", "write_bytes", "open", "setattr", "setdefault"}:
                if call == "open" and not any(
                        isinstance(v, ast.Constant) and isinstance(v.value, str) and re.fullmatch("[wax][bt+]?", v.value)
                        for v in node.args + [kw.value for kw in node.keywords]):
                    continue
                if any(isinstance(n, ast.Constant) and isinstance(n.value, str)
                       and field(n.value.rsplit("/", 1)[-1]) for n in ast.walk(node)):
                    return True
    return False


def writes_state(path):
    if path.suffix == ".py":
        return python_writer(path.read_text(encoding="utf-8"))
    if path.suffix in JS_EXT:
        source = path.read_text(encoding="utf-8")
        source = re.sub(r'(?m)^\s*//[^\n]*|/\*[\s\S]*?\*/', '', source)
        return JS_WRITE.search(source)
    return any(ANY_WRITE.search(line) for line in code_lines(path))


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
            if machine == "project_report" and not line.strip().startswith('case "$st" in'):
                continue
            for match in re.finditer(WRITES[machine], line):
                # Named captures identify a file marker or a field instead of a literal state.
                if match.lastgroup:
                    found.add(match.lastgroup)
                else:
                    found.update(group for group in match.groups() if group)
    return found


def rows(block):
    for line in block.splitlines():
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if line.startswith("|") and len(cells) == 4 and cells[0] != "From" and not cells[0].startswith("-"):
            yield cells


def check(doc, scripts):
    text = doc.read_text(encoding="utf-8")
    sources = list(scripts.glob("*.sh")) + sorted(
        p for p in (scripts / "lib").rglob("*") if p.suffix in JS_EXT | {".py", ".sh"} and p.is_file())
    functions = set(re.findall(r"^(\w+)\(\)", "\n".join(
        p.read_text(encoding="utf-8", errors="replace") for p in sources if p.suffix == ".sh"), re.M))
    heads = list(HEAD.finditer(text))
    problems = [f"{name}: machine missing from the map" for name in WRITES if name not in {h[1] for h in heads}]
    for head in heads:
        name, start, final, derived = head[1], head[3], set(head[4].split()), set((head[5] or "").split())
        if name not in WRITES:
            problems.append(f"{name}: no rule for finding its writes")
            continue
        end = text.find("\n## ", head.end())
        table = list(rows(text[head.end(): end if end > 0 else len(text)]))
        states = {start} | final | {row[0] for row in table} | {row[2] for row in table}
        files = [scripts / f for f in head[2].split()]
        code = written(name, files)
        required = {
            "task": [("done", "done", "_review_revisions"), ("failed", "done", "_review_force_done")],
            "landing": [("land_intent", "pending", "recover_sync")],
            "choice_files": [("unknown", "recorded", "save_files")],
            "lane": [("live", "live", "_osrc_lane_evidence_error")],
            "account_reserve": [("protected", "protected", "_osrc_account_rank")],
            "registry": [(s, s, "_osrc_session_relaunch_gated") for s in ("started", "running", "advisory")],
        }
        for before, after, handler in required.get(name, []):
            if not any(src == before and dst == after and owner.strip("`") == handler
                       for src, _, dst, owner in table):
                problems.append(f"{name}: missing {before} -> {after} in {handler}")
        preserved = {"plan_view": ("moving", "_pa_eval"),
                     "inbox": ("unread", "_ol_mail_render"),
                     "plan_clash": ("sent", "_plan_clash_events"),
                     "reminder": ("due", "_sv_underused"),
                     "task": ("done", "_plan_assignments_ok")}
        if name in preserved:
            state, handler = preserved[name]
            if not any(src == dst == state and owner.strip("`") == handler
                       for src, _, dst, owner in table):
                problems.append(f"{name}: missing {state} self-transition in {handler}")
        if name == "task":
            waits = [event for src, event, dst, owner in table
                     if src == dst == "todo" and owner.strip("`") == "_plan_can_claim"]
            if len(waits) < 2 or not any("receipt" in event for event in waits):
                problems.append("task: receipt waits and cash holds must preserve unclaimed work")
            for state in ("failed", "canceled"):
                if not any(src == state and dst == "todo" and owner.strip("`") == "_task_cli_retry"
                           for src, _, dst, owner in table):
                    problems.append(f"task: missing manual retry from {state}")
            refunds = {dst for src, _, dst, owner in table
                       if src == "running" and owner.strip("`") == "_task_refund_launch"}
            if refunds != {"todo", "held"}:
                problems.append("task: resource refusals need both delayed retry and hold")
        if name == "sweep" and start != "off":
            problems.append("sweep: a missing switch must start off")
        if name == "task":
            for state, handler in (("verifying", "_review_current_locked"),
                                   ("verifying", "_review_manual_current"),
                                   ("done", "_review_reconcile_locked")):
                if not any(src == state and dst == "todo" and owner.strip("`") == handler
                           for src, _, dst, owner in table):
                    problems.append(f"task: missing stale review transition from {state} in {handler}")
        # A crash after saving a pass leaves the check in the same state.
        # Reachability alone cannot detect a missing recovery transition.
        if name == "remote_check" and not any(
                src == dst == "done" and owner.strip("`") == "_osrc_lane_review_pass"
                for src, _, dst, owner in table):
            problems.append("remote_check: missing retry after a saved pass")
        owners = functions.copy()
        for path in files:
            if path.suffix in JS_EXT:
                owners.update(re.findall(r"^\s*(?:export )?(?:async )?function (\w+)\(", path.read_text(encoding="utf-8"), re.M))
            if path.suffix == ".py":
                source = path.read_text(encoding="utf-8")
                owners.update(re.findall(r"^\s*(?:async )?def (\w+)\(", source, re.M))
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
    code_names = {name for p in sources if p.suffix == ".py"
              for name in re.findall(r"^\s*(?:async )?def (\w+)\(", p.read_text(encoding="utf-8"), re.M)}
    code_names |= {name for p in sources if p.suffix in JS_EXT
               for name in re.findall(r"^\s*(?:export )?(?:async )?function (\w+)\(", p.read_text(encoding="utf-8"), re.M)}
    ends = text.partition("\n## When its session ends\n")[2].partition("\n## ")[0]
    answers = dict(re.findall(r"^\| (\w+) \| [^|]+ \| `(\w+)` \|$", ends, re.M))
    problems += [f"{name}: nothing says what happens when its session ends" for name in sorted(SHOWN - set(answers))]
    problems += [f"{name}: its ending names '{owner}', which is not a function"
                 for name, owner in answers.items() if owner not in functions | code_names]
    mapped = {file for head in heads for file in head[2].split()}
    notes = text.partition("\n## Readers and displays\n")[2].partition("\n## ")[0]
    readers = set(re.findall(r"^- `([^`]+)` (?:reads|displays|copies|reports) \S.+$", notes, re.M))
    for path in sources:
        relative = path.relative_to(scripts).as_posix()
        if relative not in mapped and relative not in readers:
            try:
                writer = writes_state(path)
            except SyntaxError as error:
                problems.append(f"{relative}: cannot inspect state writes: {error}")
                continue
            if writer:
                problems.append(f"{relative}: writes a state and is not on the map")
    return problems


if __name__ == "__main__":
    found = check(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
    print("\n".join(found) or "OK")
    sys.exit(1 if found else 0)
