#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_state_upkeep.sh -- files under OSRC_HOME that runs leave behind or share: gc keeps the record of
# a worktree that still exists, temp files of dead runs go, the lanes event log rotates once at a time,
# and the cancel hint for Cline does not search processes by command line pattern.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/state-upkeep.XXXXXX")" || { echo "FAIL: no scratch dir"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OUTSOURCERER_DEPTH=0 OSRC_NOTIFY=0
mkdir -p "$HOME" "$OSRC_HOME/jobs" "$OSRC_HOME/lanes"
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
bad(){ echo "FAIL: $1"; fail=$((fail+1)); }
OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1; set +e
J="$OSRC_JOBS"
job() { mkdir -p "$J/$1"; echo done > "$J/$1/status"; [ -z "${2:-}" ] || printf '%s\n' "$2" > "$J/$1/worktree.json"; touch -t 202001010000 "$J/$1/status" "$J/$1"; }

echo "=== gc keeps the record of a worktree that still exists ==="
mkdir -p "$TMP/wt/live" "$TMP/wt/we \"q\""
job a-live "$(jq -cn --arg p "$TMP/wt/live" '{path:$p,branch:"b"}')"
job a-quoted "$(jq -n --arg p "$TMP/wt/we \"q\"" '{path:$p,branch:"b"}')"
job a-broken '{"path":'
job b-gone "$(jq -cn --arg p "$TMP/wt/gone" '{path:$p,branch:"b"}')"
job c-plain
out="$(OSRC_AUTO_GC_MAX=2 cmd_gc --auto)"
[ -f "$J/a-live/worktree.json" ] && ok "auto gc keeps a job whose worktree is there" || bad "auto gc removed the record of a live worktree"
[ -d "$J/a-quoted" ] && [ -d "$J/a-broken" ] && ok "an escaped path is read, and an unreadable record is kept" || bad "removed a record it could not read"
[ ! -d "$J/b-gone" ] && [ ! -d "$J/c-plain" ] && ok "kept jobs do not use up the auto sample; the rest go" || bad "old jobs left: $(ls "$J" | tr '\n' ' ') ($out)"
out="$(cmd_gc --older-than 1)"
[ -d "$J/a-live" ] && case "$out" in *"3 with a worktree, a resume or a process still there"*) true ;; *) false ;; esac && ok "typed gc keeps them too and says so" || bad "typed gc: $out"
rm -rf "$TMP/wt/live"; cmd_gc --auto >/dev/null
[ ! -d "$J/a-live" ] && ok "once the worktree is gone the job goes" || bad "job kept after its worktree went"

echo "=== temp files of runs that are gone ==="
sleep 0 & dead=$!; wait "$dead"
sleep 60 & live=$!
S='{"mcpServers":{"x":{"env":{"KEY":"v"}}}}'
echo "$S" > "$OSRC_HOME/with-mcp-$dead.json"; echo h > "$OSRC_HOME/.hdr.$dead.abc123"; echo h > "$OSRC_HOME/.hdr.$dead.claudex"
echo "$S" > "$OSRC_HOME/with-mcp-$live.json"; echo h > "$OSRC_HOME/.hdr.$live.abc123"; echo "$S" > "$OSRC_HOME/with-mcp-mine.json"
( build_mcp_flags_cc ) >/dev/null 2>&1
[ ! -e "$OSRC_HOME/with-mcp-$dead.json" ] && [ ! -e "$OSRC_HOME/.hdr.$dead.abc123" ] && [ ! -e "$OSRC_HOME/.hdr.$dead.claudex" ] \
  && ok "the next launch removes the config and headers of a dead run" || bad "left behind: $(ls -A "$OSRC_HOME" | tr '\n' ' ')"
[ -f "$OSRC_HOME/with-mcp-$live.json" ] && [ -f "$OSRC_HOME/.hdr.$live.abc123" ] && [ -f "$OSRC_HOME/with-mcp-mine.json" ] \
  && ok "files of a running process, and names that carry no pid, stay" || bad "removed a file in use"
echo "$S" > "$OSRC_HOME/with-mcp-$dead.json"; cmd_gc --auto >/dev/null
[ ! -e "$OSRC_HOME/with-mcp-$dead.json" ] && ok "gc removes them too" || bad "gc left a dead run's config"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null

echo "=== two rotations at once keep every event ==="
E="$OSRC_HOME/lanes/events.jsonl"; export OSRC_LANES_LOG_MAX=2000
seed() { rm -rf "$E" "$E".* "$OSRC_HOME/lanes/events.gen"; for i in $(seq 1 40); do printf '{"id":"seed-%s","pad":"0123456789012345678901234567890123456789"}\n' "$i"; done > "$E"; }
# The second writer has measured the full log when the first one finishes its rotation: both take that
# measurement, wait for each other, and only then go on.
seed
( measured=0
  wc() { command wc "$@"; if [ "$measured" = 0 ] && [ "${1:-}" = -c ]; then : > "$TMP/slow-measured"; i=0; while [ ! -e "$TMP/first-done" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done; fi; }
  _sv_append msg t2 second next test ) & slow=$!
i=0; while [ ! -e "$TMP/slow-measured" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done
_sv_append msg t1 first next test; : > "$TMP/first-done"; wait "$slow"
n="$(cat "$E" "$E.1" | grep -c '"seed-')"
[ "$n" = 40 ] && grep -q '"first"' "$E" "$E.1" && grep -q '"second"' "$E" "$E.1" \
  && ok "a rotation right behind another replaces nothing (40 of 40 events kept)" || bad "events lost: $n of 40 left"
[ "$(cat "$OSRC_HOME/lanes/events.gen")" = 1 ] && ok "one rotation counts as one" || bad "generation is $(cat "$OSRC_HOME/lanes/events.gen")"
seed
( _osrc_lock() { return 1; }; _sv_append msg t3 third next test )
grep -q '"third"' "$E" && [ ! -e "$E.1" ] && ok "with the lock taken the event is still written, unrotated" || bad "event lost while another process rotates"

echo "=== the Cline hint ==="
sleep 60 & p=$!; mkdir -p "$J/cl"; echo running > "$J/cl/status"; echo '{"lane":"cline"}' > "$J/cl/meta.json"; echo "$p" > "$J/cl/pid"
out="$(cmd_cancel cl 2>&1)"; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
case "$out" in *pgrep*) bad "hint suggests pgrep: $out" ;; *"ps -axo pid,command"*) ok "cancel points at ps, not pgrep" ;; *) bad "no Cline hint: $out" ;; esac

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
