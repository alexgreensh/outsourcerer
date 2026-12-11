#!/usr/bin/env bash
# test_supervise_stop.sh — `supervise --stop` ends this session's running waiters and nothing else:
# found by their pid files, never the caller or its parents, and the stopped waiter exits 0 with a
# "stopped" line instead of a re-arm prompt.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="${OSRC_TEST_SRC:-$SCRIPT_DIR/../outsourcerer.sh}"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }

TMP="$(mktemp -d)"
export OSRC_HOME="$TMP/osrc" HOME="$TMP"
mkdir -p "$OSRC_HOME"
SID="11111111-2222-3333-4444-555555555555"
W=""
cleanup() { [ -n "$W" ] && kill -KILL "$W" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# Long settle keeps the waiter armed for the whole test.
OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_SETTLE=600 bash "$SRC" supervise --session "$SID" >"$TMP/w.out" 2>&1 &
W=$!
for _ in $(seq 1 50); do ls "$OSRC_HOME/supervise/$SID"/armed.* >/dev/null 2>&1 && break; sleep 0.2; done
if ls "$OSRC_HOME/supervise/$SID"/armed.* >/dev/null 2>&1; then ok "waiter armed"; else bad "waiter never armed"; fi

# A stale marker naming the caller is the self-kill trap in miniature: it must be skipped.
: > "$OSRC_HOME/supervise/$SID/armed.$$"

out="$(bash "$SRC" supervise --stop --session "$SID" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "--stop exits 0" || bad "--stop exited $rc: $out"
printf '%s' "$out" | grep -q 'stopped 1 waiter' && ok "reports exactly one waiter stopped" || bad "unexpected report: $out"

for _ in $(seq 1 50); do kill -0 "$W" 2>/dev/null || break; sleep 0.2; done
if kill -0 "$W" 2>/dev/null; then bad "waiter still running"; else ok "waiter is gone"; wait "$W"; wrc=$?; W=""
  [ "$wrc" = 0 ] && ok "stopped waiter exits 0" || bad "stopped waiter exited $wrc"
  grep -q 'stopped by supervise --stop' "$TMP/w.out" && ok "waiter says it was stopped" || bad "waiter output: $(cat "$TMP/w.out")"
  grep -qi 'killed by a signal' "$TMP/w.out" && bad "waiter asked to be re-armed" || ok "no re-arm prompt"
fi
kill -0 $$ 2>/dev/null && ok "caller survived" || bad "caller died"

out="$(bash "$SRC" supervise --stop --session "$SID" 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'stopped 0 waiter' && ok "no-op when nothing runs" || bad "no-op case: rc=$rc $out"

out="$(CLAUDE_CODE_SESSION_ID= bash "$SRC" supervise --stop 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "--stop without a session refuses" || bad "no-session case: rc=$rc $out"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
