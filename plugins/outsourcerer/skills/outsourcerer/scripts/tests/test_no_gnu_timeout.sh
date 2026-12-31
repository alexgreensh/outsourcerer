#!/usr/bin/env bash
# macOS ships no `timeout` command, so a suite that calls it skips the wait it guards
# and races the rest of its checks. Tests and scripts bound a command with perl alarm.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
pass=0; fail=0
ok()  { echo "PASS: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }

# A `timeout` in command position: line start, after ; & | ( or `then/do/else`, or after
# leading VAR=value assignments. Words like `--timeout 20` or "timeout 124" in a message
# are not commands and do not match.
scan() {
  grep -nE '^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*timeout[[:space:]]+[0-9]|(;|&&|\|\||\||\(|\bthen|\bdo|\belse)[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*timeout[[:space:]]+[0-9]' "$@" 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'
}

hits="$(cd "$ROOT" && scan *.sh lib/*.sh tests/*.sh | grep -v '^tests/test_no_gnu_timeout.sh:')"
[ -z "$hits" ] && ok "no GNU timeout in scripts or tests" || bad "GNU timeout (use perl -e 'alarm N; exec @ARGV'):
$hits"

# The scan must catch the shapes it exists for, and pass the look-alikes.
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
printf '%s\n' '(PATH="$PB:$PATH" X=1 timeout 60 bash wait)' 'timeout 5 sleep 9' 'a && timeout 3 b' > "$T/bad.sh"
printf '%s\n' 'osrc_lane_inbox --wait --timeout 20' 'bad "stall-kill 125, timeout 124"' '# timeout 5 x' "perl -e 'alarm 60; exec @ARGV' bash" > "$T/good.sh"
[ "$(scan "$T/bad.sh" | wc -l | tr -d ' ')" = 3 ] && ok "scan catches command-position timeout" || bad "scan missed: $(scan "$T/bad.sh")"
[ -z "$(scan "$T/good.sh")" ] && ok "scan ignores flags, messages and comments" || bad "false positive: $(scan "$T/good.sh")"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
