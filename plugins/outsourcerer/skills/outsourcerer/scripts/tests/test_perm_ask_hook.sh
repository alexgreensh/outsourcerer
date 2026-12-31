#!/usr/bin/env bash
# Exercise the safe-mode Bash hook with Claude's JSON input and output.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu -o pipefail
lib="$(cd "$(dirname "$0")/../lib" && pwd)"
python3 -I - "$lib/perm_ask_hook.py" <<'PY'
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

rows = r"""
ASK sort -uo f
ASK fd -Hx rm
ASK git grep -nO
ASK tail -qf
RUN cat <<'DOC'\ntail -qf log\n$(sort -uo f)\nDOC
RUN cat <<"END" > notes.txt\ntail -qf log\nEND
RUN cat <<\END\ntail -qf log\nEND
RUN cat <<-'END'\n	tail -qf log\n	END
ASK cat <<'DOC'\ntext\nDOC\ntail -qf log
ASK cat <<DOC\n$(tail -qf log)\nDOC
ASK bash <<'DOC'\ntail -qf log\nDOC
ASK cat <<'DOC' | sh\ntail -qf log\nDOC
ASK echo "cat <<'DOC'"\ntail -qf log\nDOC
ASK tree -ao file
ASK FOO=bar command env -i LC_ALL=C nohup time sort -uo f
ASK git -C 'a b' -c color.ui=false grep -nO
ASK find . | xargs -0 -n 1 fd -Hx rm
ASK echo ok; true && false || tail -qF x
ASK echo "$(sort -uo f)"
ASK sort -uo 'broken
ASK sort -u"o" 'broken
ASK echo `tail -qf logs`
ASK echo ok\n/usr/bin/sort -urofile
ASK true&fd -HIX tool
ASK false||tail -qf log
ASK git -Cdir -ck=v --no-pager grep -inOless pattern
ASK command -- env -u PATH time -p nohup tail -qF log
ASK xargs -I '{}' -P 2 sort -uo result '{}'
ASK sort -k2 '-uo' f
ASK sort -u\o f
ASK sort -u\\no f
ASK sort -u foo -ro out
ASK tree -Po '*.py' output
ASK tree -L2o file
ASK ruff check -qo report
ASK rspec -bo report
ASK eslint -vo report
ASK pyright -pw
ASK git grep -e O -nO
ASK echo $(git -C d grep -nO)
ASK echo $(sort -u"o" f)
ASK echo "$(echo $(fd -Hx rm))"
ASK sort $(echo foo) -uo f
ASK rspec -p -bo report
ASK echo ok # check\nsort -uo file
RUN echo 'broken
RUN echo "$(echo ok)"
RUN echo '$(sort -uo f)'
RUN echo ";" sort -uo f
RUN echo ok # sort -uo f
RUN echo ok 2>&1
RUN echo "$(sort -to)"
RUN echo $(git grep -n "fd -Hx")
RUN echo $(echo "sort -uo f")
RUN echo "$(rg -no x)"
RUN sort -k2o 'broken
RUN sort --key -uo
RUN sort -uk2o
RUN sort -t -uo
RUN tail -qn5f x
RUN fd -Heox
RUN fd -E -Hx
RUN fd -oalex
RUN git -C d grep -neO
RUN git grep -e -nO
RUN git grep -- -nO
RUN git status -nO
RUN tree -P -ao
RUN ruff check -o report
RUN rspec -efoo
RUN rspec -po
RUN eslint -fo
RUN pyright -p wow
RUN dotnet build -no file
RUN go build -vo file
RUN go test -co file
RUN command -v sort -uo file
RUN sort -- -uo f
RUN sort -o output
RUN sort -u foo bar
RUN sort -k2 -o1
RUN tail -5 x
RUN fd -H foo
RUN git grep -n "fd -Hx"
RUN echo "sort -uo f"
RUN rg -no x
RUN sort -k2o
RUN sort -to
RUN fd -eox
RUN tail -n5f
RUN git grep -eO
""".strip().splitlines()
for row in rows:
    want, command = row.split(" ", 1)
    event = {"tool_name": "Bash", "tool_input": {"command": command.replace(r"\n", "\n")}}
    out = subprocess.check_output([sys.executable, "-I", sys.argv[1]],
                                  input=json.dumps(event).encode())
    if want == "RUN":
        assert not out, (row, out)
    else:
        decision = json.loads(out)["hookSpecificOutput"]
        assert decision["hookEventName"] == "PreToolUse", row
        assert decision["permissionDecision"] == "ask", row
        assert decision["permissionDecisionReason"], row


def settings(folder, no_python=False):
    script = '''
    set -eu
    . ./perm.sh
    cd ..
    if [ "$1" = yes ]; then PATH="$2"; fi
    _osrc_perm_claude_args
    '''
    result = subprocess.run(["bash", "-c", script, "bash", "yes" if no_python else "no", str(folder)],
                            cwd=str(folder), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
    lines = result.stdout.decode().splitlines()
    assert lines[-2] == "--settings"
    return json.loads(lines[-1]), result.stderr.decode().splitlines()


with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="hook path ' ") as scratch:
    folder = Path(scratch).resolve()
    source = Path(sys.argv[1]).parent
    shutil.copyfile(source / "perm.sh", folder / "perm.sh")
    missing, warning = settings(folder)
    assert len(warning) == 1 and "fused flags are not covered" in warning[0], warning
    assert "hooks" not in missing and "Bash(sort -o*)" in missing["permissions"]["ask"]

    hook = folder / "perm_ask_hook.py"
    shutil.copyfile(source / hook.name, hook)
    (folder / "cat").symlink_to(shutil.which("cat"))
    assert settings(folder, no_python=True) == (missing, warning)

    config, errors = settings(folder)
    assert not errors and config["permissions"] == missing["permissions"]
    rule, = config["hooks"]["PreToolUse"]
    action, = rule["hooks"]
    assert rule["matcher"] == "Bash" and action["type"] == "command"
    assert shlex.split(action["command"]) == ["python3", "-I", str(hook)]
    out = subprocess.check_output(["/bin/sh", "-c", action["command"]],
                                  input=b'{"tool_name":"Bash","tool_input":{"command":"sort -uo f"}}')
    assert json.loads(out)["hookSpecificOutput"]["permissionDecision"] == "ask"

print("test_perm_ask_hook: %d passed, 0 failed" % (len(rows) + 3))
PY
