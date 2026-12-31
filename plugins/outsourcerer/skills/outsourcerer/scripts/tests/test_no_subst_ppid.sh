#!/usr/bin/env bash
# Inside $(...), bash 3.2 forks a subshell before running `sh`, so `$(sh -c 'echo $PPID')`
# names that short-lived subshell, not the calling shell. Bash 5 skips the extra fork, so the
# mistake only shows on a Mac. `$(exec sh -c 'echo $PPID')` names the caller in both.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
pass=0; fail=0
ok()  { echo "PASS: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }

scan() { grep -nE '\$\([[:space:]]*sh[[:space:]]+-c[^)]*PPID' "$@" 2>/dev/null | grep -vE '^([^:]+:)?[0-9]+:[[:space:]]*#'; }

hits="$(cd "$ROOT" && scan *.sh lib/*.sh tests/*.sh | grep -v '^tests/test_no_subst_ppid.sh:')"
[ -z "$hits" ] && ok "no \$(sh -c ... PPID) without exec" || bad "use \$(exec sh -c 'echo \$PPID'):
$hits"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
printf '%s\n' 'me="$(sh -c "echo \$PPID")"' "kill -STOP \"\$(sh -c 'echo \"\$PPID\"')\"" > "$T/bad.sh"
printf '%s\n' 'me="$(exec sh -c "echo \$PPID")"' "sh -c 'echo \"\$PPID\"' > f" '# $(sh -c "echo $PPID")' > "$T/good.sh"
[ "$(scan "$T/bad.sh" | wc -l | tr -d ' ')" = 2 ] && ok "scan catches the subshell probe" || bad "scan missed: $(scan "$T/bad.sh")"
[ -z "$(scan "$T/good.sh")" ] && ok "scan passes exec, a direct child and comments" || bad "false positive: $(scan "$T/good.sh")"

# The behaviour the rule rests on, under whichever bash runs this suite.
caller="$(bash -c 'echo "$$ $(exec sh -c "echo \$PPID")"')"
set -- $caller
[ "$1" = "$2" ] && ok "exec form names the calling shell ($BASH_VERSION)" || bad "exec form gave $2, caller $1"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
