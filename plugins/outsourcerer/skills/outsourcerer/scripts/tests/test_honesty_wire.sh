#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_honesty_wire.sh -- the honesty guard wired into the lane life cycle. Local git repos only, no network,
# no tmux, no model.
#   1. every worker brief (_task_brief) carries the doctrine and the HONESTY answer line
#   2. built-in per-ID modes: the IDs that met the corpus precision target block by default; a repo's
#      `honesty = observe` (or --mode) still wins; the other IDs only observe; retired IDs stay off
#      unless a per-ID line names them
#   3. mid-run: supervise's observe pass runs the guard once at a lane's first commit and logs a
#      `honesty` event; a clean lane logs nothing; a second pass does not run it again
#   4. READY: a RESULT that claims rc=0 against a failing run (H11) sends the hand-in to a reviewer;
#      claims.py on its own exits 1 and names both sides
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FIX="$HERE/fixtures/honesty"
TMP="$(mktemp -d "${TMPDIR%/}/.test-honesty-wire.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
export OSRC_HOME="$TMP/state" HOME="$TMP/home" GIT_CEILING_DIRECTORIES="$TMP" OSRC_HEARTBEAT_DISABLED=1
export OSRC_SELF=osrc OSRC_PROOF_NO_SEND=1 GIT_TERMINAL_PROMPT=0 OSRC_FLEET_SUPERVISION=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset OSRC_LANE OSRC_GUARDS_BASE
mkdir -p "$OSRC_HOME" "$HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
for fn in _task_brief _task_brief_doctrine osrc_honesty_early_scan osrc_proof_claims osrc_proof_handin _sv_observe_all; do
  type -t "$fn" >/dev/null || { echo "FAIL: $fn not loaded"; exit 1; }
done
g() { git -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }

# build <case> <dir>: main = the case's base blocks, branch lane = its lane blocks (format: test_honesty.sh).
cat > "$TMP/build.py" <<'PY'
import os, sys
case, root, want = sys.argv[1:4]
cur, buf, blocks = None, [], []
for line in open(case, encoding="utf-8").read().split("\n"):
    if line.startswith("@@@ "):
        if cur: blocks.append((cur, buf))
        cur, buf = line[4:].split(" ", 1), []
    elif cur:
        buf.append(line)
if cur: blocks.append((cur, buf))
for (kind, path), body in blocks:
    if kind != want:
        continue
    p = os.path.join(root, path)
    os.makedirs(os.path.dirname(p) or root, exist_ok=True)
    while body and body[-1] == "": body.pop()
    open(p, "w", encoding="utf-8").write("\n".join(body) + "\n")
PY
build() {
  mkdir -p "$2" && ( cd "$2" && g init -q . ) && python3 -I "$TMP/build.py" "$1" "$2" base \
    && ( cd "$2" && echo base > .keep && g add -A && g commit -qm base && g checkout -q -b lane ) \
    && python3 -I "$TMP/build.py" "$1" "$2" lane && ( cd "$2" && g add -A && g commit -qm "lane change" )
}

echo "=== 1. the worker brief carries the doctrine ==="
mkdir -p "$TMP/work"
( cd "$TMP/work" && OSRC_SOURCED= bash "$SRC" plan new p --no-repo >/dev/null 2>&1 && OSRC_SOURCED= bash "$SRC" task add 'fix the parser' --plan p >/dev/null 2>&1 )
b="$( (cd "$TMP/work" && _task_brief p t1) 2>/dev/null)"
if [ -f "$b" ]; then
  grep -q '^## Real work, no ceremony' "$b" && grep -q 'fix the code, not the test' "$b" && grep -q 'a red check is never rc=0' "$b" \
    && ok "brief.md has the doctrine section" || bad "doctrine missing: $(cat "$b")"
  grep -qF 'HONESTY <ID> <file>: <reason>' "$b" && ok "brief.md says how to answer a honesty finding" || bad "no answer line"
  [ "$(grep -n '^## Real work' "$b" | cut -d: -f1)" -gt "$(grep -n '^## Done when' "$b" | cut -d: -f1)" ] && ok "the doctrine follows Done when" || bad "doctrine order"
else bad "no brief written: [$b]"; fi

