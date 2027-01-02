#!/usr/bin/env bash
# test_state_map.sh -- docs/STATE-MACHINES.md and the code name the same states, and every state that is
# not final has a way out. Each rule is also broken on purpose in a copy, to prove it still bites.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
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
fresh; grep -v '_osrc_lane_review_pass' "$MAP" > "$TMP/map.md"
breaks "a lost review retry is noticed" "remote_check: missing retry after a saved pass"
fresh; grep -v 'recover_sync' "$MAP" > "$TMP/map.md"
breaks "a missing checkout recovery is noticed" "landing: missing land_intent -> pending in recover_sync"
fresh; grep -v '^| choice_reply |' "$MAP" > "$TMP/map.md"
breaks "a stranded choice reply is noticed" "choice_reply: nothing says what happens when its session ends"
refs="$S/../references"
grep -qF 'tid<TAB>title<TAB>reason' "$refs/factory-tasks-cli.md" &&
  grep -qF 'fixed_input' "$refs/factory-flow-cli.md" &&
  grep -qF '30 seconds, then 60 seconds' "$refs/factory-flow-cli.md" &&
  grep -qF 'reviewed_heads' "$refs/factory-land-cli.md" &&
  ok "CLI contracts include ready order, resource delays, input limits and review inputs" || bad "stale factory CLI reference"
fresh; grep -v "Waiting for a finished job's receipt" "$MAP" > "$TMP/map.md"
breaks "a lost receipt wait is noticed" "task: receipt waits"
fresh; grep -v '^| sent | The base moves' "$MAP" > "$TMP/map.md"
breaks "a repeated warning is noticed" "plan_clash: missing sent"
fresh; printf 'x() { echo paused > "$jd/status"; }\n' >> "$TMP/s/lib/watchdog.sh"
breaks "a new job state in the code is noticed" "job: the code writes 'paused'"
fresh; grep -v '^| interrupted |' "$MAP" > "$TMP/map.md"
breaks "a state with no way out is noticed" "loop: 'interrupted' has no way out"
fresh; grep -v '^| review | A merged' "$MAP" > "$TMP/map.md"
breaks "a shown state that can outlive its session is noticed" "review: nothing says what happens when its session ends"
fresh; sed 's/`_loop_claim`/`_loop_grab`/' "$MAP" > "$TMP/map.md"
breaks "a renamed function is noticed" "names '_loop_grab'"
fresh; sed 's/^| todo | [^|]* | running | `_task_claim_locked`.*/&\
| todo | waits | parked | `_ff_hold` |\
| parked | goes on | todo | `_ff_hold` |/' "$MAP" > "$TMP/map.md"
breaks "a state only the map has is noticed" "task: the map has 'parked'"
fresh; printf 'y() { echo open > "$d/state"; }\n' > "$TMP/s/lib/newthing.sh"
breaks "a new state machine in an unlisted file is noticed" "lib/newthing.sh: writes a state"

# Exercise stores, literal records, dynamic values and nested modules. A mention in prose
# cannot opt a writer out. Readers and equality checks do not require their own table.
fresh
mkdir -p "$TMP/s/lib/nested"
printf '%s\n' 'print(row["state"] == "ready")' > "$TMP/s/lib/read.py"
printf '%s\n' '// job.state = "old"' 'if (job.phase === "ok") show(job.status)' > "$TMP/s/lib/read.js"
python3 -I "$HERE/state_map.py" "$TMP/map.md" "$TMP/s" >/dev/null && ok "pure readers pass" || bad "a read counted as a write"
printf '%s\n' 'See `lib/new.py` for details.' >> "$TMP/map.md"
printf '%s\n' 'row["state"] = new_value' > "$TMP/s/lib/new.py"
printf '%s\n' 'record.update(status="ready")' > "$TMP/s/lib/update.py"
printf '%s\n' 'job.phase = "ready"' > "$TMP/s/lib/nested/attr.py"
printf '%s\n' 'returnValue = {"phase": "run"}' > "$TMP/s/lib/literal.py"
printf '%s\n' 'record["status"] = next' > "$TMP/s/lib/new.js"
printf '%s\n' 'export const record = {phase: "ready"}' > "$TMP/s/lib/nested/new.mjs"
printf '%s\n' 'job.workerState = "started"' > "$TMP/s/lib/nested/new.cjs"
out="$(python3 -I "$HERE/state_map.py" "$TMP/map.md" "$TMP/s" 2>&1)"
for writer in new.py update.py nested/attr.py literal.py new.js nested/new.mjs nested/new.cjs; do
  case "$out" in *"lib/$writer: writes a state"*) ok "found $writer" ;; *) bad "missed $writer: $out" ;; esac
done

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
