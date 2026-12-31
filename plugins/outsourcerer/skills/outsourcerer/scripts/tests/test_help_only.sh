#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# Asking a launching verb for help prints help and starts nothing. `bg --help` once ran a real paid-plan job.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
tmp="$(mktemp -d "${TMPDIR%/}/osrc-help.XXXXXX")" || exit 1; trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/h" OSRC_HOME="$tmp/o"; mkdir -p "$HOME" "$OSRC_HOME"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }; bad() { echo "FAIL: $1"; fail=$((fail+1)); }
for v in run explore research edit yolo bg fanout continue image second-opinion advisors "session start" "bg edit" "run -m glm"; do
  for h in --help -h; do
    out="$(bash "$here/../outsourcerer.sh" $v "$h" 2>&1 </dev/null)"; rc=$?
    if [ "$rc" = 0 ] && grep -q 'Nothing was started' <<<"$out" && [ -z "$(ls -A "$OSRC_HOME/jobs" 2>/dev/null)" ]; then ok "$v $h"
    else bad "$v $h (rc $rc): $(head -2 <<<"$out")"; fi
  done
done
grep -q 'supervised background job' <<<"$(bash "$here/../outsourcerer.sh" bg --help)" && ok "bg describes itself" || bad "bg has no help text"
for v in "lane msg" "lane msg all" "session send" "session answer"; do
  for h in --help -h; do
    out="$(CLAUDE_CODE_SESSION_ID=asker bash "$here/../outsourcerer.sh" $v "$h" 2>&1 </dev/null)"; rc=$?
    if [ "$rc" = 0 ] && grep -q 'Nothing was sent' <<<"$out" && [ -z "$(ls -A "$OSRC_HOME/msgs" 2>/dev/null)" ]; then ok "$v $h"
    else bad "$v $h (rc $rc): $(head -2 <<<"$out")"; fi
  done
done
bash "$here/../outsourcerer.sh" exclude add --help >/dev/null 2>&1 </dev/null; rc=$?
[ "$rc" != 0 ] && [ ! -e "$OSRC_HOME/exclude" ] && ok "exclude add --help saves nothing" || bad "exclude add --help changed the list (rc $rc)"
. "$here/../lib/naming.sh"
_osrc_help_only lane msg all "try --help first" >/dev/null && bad "message text mentioning --help was taken for help" || ok "a message that mentions --help is sent"
_osrc_help_only session send run ls --help >/dev/null && bad "unquoted text ending in --help was taken for help" || ok "unquoted text ending in --help is sent"
_osrc_help_only run "explain what --help prints" >/dev/null && bad "task text mentioning --help was taken for help" || ok "a task that mentions --help is still a task"
_osrc_help_only fanout -- "a" --help >/dev/null && bad "text after -- was taken for help" || ok "text after -- is a task"
_osrc_help_only cancel --help >/dev/null && bad "a verb that launches nothing was intercepted" || ok "other verbs keep their own help"
# A script replaced while it runs: bash must not go on reading the new file once main returns.
mkdir "$tmp/swap"; { printf 'main() { printf "\\necho reread; (((\\n" >> "$0"; return 3; }\n'; tail -1 "$here/../outsourcerer.sh"; } > "$tmp/swap/s.sh"
out="$(bash "$tmp/swap/s.sh" 2>&1)"; rc=$?
[ "$rc" = 3 ] && [ -z "$out" ] && ok "a script replaced while it runs ends with its own result" || bad "replaced script (rc $rc): $out"
echo "help: $pass passed, $fail failed"; [ "$fail" = 0 ]
