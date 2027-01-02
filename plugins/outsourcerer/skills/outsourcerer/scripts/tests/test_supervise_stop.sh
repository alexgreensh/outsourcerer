#!/usr/bin/env bash
# test_supervise_stop.sh — `supervise --stop` ends this session's running waiters and nothing else:
# found by their pid files, never the caller or its parents, and the stopped waiter exits 0 with a
# "stopped" line instead of a re-arm prompt.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="${OSRC_TEST_SRC:-$SCRIPT_DIR/../outsourcerer.sh}"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }

TMP="$(mktemp -d)"
export OSRC_HOME="$TMP/osrc" HOME="$TMP"
mkdir -p "$OSRC_HOME"
SID="11111111-2222-3333-4444-555555555555"
# This suite plays session SID stopping its own waiters. Pin the caller identity: inherited from
# whatever Claude Code session runs the suite, every call became "another session" watching on the side.
export CLAUDE_CODE_SESSION_ID="$SID"
W=""
cleanup() { [ -n "$W" ] && kill -KILL "$W" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# Long settle keeps the waiter armed for the whole test.
OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_SETTLE=600 bash "$SRC" supervise --session "$SID" >"$TMP/w.out" 2>&1 &
W=$!
for _ in $(seq 1 150); do ls "$OSRC_HOME/supervise/$SID"/armed.* >/dev/null 2>&1 && break; sleep 0.2; done
if ls "$OSRC_HOME/supervise/$SID"/armed.* >/dev/null 2>&1; then ok "waiter armed"; else bad "waiter never armed"; fi

# A stale marker naming the caller is the self-kill trap in miniature: it must be skipped.
: > "$OSRC_HOME/supervise/$SID/armed.$$"

out="$(bash "$SRC" supervise --stop --session "$SID" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "--stop exits 0" || bad "--stop exited $rc: $out"
grep -q 'stopped 1 waiter' <<<"$out" && ok "reports exactly one waiter stopped" || bad "unexpected report: $out"

for _ in $(seq 1 150); do kill -0 "$W" 2>/dev/null || break; sleep 0.2; done
if kill -0 "$W" 2>/dev/null; then bad "waiter still running"; else ok "waiter is gone"; wait "$W"; wrc=$?; W=""
  [ "$wrc" = 0 ] && ok "stopped waiter exits 0" || bad "stopped waiter exited $wrc"
  grep -q 'stopped by supervise --stop' "$TMP/w.out" && ok "waiter says it was stopped" || bad "waiter output: $(cat "$TMP/w.out")"
  grep -qi 'killed by a signal' "$TMP/w.out" && bad "waiter asked to be re-armed" || ok "no re-arm prompt"
fi
kill -0 $$ 2>/dev/null && ok "caller survived" || bad "caller died"

out="$(bash "$SRC" supervise --stop --session "$SID" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'stopped 0 waiter' <<<"$out" && ok "no-op when nothing runs" || bad "no-op case: rc=$rc $out"

# A live waiter that never confirms is not stopped, and a script must be able to tell.
sleep 60 & W=$!
LC_ALL=C TZ=UTC ps -o lstart= -p "$W" > "$OSRC_HOME/supervise/$SID/stop.ready.$W.fixture"
out="$(bash "$SRC" supervise --stop --session "$SID" 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q "waiter $W has not confirmed stop" <<<"$out" && ok "unconfirmed stop exits 1" || bad "unconfirmed stop: rc=$rc $out"
kill "$W" 2>/dev/null; wait "$W" 2>/dev/null; W=""
bash "$SRC" supervise --stop --session "$SID" >/dev/null 2>&1 && ok "retry succeeds once it is gone" || bad "retry after exit failed"

out="$(CLAUDE_CODE_SESSION_ID= bash "$SRC" supervise --stop 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "--stop without a session refuses" || bad "no-session case: rc=$rc $out"

# The user's own command from a plain terminal (no Claude Code session) ends SID's waiter.
arm() { # <dir-key> <env...>: start a waiter, wait for its armed file, print its pid
  local key="$1"; shift
  env "$@" OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_SETTLE=600 bash "$SRC" supervise --session "$SID" >"$TMP/w.out" 2>&1 &
  W=$!
  for _ in $(seq 1 150); do ls "$OSRC_HOME/supervise/$key"/armed.* >/dev/null 2>&1 && break; sleep 0.2; done
}
reap() { # <label>: the waiter must be gone, exit 0 and say it was stopped
  for _ in $(seq 1 150); do kill -0 "$W" 2>/dev/null || break; sleep 0.2; done
  if kill -0 "$W" 2>/dev/null; then bad "$1: waiter still running"; return; fi
  wait "$W"; wrc=$?; W=""
  [ "$wrc" = 0 ] && grep -q 'stopped by supervise --stop' "$TMP/w.out" && ! grep -qi 'killed by a signal' "$TMP/w.out" \
    && ok "$1: waiter stopped cleanly" || bad "$1: waiter exited $wrc: $(cat "$TMP/w.out")"
}
export OSRC_HOME="$TMP/osrc-terminal"; mkdir -p "$OSRC_HOME"   # fresh state: no settle clock carried over
arm "$SID"
out="$(CLAUDE_CODE_SESSION_ID= bash "$SRC" supervise --stop --session "$SID" 2>&1)"
grep -q 'stopped 1 waiter' <<<"$out" && ok "terminal --stop --session ends that session's waiter" || bad "terminal --stop: $out"
reap "terminal --stop"

# Another session watching SID on the side stops its own side waiter: same clean exit, and SID's
# own waiter (if any) is not its to end (test_watch_lane covers that half).
OTHER="99999999-8888-7777-6666-555555555555"
export OSRC_HOME="$TMP/osrc-side"; mkdir -p "$OSRC_HOME"
arm "$SID@from-$OTHER" CLAUDE_CODE_SESSION_ID="$OTHER"
out="$(CLAUDE_CODE_SESSION_ID="$OTHER" bash "$SRC" supervise --stop --session "$SID" 2>&1)"
grep -q "stopped 1 waiter(s) for $SID@from-$OTHER" <<<"$out" && ok "side waiter's own session stops it" || bad "side --stop: $out"
reap "side --stop"

if bash "$SCRIPT_DIR/supervise_stop_race.sh" "$(dirname "$SRC")/lib" "$TMP/race"; then
  ok "stop accepted during side waiter retirement"
else
  bad "side waiter lost a stop during retirement"
fi

# A delayed old stopper writes after this PID has been re-armed. Its marker
# must not turn an unrelated TERM into a clean stop.
export OSRC_HOME="$TMP/osrc-reuse"; mkdir -p "$OSRC_HOME"
arm "$SID"
if [ -f "$OSRC_HOME/supervise/$SID/armed.$W" ] && : > "$OSRC_HOME/supervise/$SID/stop.$W" && kill -TERM "$W"; then
  for _ in $(seq 1 150); do kill -0 "$W" 2>/dev/null || break; sleep 0.2; done
  if kill -0 "$W" 2>/dev/null; then bad "stray TERM left waiter running"
  else
    wait "$W"; wrc=$?; W=""
    [ "$wrc" = 2 ] && grep -q 'killed by a signal' "$TMP/w.out" && grep -q '^NEXT .* supervise' "$TMP/w.out" &&
      ! grep -q 'stopped by supervise --stop' "$TMP/w.out" && ok "stale stop cannot mask stray TERM" ||
      bad "stray TERM exited $wrc: $(cat "$TMP/w.out")"
  fi
else bad "could not signal re-armed waiter"; fi

bash "$SCRIPT_DIR/supervise_stop_cases.sh" "$(dirname "$SRC")/lib" "$TMP/cases" && ok "stop handshake" || bad "stop handshake"
python3 -I "$SCRIPT_DIR/supervise_stop_model.py" && ok "stop model" || bad "stop model"
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
