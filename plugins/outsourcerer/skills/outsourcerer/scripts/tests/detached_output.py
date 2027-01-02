"""List detached subshells that do not close the saved copies of their caller's output."""
import pathlib
import re
import sys

# Blocks the same function waits for: its caller is meant to stay until they end.
WAITED = {"_timeout", "_wake_notify_external", "_osrc_notify_send"}
root = pathlib.Path(sys.argv[1])
found, bad = 0, []
for path in [*sorted(root.glob("*.sh")), *sorted((root / "lib").glob("*.sh"))]:
    lines = path.read_text(encoding="utf-8").split("\n")
    function = ""
    start = 0
    for i, line in enumerate(lines):
        head = re.match(r"([A-Za-z_]\w*)\(\)", line)
        if head:
            function, start = head.group(1), i
        if line.lstrip().startswith("#") or not re.search(r"\).*>\s*/dev/null 2>&1( </dev/null)? &$", line):
            continue
        # The block opens at the nearest "( " at line start or after && / ||, and not one that
        # a nested block closed on its own line.
        opener = next((j for j in range(i, start - 1, -1)
                       if re.search(r"(^\s*|&& |\|\| )\((\s|$)", lines[j])
                       and (j == i or not re.search(r"\) & ", lines[j]))), i)
        found += 1
        if function not in WAITED and "close_fds" not in "\n".join(lines[opener:i + 1]) \
                and "exec $i>&-" not in line:
            bad.append(f"{path.relative_to(root)}:{opener + 1} {function}")
print(f"{found} detached blocks, {len(bad)} keep the caller's output" + "".join("\n  " + b for b in bad))
sys.exit(bool(bad))
