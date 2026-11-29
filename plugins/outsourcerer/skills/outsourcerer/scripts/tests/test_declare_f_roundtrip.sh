#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# The detached disk monitor re-sources a `declare -f` dump of every function. Each bash prints that
# dump its own way (bash 3.2 moves a `|| cmd` after a heredoc below the terminator), so the dump must
# parse under the bash running this suite, and loading it must define every function.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-declare-f.XXXXXX")" || { echo "FAIL: scratch" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc"; mkdir -p "$HOME" "$OSRC_HOME"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

OSRC_SOURCED=1 bash -c '. "$0" >/dev/null 2>&1; declare -f > "$1"; declare -F | wc -l | tr -d " " > "$2"' "$SRC" "$TMP/dump.sh" "$TMP/n.orig"
err="$(bash -n "$TMP/dump.sh" 2>&1)" && ok "declare -f dump parses under bash ${BASH_VERSION}" || bad "dump does not parse: $(printf '%s' "$err" | head -3)"
[ -z "$err" ] || { line="$(printf '%s' "$err" | sed -n 's/.*line \([0-9]*\):.*/\1/p' | head -1)"
  [ -n "$line" ] && echo "  in function: $(awk -v n="$line" 'NR<=n && /^[A-Za-z_][A-Za-z0-9_]* \(\) $/ {f=$1} NR==n {print f; exit}' "$TMP/dump.sh")"; }
n2="$(bash -c '. "$1" 2>/dev/null; declare -F | wc -l | tr -d " "' x "$TMP/dump.sh")"
[ "$n2" = "$(cat "$TMP/n.orig")" ] && ok "reloading the dump defines all $n2 functions" || bad "reloaded $n2 of $(cat "$TMP/n.orig") functions"

# The monitor refuses a snapshot that does not parse instead of running blind.
printf 'f() {\n  cat <<EOF\nx\nEOF\n || true\n}\n' > "$TMP/bad.sh"
bash -n "$TMP/bad.sh" 2>/dev/null && bad "bash -n accepted a broken snapshot" || ok "bash -n rejects a broken snapshot"
grep -q '"\$BASH" -n "\$snap"' "$HERE/../lib/disk_policy.sh" && ok "the monitor checks its snapshot before exec" || bad "monitor exec has no snapshot parse check"

echo "test_declare_f_roundtrip: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
