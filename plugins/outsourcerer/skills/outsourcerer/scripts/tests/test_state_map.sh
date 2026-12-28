#!/usr/bin/env bash
# test_state_map.sh -- docs/STATE-MACHINES.md and the code name the same states, and every state that is
# not final has a way out. Each rule is also broken on purpose in a copy, to prove it still bites.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$HERE/.."; MAP="$HERE/../../../../../../docs/STATE-MACHINES.md"
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 is needed"; exit 1; }
[ -f "$MAP" ] || { echo "FAIL: no map at $MAP"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP" OSRC_HOME="$TMP/home"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

out="$(python3 -I "$HERE/state_map.py" "$MAP" "$S" 2>&1)" && ok "the map and the code agree" || bad "the map and the code disagree:
$out"

# breaks <what> <expected words> : the edited copy must be reported in those words.
fresh() { rm -rf "$TMP/s"; mkdir -p "$TMP/s"; cp -R "$S/lib" "$TMP/s/lib"; cp "$S"/*.sh "$TMP/s/"; cp "$MAP" "$TMP/map.md"; }
breaks() {
  local o; o="$(python3 -I "$HERE/state_map.py" "$TMP/map.md" "$TMP/s" 2>&1)" && { bad "$1: not noticed"; return; }
  case "$o" in *"$2"*) ok "$1" ;; *) bad "$1: said '$o'" ;; esac
}
fresh; printf 'x() { echo paused > "$jd/status"; }\n' >> "$TMP/s/lib/watchdog.sh"
breaks "a new job state in the code is noticed" "job: the code writes 'paused'"
fresh; grep -v '^| interrupted |' "$MAP" > "$TMP/map.md"
breaks "a state with no way out is noticed" "loop: 'interrupted' has no way out"
fresh; sed 's/`_loop_claim`/`_loop_grab`/' "$MAP" > "$TMP/map.md"
breaks "a renamed function is noticed" "names '_loop_grab'"
fresh; sed 's/^| todo | claimed for launch | running .*/&\
| todo | waits | parked | `_ff_hold` |\
| parked | goes on | todo | `_ff_hold` |/' "$MAP" > "$TMP/map.md"
breaks "a state only the map has is noticed" "task: the map has 'parked'"
fresh; printf 'y() { echo open > "$d/state"; }\n' > "$TMP/s/lib/newthing.sh"
breaks "a new state machine in an unlisted file is noticed" "lib/newthing.sh: writes a state"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
