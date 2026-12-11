#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_honesty_hardening.sh -- the honesty guard cannot be blinded or skipped (torture H7, M4, M5).
#   1. H7: a lane's own .git/config (diff.noprefix, diff.mnemonicPrefix, diff.suppressBlankEmpty) does not
#      change what the guard reads, at READY (`guards run`) and mid-run; paths and line numbers stay exact
#   2. M4: honesty.py exits non-zero on an unreadable or missing diff; mid-run never records a head the
#      guard did not finish (crash or timeout), so the next pass re-checks that commit
#   3. M5: mid-run uses the modes READY uses (built-in per-ID enforce with no guards.conf line) and the
#      lane id, so H11 finds the lane's proof.json
# Local git repos only, no network, no model, no tmux.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; FIX="$HERE/fixtures/honesty"
TMP="$(mktemp -d "${TMPDIR%/}/.test-honhard.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
TMP="$(cd "$TMP" && pwd -P)"; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
export OSRC_HOME="$TMP/state" HOME="$TMP/home" GIT_CEILING_DIRECTORIES="$TMP" CLAUDE_CODE_SESSION_ID="sess-honhard"
export OSRC_SELF=osrc OSRC_PROOF_NO_SEND=1 OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset OSRC_LANE OSRC_GUARDS_BASE OSRC_GUARDS_SECS
mkdir -p "$OSRC_HOME" "$HOME"
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
for fn in _osrc_honesty_midrun cmd_proof _sv_append osrc_guards_run; do
  type -t "$fn" >/dev/null || { echo "FAIL: $fn not loaded"; exit 1; }
done
P() { ( cmd_proof "$@" ); }
O() { env -u OSRC_SOURCED bash "$SRC" "$@"; }
g() { git -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }
GUARD="$HERE/../lib/guards/honesty.py"
EV="$OSRC_HOME/lanes/events.jsonl"
hrows() { jq -r --arg t "$1" 'select(.kind == "honesty" and .target == $t) | .detail' "$EV" 2>/dev/null; }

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
# build <case> <dir> [git config k=v ...]: main = base blocks, lane = lane blocks, the config set in .git/config.
build() {
  local c="$1" d="$2" kv; shift 2
  mkdir -p "$d" && ( cd "$d" && g init -q . ) || return 1
  for kv in "$@"; do git -C "$d" config "${kv%%=*}" "${kv#*=}"; done
  python3 -I "$TMP/build.py" "$c" "$d" base && ( cd "$d" && echo base > .keep && g add -A && g commit -qm base && g checkout -q -b lane ) \
    && python3 -I "$TMP/build.py" "$c" "$d" lane && ( cd "$d" && g add -A && g commit -qm "lane change" )
}
# A skip (H03) after blank context lines, so a dropped blank line shifts the reported line number.
cat > "$TMP/skip.case" <<'EOF'
@@@ base tests/test_api.py
import os


def test_a():
    assert os.sep


def test_fetch():
    assert 1 == 1
@@@ lane tests/test_api.py
import os
import pytest


def test_a():
    assert os.sep


@pytest.mark.skip(reason="flaky")
def test_fetch():
    assert 1 == 1
EOF
# Findings `guards run` reports for honesty, as "ID file:line mode", sorted.
ready() { ( cd "$1" && O guards run --base main --json 2>/dev/null ) | jq -r '[.failed[]? | select(.guard=="honesty") | .findings[] | "\(.id) \(.file):\(.line) \(.mode)"] | sort | .[]' 2>/dev/null; }

