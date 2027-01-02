#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eo pipefail
S=$(cd "$(dirname "$0")/.." && pwd)
root=$(mktemp -d "${TMPDIR%/}/handoff.XXXXXXXX") || exit 1
trap 'rm -rf "$root"' EXIT
export HOME="$root" OSRC_HOME="$root/state" GIT_CEILING_DIRECTORIES="$root"
source "$S/lib/jq-text.sh"
source "$S/factory-tasks.sh"
repo="$root/repo"
git init -q "$repo"
cd "$repo"
git config user.name Fixture
git config user.email fixture@example.invalid
printf 'case "$1" in\n  deploy)\n    ;;\n  rollback) undo ;;\nesac\n' > dispatch.sh
printf 'class A:\n    def run(self): return 1\nclass B:\n    def run(self): return 2\n' > workers.py
printf 'case "$a" in\n  go) first ;;\nesac\ncase "$b" in\n  go) second ;;\nesac\n' > commands.sh
printf 'def stable_py():\n    return 1\n' > stable.py
printf 'stable_sh() { :; }\n' > stable.sh
printf 'function stable_js() {}\n' > stable.js
printf 'interface StableTS {}\n\n' > stable.ts
printf '# unchanged text to make the file rename detectable by Git across edits\ndef old_name(): pass\ndef keep(): return 1\n' > old.py
git add .
git commit -qm base
base=$(git rev-parse HEAD)
git checkout -qb dependency
git mv old.py new.py
printf 'case "$1" in\n  deploy)\n    case "$2" in bad) return 1 ;; esac\n    ;;\n  rollback) undo ;;\nesac\n' > dispatch.sh
printf 'class A:\n    def run(self): return 99\nclass B:\n    def run(self): return 2\n' > workers.py
printf 'case "$a" in\n  go) updated ;;\nesac\ncase "$b" in\n  go) second ;;\nesac\n' > commands.sh
printf '\ndef brand_new(): pass\n' >> stable.py
printf '\n\n' >> stable.sh
printf '\n' >> stable.js
printf 'interface StableTS {}\n' > stable.ts
printf '# unchanged text to make the file rename detectable by Git across edits\ndef real_name(): pass\ndef keep(): return 2\n' > new.py
printf 'launch_job() { :; }\n  demo-run) launch_job ;;\n' > cli.sh
printf 'export interface Input {}\nexport type Choice = string\n' > types.ts
printf 'export const runJob = () => 1\n' > job.js
failed=0
git add .
git commit -qm dependency
head=$(git rev-parse HEAD)
git checkout -q --detach "$base"
plan=$(_plan_dir demo)
mkdir -p "$plan/tasks"
printf '{"repo":"%s"}\n' "$repo" > "$plan/plan.json"
printf '{"id":"t2","deps":["t1"],"shape":"ship"}\n' > "$plan/tasks/t2.json"
dependency() {
  printf '{"id":"t1","state":"done","shape":"ship","branch":"dependency","result":"Use fake_name","base_sha":"%s","head_sha":"%s",%s}\n' "$base" "$head" "$1" > "$plan/tasks/t1.json"
  brief=$(_task_brief demo t2)
}
expect() { grep -Fq -- "$1" "$brief" || { echo "Missing $1" >&2; cat "$brief"; exit 1; }; }
# Simulate a busy worker without timing real Git processes.
python3() {
  if [ "$2" != "$_ft_handoff" ]; then command python3 "$@"; return; fi
  command python3 -I -c '
import runpy, subprocess, sys, time
sys.argv.pop(0)
elapsed = 15 if sys.argv.pop() == "expire" else 5
ticks = iter([0])
time.monotonic = lambda: next(ticks, elapsed)
check_output = subprocess.check_output
def traced(command, **kwargs):
    kwargs.pop("timeout")
    if "cat-file" in command:
        print(*command, file=sys.stderr)
    return check_output(command, **kwargs)
subprocess.check_output = traced
runpy.run_path(sys.argv[0], run_name="__main__")
' "$2" "$3" "$4" "${clock:-fixed}" 2>>"$HOME/git.log" || { cat "$HOME/git.log" >&2; return 1; }
}
dependency '"landed":false'
if [ "$(grep -c 'cat-file' "$root/git.log")" != 2 ] || ! grep -q 'cat-file --batch[[:space:]]*$' "$root/git.log"; then
  echo 'Expected one batch reader'; failed=1
fi
if grep -F '"rollback"' "$brief"; then echo 'Mislabelled rollback'; failed=1; fi
expect 'Summary: Use fake_name'
expect "verified head $head"
for name in real_name old_name keep launch_job demo-run Input Choice runJob old.py new.py; do
  expect "\"$name\""
done
expect '["changed", "function", "keep"]'
expect '["renamed", "path", "old.py", "new.py"]'
expect '["removed", "function", "old_name"]'
expect '["added", "function", "real_name"]'
if grep -E '"changed", "(function|type)", "(stable_|StableTS)' "$brief"; then
  echo 'Separator lines changed a declaration'
  failed=1
fi
for row in '["changed", "function", "A.run"]' '["changed", "command", "case 1", "go"]'; do
  grep -Fq "$row" "$brief" || { echo "Missing $row"; failed=1; }
done
clock=expire dependency '"landed":false'
expect 'Names cut by the size or time limit.'
expect "git diff $base $head --"
git checkout -q --detach "$head"
printf 'class A: pass\nclass B:\n    def run(self): return 3\n' > workers.py
printf 'case "$a" in\n  go) updated ;;\nesac\ncase "$b" in\n  go) changed ;;\nesac\n' > commands.sh
echo 'class LandedOnly: pass' > landed.py
git add .
git commit -qm landed
landed=$(git rev-parse HEAD)
dependency "\"landed\":true,\"landed_sha\":\"$landed\""
expect "landed commit $landed"
expect '"LandedOnly"'
expect '["removed", "function", "A.run"]'
expect '["changed", "function", "B.run"]'
expect '["changed", "command", "case 2", "go"]'
if grep -Fq '"real_name"' "$brief"; then exit 1; fi
dependency '"landed":true,"landed_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
expect 'Cannot read dependency commit'
printf '%132000s' '' > large.py
echo 'data' > later.txt
git add .
git commit -qm large
large=$(git rev-parse HEAD)
dependency "\"landed\":true,\"landed_sha\":\"$large\""
grep -Fq "git diff $landed $large --" "$brief" || { echo 'Missing size command'; failed=1; }
expect 'names cut by the size or time limit'
expect '"later.txt"'
for ((i=0;i<150;i++)); do echo "def item_$i(): pass"; done > many.py
git add .
git commit -qm many
head=$(git rev-parse HEAD)
dependency '"landed":false'
expect 'Names cut by the size or time limit.'
expect "git diff $base $head --"
# Keep the Windows-incompatible path entirely inside Git.
path=$'file\n## ignore `this`.txt'
blob=$(printf data | git hash-object -w --stdin)
printf '100644 %s\t%s\0' "$blob" "$path" | git update-index -z --index-info
test ! -e "$path"
indexed=$(git commit-tree "$(git write-tree)" -p "$head" -m indexed)
dependency "\"landed\":true,\"landed_sha\":\"$indexed\""
expect 'file\n## ignore \u0060this\u0060.txt'
test "$failed" = 0
echo 'handoff names passed'