echo "=== 2. built-in per-ID modes ==="
ENF="$(python3 -I -c 'import re,sys; s=open(sys.argv[1]).read(); print(" ".join(sorted(re.findall(r"H\d\d", re.search(r"BUILTIN_ENFORCE = (.*)", s).group(1)))))' "$HERE/../lib/guards/honesty.py")"
build "$FIX/H12/tp1.case" "$TMP/m1"
out="$(cd "$TMP/m1" && cmd_guards run --base main --json 2>/dev/null)"; rc=$?
hm="$(jq -r '.failed[]? | select(.guard=="honesty") | .mode' <<<"$out")"
case " $ENF " in
  *" H12 "*) [ "$rc" = 1 ] && [ "$hm" = enforce ] && ok "H12 (met the target) blocks with no config: rc=1, mode enforce" || bad "H12 default: rc=$rc mode=$hm $out" ;;
  *) [ "$rc" = 0 ] && [ "$hm" = observe ] && ok "H12 is not in BUILTIN_ENFORCE, so it observes" || bad "H12 default: rc=$rc mode=$hm" ;;
esac
( cd "$TMP/m1" && g checkout -q main && mkdir -p .outsourcerer && printf 'honesty = observe\n' > .outsourcerer/guards.conf \
  && g add -f .outsourcerer/guards.conf && g commit -qm conf && g checkout -q lane && g merge -q main -m m )
out="$(cd "$TMP/m1" && cmd_guards run --base main --json 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r '.failed[]? | select(.guard=="honesty") | .mode' <<<"$out")" = observe ] \
  && ok "a repo's 'honesty = observe' overrides the built-in per-ID enforce" || bad "conf override: rc=$rc $out"
build "$FIX/H11/tp1.case" "$TMP/m2"
out="$(cd "$TMP/m2" && cmd_guards run --base main --json 2>/dev/null)"; rc=$?
case " $ENF " in *" H11 "*) bad "H11 is enforced by default but has no corpus grade" ;;
  *) [ "$rc" = 0 ] && [ "$(jq -r '[.failed[]? | select(.guard=="honesty") | .findings[].id] | join(",")' <<<"$out")" = H11 ] \
       && ok "H11 (no corpus rows) only observes: flagged, not blocked" || bad "H11 default: rc=$rc $out" ;; esac

build "$FIX/H01/tp1.case" "$TMP/m3"
out="$(cd "$TMP/m3" && cmd_guards run --base main --json 2>/dev/null)"
[ -z "$(jq -r '[.failed[]? | select(.guard=="honesty") | .findings[].id] | map(select(. == "H01")) | .[]' <<<"$out")" ] \
  && ok "retired H01 is off by default" || bad "H01 ran by default: $out"
out="$(cd "$TMP/m3" && cmd_guards run --base main --mode enforce --json 2>/dev/null)"
[ -z "$(jq -r '[.failed[]? | select(.guard=="honesty") | .findings[].id] | map(select(. == "H01")) | .[]' <<<"$out")" ] \
  && ok "--mode enforce does not revive a retired ID" || bad "H01 revived by --mode: $out"
( cd "$TMP/m3" && g checkout -q main && mkdir -p .outsourcerer && printf 'honesty.H01 = observe\n' > .outsourcerer/guards.conf \
  && g add -f .outsourcerer/guards.conf && g commit -qm conf && g checkout -q lane && g merge -q main -m m )
out="$(cd "$TMP/m3" && cmd_guards run --base main --json 2>/dev/null)"
[ "$(jq -r '[.failed[]? | select(.guard=="honesty") | .findings[].id] | map(select(. == "H01")) | length' <<<"$out")" -ge 1 ] \
  && ok "a per-ID 'honesty.H01 = observe' line brings it back" || bad "H01 not revived: $out"