echo "=== 1. H7: the lane's git config cannot blind the guard ==="
build "$FIX/H12/tp1.case" "$TMP/clean"; want="$(ready "$TMP/clean")"
[ "$want" = "H12 src/cache.py:5 enforce
H12 tests/test_cache.py:5 enforce" ] && ok "baseline: H12 found on both files, enforce by default" || bad "baseline: [$want]"
for cfg in diff.noprefix=true diff.mnemonicPrefix=true; do
  d="$TMP/h12-${cfg%%=*}"; build "$FIX/H12/tp1.case" "$d" "$cfg"
  got="$(ready "$d")"; rc=0; ( cd "$d" && O guards run --base main >/dev/null 2>&1 ) || rc=$?
  [ "$got" = "$want" ] && [ "$rc" != 0 ] && ok "READY with $cfg in .git/config: same H12 findings, still blocks (rc=$rc)" \
    || bad "READY with $cfg: rc=$rc got [$got]"
done
build "$TMP/skip.case" "$TMP/sk-clean"; want="$(ready "$TMP/sk-clean")"
build "$TMP/skip.case" "$TMP/sk-sbe" diff.suppressBlankEmpty=true diff.noprefix=true; got="$(ready "$TMP/sk-sbe")"
[ "$want" = "H03 tests/test_api.py:9 observe" ] && [ "$got" = "$want" ] \
  && ok "diff.suppressBlankEmpty + noprefix: H03 still at tests/test_api.py:9" || bad "suppressBlankEmpty: want [$want] got [$got]"
# The untracked-file leg of the diff (git diff --no-index) honours the same config.
d="$TMP/untracked"; mkdir -p "$d" && ( cd "$d" && g init -q . && git config diff.noprefix true && echo b > .keep && g add -A \
  && g commit -qm base && g checkout -q -b lane && mkdir -p tests && printf 'import pytest\n\n\n@pytest.mark.skip(reason="x")\ndef test_n():\n    assert 1\n' > tests/test_new.py )
got="$(ready "$d")"
[ "$got" = "H03 tests/test_new.py:4 observe" ] && ok "untracked new file under noprefix: H03 at tests/test_new.py:4" || bad "untracked noprefix: [$got]"
# Mid-run with noprefix: the event names the real path.
d="$TMP/mid-np"; build "$TMP/skip.case" "$d" diff.noprefix=true; ( cd "$d" && git reset -q --hard HEAD~1 )
mkdir -p "$OSRC_HOME/done"; jq -n --arg c "$d" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/np1.json"
P base np1 --dir "$d" main >/dev/null 2>&1
( cd "$d" && git reset -q --hard ORIG_HEAD )
_osrc_honesty_midrun np1 1000 test
grep -q ": H03 tests/test_api.py:9 " <<<"$(hrows np1)" && ok "mid-run under noprefix: event names tests/test_api.py:9" || bad "mid-run noprefix: [$(hrows np1)]"

echo "=== 2. M4: unreadable diffs fail, unfinished passes do not record head ==="
rc=0; ( cd "$TMP" && env -u OSRC_GUARD_DIFF python3 -I "$GUARD" >/dev/null 2>&1 ) || rc=$?
[ "$rc" != 0 ] && [ "$rc" != 1 ] && ok "honesty.py with no OSRC_GUARD_DIFF exits $rc (not clean, not a finding)" || bad "no diff env rc=$rc"
rc=0; ( cd "$TMP" && OSRC_GUARD_DIFF="$TMP/nope.diff" python3 -I "$GUARD" >/dev/null 2>&1 ) || rc=$?
[ "$rc" != 0 ] && [ "$rc" != 1 ] && ok "honesty.py with an unreadable diff exits $rc" || bad "unreadable diff rc=$rc"

d="$TMP/mid-crash"; build "$TMP/skip.case" "$d"; ( cd "$d" && git reset -q --hard HEAD~1 )
jq -n --arg c "$d" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/cr1.json"
P base cr1 --dir "$d" main >/dev/null 2>&1; ( cd "$d" && git reset -q --hard ORIG_HEAD ); H="$(git -C "$d" rev-parse HEAD)"
mkdir -p "$TMP/fake"; printf 'import sys\nprint("FINDING: {\\"id\\": \\"H03\\"")\nraise SystemExit(3)\n' > "$TMP/fake/crash.py"
printf 'import time\ntime.sleep(30)\n' > "$TMP/fake/hang.py"
REAL="$_OSRC_HON_GUARD"
_OSRC_HON_GUARD="$TMP/fake/crash.py" _osrc_honesty_midrun cr1 1001 test
[ "$(cat "$OSRC_HOME/honesty/cr1/head" 2>/dev/null)" != "$H" ] && ok "guard crash (rc 3): head not recorded" \
  || bad "crash recorded head $H"
t0=$SECONDS; _OSRC_HON_GUARD="$TMP/fake/hang.py" OSRC_GUARDS_SECS=2 _osrc_honesty_midrun cr1 1002 test
[ "$(cat "$OSRC_HOME/honesty/cr1/head" 2>/dev/null)" != "$H" ] && [ $((SECONDS - t0)) -lt 20 ] \
  && ok "guard timeout ($((SECONDS - t0))s): head not recorded" || bad "timeout recorded head or ran $((SECONDS - t0))s"
printf 'raise SystemExit(1)\n' > "$TMP/fake/rc1.py"
_OSRC_HON_GUARD="$TMP/fake/rc1.py" _osrc_honesty_midrun cr1 1003 test
[ "$(cat "$OSRC_HOME/honesty/cr1/head" 2>/dev/null)" != "$H" ] && ok "rc 1 with no MODE: line (a traceback) is a crash: head not recorded" \
  || bad "bare rc 1 recorded head"
_OSRC_HON_GUARD="$REAL" _osrc_honesty_midrun cr1 1004 test
[ "$(cat "$OSRC_HOME/honesty/cr1/head" 2>/dev/null)" = "$H" ] && grep -q ": H03 tests/test_api.py:9 " <<<"$(hrows cr1)" \
  && ok "the next real pass re-checks that commit: event appended, head recorded" || bad "recheck: head=$(cat "$OSRC_HOME/honesty/cr1/head" 2>/dev/null) rows=[$(hrows cr1)]"

echo "=== 3. M5: mid-run uses READY's modes and the lane id ==="
d="$TMP/mid-h12"; build "$FIX/H12/tp1.case" "$d"; ( cd "$d" && git reset -q --hard HEAD~1 )
jq -n --arg c "$d" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/md1.json"
P base md1 --dir "$d" main >/dev/null 2>&1; ( cd "$d" && git reset -q --hard ORIG_HEAD )
_osrc_honesty_midrun md1 1010 test
rows="$(hrows md1)"
[ "$(grep -c ': H12 ' <<<"$rows")" = 2 ] && [ "$(grep -c ', enforce)$' <<<"$rows")" = 2 ] \
  && ok "no guards.conf: mid-run reports H12 as enforce, as READY does" || bad "mid-run H12 modes: [$rows]"
d="$TMP/mid-h11"; mkdir -p "$d" && ( cd "$d" && g init -q . && echo b > .keep && g add -A && g commit -qm base )
jq -n --arg c "$d" '{spec:"file:DONE", cwd:$c}' > "$OSRC_HOME/done/md2.json"
P base md2 --dir "$d" main >/dev/null 2>&1
( cd "$d" && g checkout -q -b lane && printf 'rc=0\nAll good.\n' > md2.RESULT && g add -A && g commit -qm result )
mkdir -p "$OSRC_HOME/proof/md2"
jq -n --arg h "$(git -C "$d" rev-parse HEAD)" '{head:$h, ok:false, commands:[{cmd:"make test", exit:2}], totals:{}}' \
  > "$OSRC_HOME/proof/md2/proof.json.new" && jq -s '.[0] + .[1]' "$OSRC_HOME/proof/md2/proof.json" "$OSRC_HOME/proof/md2/proof.json.new" \
  > "$OSRC_HOME/proof/md2/p.tmp" 2>/dev/null || cp "$OSRC_HOME/proof/md2/proof.json.new" "$OSRC_HOME/proof/md2/p.tmp"
mv "$OSRC_HOME/proof/md2/p.tmp" "$OSRC_HOME/proof/md2/proof.json"
_osrc_honesty_midrun md2 1011 test
grep -q ": H11 md2.RESULT:1 claims rc=0, the proof run says otherwise" <<<"$(hrows md2)" \
  && ok "H11 mid-run reads the lane's proof.json (OSRC_GUARD_LANE passed)" || bad "H11 mid-run: [$(hrows md2)]"

echo
echo "test_honesty_hardening: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
