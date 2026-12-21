#!/usr/bin/env bash
# test_safe_claims.sh: every "only one process may do this" claim goes through _osrc_atomic_mkdir.
# Ubuntu 26.04 ships uutils mkdir, which can report success for a directory another process just made.
# A paid job parked at its cash cap was resumed three times that way (CI run 48893907623).
#   1. Lint: no lib or the engine takes a claim with a bare `mkdir "dir"`.
#   2. The shared locks elect one owner while mkdir accepts an existing directory.
#   3. The state reader: one jq for a healthy file, and the same answers as line by line for a bad one.
# Run: bash test_safe_claims.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; S="$DIR/.."
T="$(mktemp -d "${TMPDIR%/}/osrc-claims.XXXXXX")" || exit 1; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" OSRC_HOME="$T/state" OSRC_HEARTBEAT_DISABLED=1; mkdir -p "$HOME" "$OSRC_HOME/lanes/state" "$T/bin"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
no() { echo "FAIL: $1"; fail=$((fail+1)); }

# A bare mkdir whose result decides something: `if mkdir "x"`, `mkdir "x" ... && / ||`.
raw() { grep -nE '(^|[^-_[:alnum:]])mkdir "[^"]*"( 2>/dev/null)? *(\\$|\|\||&&|;)' "$@" | grep -vE ':[0-9]+: *#|/atomic-claim\.sh:'; }
printf 'if ! mkdir "$l" 2>/dev/null; then\nmkdir "$l" 2>/dev/null || return 1\n_osrc_atomic_mkdir "$l" || return 1\nmkdir -p "$d" || return 1\n' > "$T/fixture.sh"
[ "$(raw "$T/fixture.sh" /dev/null | grep -c .)" = 2 ] && ok "the lint sees both shapes of a raw claim, and only those" || no "lint fixture: $(raw "$T/fixture.sh" /dev/null)"
# Not claims: a fresh private scratch dir, and the holders list inside a lock already held.
bad="$(raw "$S"/lib/*.sh "$S/outsourcerer.sh" | grep -vE 'mkdir "\$scratch/hooks"|mkdir "\$lock/holders"')"
[ -z "$bad" ] && ok "no claim uses a bare mkdir" || no "use _osrc_atomic_mkdir (lib/atomic-claim.sh): $bad"

set --; . "$S/outsourcerer.sh" >/dev/null 2>&1; trap 'rm -rf "$T"' EXIT
mkdir() { osrc_test_mkdir_p "$@"; }   # reports success for an existing directory
( _osrc_limit_claim s1 hop ) >/dev/null; r1=$?; ( _osrc_limit_claim s1 watcher ) >/dev/null; r2=$?
[ "$r1$r2" = 01 ] && ok "a stopped session has one owner (hop or watcher), never both" || no "limit claim: hop=$r1 watcher=$r2"
( _sv_lock_try "$T/l1" 60; echo $? > "$T/r1"; sleep 2 ) & p=$!
i=0; until [ -s "$T/r1" ] || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i+1)); done
( _sv_lock_try "$T/l1" 60 ); r2=$?; wait "$p"
[ "$(cat "$T/r1")" = 0 ] && [ "$r2" != 0 ] && ok "a supervise lock has one holder" || no "supervise lock: first=$(cat "$T/r1") second=$r2"
unset -f mkdir

RJQ="$(command -v jq)"; printf '#!/bin/sh\necho x >> "%s/n"\nexec "%s" "$@"\n' "$T" "$RJQ" > "$T/bin/jq"; chmod +x "$T/bin/jq"
calls() { rm -f "$T/n"; ( PATH="$T/bin:$PATH"; "$@" ) > "$T/out" 2> "$T/err"; rc=$?; n="$(grep -c . "$T/n" 2>/dev/null)"; n="${n:-0}"; }
i=0; while [ "$i" -lt 60 ]; do printf '{"event":"start","session_id":"s%s","ts":"%s","note":"a \\\\ b"}\n' "$i" "$i"; i=$((i+1)); done > "$T/reg.jsonl"
calls _state_jsonl_read "$T/reg.jsonl"
[ "$n" = 1 ] && [ "$rc" = 0 ] && cmp -s "$T/out" "$T/reg.jsonl" && ok "60 healthy records: byte for byte the same, one jq" || no "healthy read: $n jq rc=$rc"
{ cat "$T/reg.jsonl"; printf '{"event":"end"}'; } > "$T/nonl.jsonl"; calls _state_jsonl_read "$T/nonl.jsonl"
[ "$rc" = 0 ] && [ "$(wc -l < "$T/out" | tr -d ' ')" = 61 ] && ok "a last record without its newline is kept" || no "no-newline: rc=$rc lines=$(wc -l < "$T/out")"
{ head -3 "$T/reg.jsonl"; printf '{"event":"en'; } > "$T/cut.jsonl"; calls _state_jsonl_read "$T/cut.jsonl"
[ "$rc" = 0 ] && [ "$(wc -l < "$T/out" | tr -d ' ')" = 3 ] && grep -q truncated "$T/err" && ok "a half-written last record is dropped, saying so" || no "cut: rc=$rc $(cat "$T/err")"
{ head -2 "$T/reg.jsonl"; echo 'not json'; tail -1 "$T/reg.jsonl"; } > "$T/bad.jsonl"; calls _state_jsonl_read "$T/bad.jsonl"
[ "$rc" = 1 ] && [ "$(wc -l < "$T/out" | tr -d ' ')" = 2 ] && grep -q 'invalid state record' "$T/err" && ok "a corrupt record in the middle still stops the read" || no "corrupt: rc=$rc $(cat "$T/err")"
odd=""
for x in null false ''; do { head -1 "$T/reg.jsonl"; printf '%s\n' "$x"; tail -1 "$T/reg.jsonl"; } > "$T/v.jsonl"; calls _state_jsonl_read "$T/v.jsonl"; [ "$rc" = 1 ] || odd="$odd[$x]"; done
[ -z "$odd" ] && ok "null, false and empty records are still refused" || no "accepted: $odd"
OSRC_SESSION_REGISTRY="$T/reg.jsonl"
calls _session_registry_last_event nobody; [ "$n" = 0 ] && [ "$rc" = 0 ] && [ ! -s "$T/out" ] && ok "a lane that is not in the registry costs no jq" || no "absent lane: $n jq rc=$rc"
calls _session_registry_last_event s7; [ "$(jq -r .ts "$T/out")" = 7 ] && [ "$n" = 2 ] && ok "a registered lane is found in two jq, whatever the registry size" || no "present lane: $n jq $(cat "$T/out")"
echo "RESULT: $pass passed, $fail failed"; [ "$fail" = 0 ]