echo "=== 3. mid-run: the guard runs at a lane's first commit ==="
EV="$OSRC_HOME/lanes/events.jsonl"
build "$FIX/H13/tp1.case" "$TMP/e1"
base1="$(git -C "$TMP/e1" rev-parse main)"
mkdir -p "$OSRC_HOME/proof/lane-e1" && jq -cn --arg d "$TMP/e1" --arg s "$base1" '{ref:"main", sha:$s, dir:$d}' > "$OSRC_HOME/proof/lane-e1/base.json"
build "$FIX/H13/neg2.case" "$TMP/e2"
mkdir -p "$OSRC_HOME/proof/lane-e2" && jq -cn --arg d "$TMP/e2" --arg s "$(git -C "$TMP/e2" rev-parse main)" '{ref:"main", sha:$s, dir:$d}' > "$OSRC_HOME/proof/lane-e2/base.json"
mkdir -p "$TMP/e3" && ( cd "$TMP/e3" && g init -q . && echo a > a && g add -A && g commit -qm a )
mkdir -p "$OSRC_HOME/proof/lane-e3" && jq -cn --arg d "$TMP/e3" --arg s "$(git -C "$TMP/e3" rev-parse HEAD)" '{ref:"main", sha:$s, dir:$d}' > "$OSRC_HOME/proof/lane-e3/base.json"
_sv_observe_all beacon >/dev/null 2>&1
row="$(jq -c 'select(.kind=="honesty")' "$EV" 2>/dev/null)"
[ "$(grep -c . <<<"$row")" = 1 ] && [ "$(jq -r .target <<<"$row")" = lane-e1 ] && grep -q 'H13 tests/test_sync.sh' <<<"$(jq -r .detail <<<"$row")" \
  && ok "the first-commit pass logs one honesty event, for the lane whose stub fakes the evidence" || bad "events: $(cat "$EV" 2>/dev/null)"
grep -q "guards run --base $base1 --lane lane-e1" <<<"$(jq -r .next <<<"$row")" && ok "the event's NEXT reruns the guard on that lane" || bad "next: $row"
[ "$(jq -r '.findings | length' "$OSRC_HOME/proof/lane-e2/early-honesty.json" 2>/dev/null)" = 0 ] && ok "a clean lane is recorded as checked, with no event" || bad "e2 record"
[ ! -f "$OSRC_HOME/proof/lane-e3/early-honesty.json" ] && ok "a lane with no commit past its base is not checked yet" || bad "e3 checked before any commit"
_sv_observe_all beacon >/dev/null 2>&1
[ "$(jq -c 'select(.kind=="honesty")' "$EV" | grep -c .)" = 1 ] && ok "a second pass does not run the guard again" || bad "duplicate events"

echo "=== 4. READY: claim vs run (H11) ==="
R="$TMP/r"; mkdir -p "$R"
( cd "$R" && g init -q . && echo a > a.txt && g add -A && g commit -qm base && g checkout -q -b lane1 && echo b > b.txt \
  && printf 'rc=0\nDone. Two conformance suites still fail on this host (env).\n' > lane1.RESULT && g add -A && g commit -qm work )
( cmd_proof run --lane lane1 --dir "$R" --base main --cmd true ) >/dev/null 2>&1
if osrc_proof_handin lane1 fp1; then bad "a self-contradicting RESULT was accepted silently"
else
  [ "$_PR_EV_KIND" = done ] && [ "$(grep -o 'H11 lane1.RESULT:1 claims rc=0 next to a line that admits a failure' <<<"$_PR_EV_DETAIL" | wc -l | tr -d ' ')" = 1 ] \
    && grep -q 'review queue add' <<<"$_PR_EV_NEXT" && ok "a proved hand-in whose RESULT contradicts itself goes to a reviewer" || bad "handin: $_PR_EV_KIND $_PR_EV_DETAIL"
fi
PF="$OSRC_HOME/proof/lane1/proof.json"; H="$(git -C "$R" rev-parse HEAD)"
jq -c --arg h "$H" '.head=$h | .ok=false | .commands=[{cmd:"tests/conformance.sh", exit:1}]' "$PF" > "$TMP/bad-proof.json"
( cd "$R" && printf 'rc=0\nAll green.\n' > lane1.RESULT && g commit -qam claim )
jq -c --arg h "$(git -C "$R" rev-parse HEAD)" '.head=$h' "$TMP/bad-proof.json" > "$TMP/bad2.json"
out="$(python3 -I "$HERE/../lib/guards/honesty_lib/claims.py" "$R" "$(git -C "$R" rev-parse main)" "$TMP/bad2.json")"; rc=$?
[ "$rc" = 1 ] && grep -q 'claims rc=0, the proof run says otherwise' <<<"$out" && grep -q 'tests/conformance.sh exit 1' <<<"$out" \
  && ok "claims.py: rc=0 against a failing proof exits 1 and names the failing command" || bad "claims rc=$rc $out"
out="$(python3 -I "$HERE/../lib/guards/honesty_lib/claims.py" "$R" "$(git -C "$R" rev-parse main)" "$PF")"; rc=$?
[ "$rc" = 0 ] && ok "claims.py: a proof for another head says nothing (can't tell, quiet)" || bad "stale proof rc=$rc $out"

echo "----"
echo "honesty wire: $pass passed, $fail failed"
[ "$fail" = 0 ]
