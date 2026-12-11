#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_supervise_lock.sh — supervise's per-target lock (lib/supervise_dedupe.sh) has one holder at a time,
# and nothing slow runs under it past its stale limit (torture 2026-12-11 H6, H16).
#   H6: a stale lock broken by several processes at once had 2-6 holders (26/30 trials); release did not
#       check the owner, so a broken holder deleted its successor's lock; the honesty guard ran under the
#       lock bounded at 120 s, the same as the 120 s stale limit.
#   H16: one unchanged pass over a watched hand-in folder cost ~42 ms CPU per file under the lock
#       (about 600 files went past the stale limit).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-supervise-lock.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home"
export HOME="$TMP/home" OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_STREAM=1 OSRC_NOTIFY=0
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID OSRC_SESSION_REGISTRY
export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME/lanes/state"
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1
set +e +u
old() { touch -t 202001010000 "$1"; }   # a lock left by a killed run, long past any stale limit

echo "=== H6: a stale lock broken by six processes at once has exactly one new holder ==="
multi=0; L="$(_sv_lock_dir lane1)"
for t in $(seq 1 15); do
  rm -rf "$L" "$L".* "$TMP/holders"; mkdir "$L"; old "$L"
  for p in 1 2 3 4 5 6; do ( if _sv_target_lock lane1; then echo got >> "$TMP/holders"; sleep 0.4; fi ) & done; wait
  n="$(grep -c got "$TMP/holders" 2>/dev/null)"; [ "${n:-0}" -gt 1 ] && multi=$((multi + 1))
done
[ "$multi" = 0 ] && ok "15 trials, never more than one holder after a stale break" || no "$multi/15 trials had more than one holder"

echo "=== H6: release checks the owner ==="
rm -rf "$L" "$L".*
_sv_target_lock lane1 && ok "P1 takes the lock" || no "P1 could not take a free lock"
old "$L"                                 # P1 ran past the stale limit
( _sv_target_lock lane1 && { echo held > "$TMP/p2"; sleep 3; } ) & p2=$!
for i in 1 2 3 4 5 6 7 8 9 10; do [ -f "$TMP/p2" ] && break; sleep 0.1; done
[ -f "$TMP/p2" ] && ok "P2 breaks the stale lock while P1 still runs" || no "P2 did not break a stale lock"
_sv_target_unlock lane1                  # P1 finishes late and releases
[ -d "$L" ] && ok "P1's late release leaves P2's lock in place" || no "P1 released P2's lock (no owner check)"
( _sv_target_lock lane1 && echo held > "$TMP/p3" ); [ -f "$TMP/p3" ] && no "P3 holds the lock while P2 is still inside" || ok "P3 cannot take the lock while P2 holds it"
wait "$p2"
rm -rf "$L" "$L".*; ( _sv_target_lock lane1 && sleep 0.2 ); [ -d "$L" ] || no "setup: a holder that exits without release leaves its lock"
( _sv_target_lock lane1 && echo held > "$TMP/p4" ); [ -f "$TMP/p4" ] && ok "a lock whose owner died is taken at once (no 120 s wait)" || no "a dead owner's fresh lock blocks the target for the stale limit"

echo "=== H6: the honesty guard runs outside the target lock ==="
rm -rf "$L" "$L".*; rm -f "$TMP/under"
_sv_observe() { :; }; _sv_emit() { return 0; }
_osrc_honesty_midrun() { [ -d "$(_sv_lock_dir "$1")" ] && echo locked > "$TMP/under"; return 0; }
_sv_observe_emit lane1 "$(date +%s)" supervise S
[ -f "$TMP/under" ] && no "the honesty guard (up to OSRC_GUARDS_SECS) ran while holding the target lock" || ok "the honesty guard runs after the target lock is released"
[ -d "$L" ] && no "observe left the target lock behind" || ok "observe released the target lock"
_osrc_honesty_midrun() { sleep 2; }
( _sv_observe_emit lane1 "$(date +%s)" supervise S ) & sl=$!; sleep 0.5
( _sv_target_lock lane1 && echo held > "$TMP/p5" ); wait "$sl"
[ -f "$TMP/p5" ] && ok "another supervise observes the target while a slow guard runs" || no "a slow honesty guard blocks the target"
OSRC_SOURCED=1; set --; . "$SRC" >/dev/null 2>&1; set +e +u   # real observe/emit/guard again
b="$(OSRC_GUARDS_SECS='' _osrc_honesty_secs 2>/dev/null)"; hs="$(_osrc_honesty_lock_stale 2>/dev/null)"
[ -n "$b" ] && [ -n "$hs" ] && [ "$hs" -gt "$b" ] 2>/dev/null \
  && ok "the mid-run guard's own lock (stale ${hs}s) outlives its time bound (${b}s)" || no "mid-run guard bound [$b] vs its lock's stale limit [$hs]"

echo "=== H16: an unchanged pass over a 400-file hand-in folder stays far under the stale limit ==="
W="$TMP/handins"; mkdir -p "$W"; for i in $(seq 1 400); do echo done > "$W/L$i.DONE"; done
id="$(_sv_watch_add "$W")"
SECONDS=0; _sv_observe_watch "$id" supervise S; s=$SECONDS
[ "$s" -le 4 ] && ok "400 unchanged hand-in files observed in ${s}s" || no "400 unchanged hand-in files took ${s}s under the target lock"
[ "$(wc -l 2>/dev/null < "$(_sv_lanes)/events.jsonl" || echo 0)" -eq 0 ] 2>/dev/null && ok "no event for unchanged files" || no "unchanged files logged events"
echo again > "$W/L7.DONE"; printf 'x' > "$W/L9.DONE"; touch -t 203001010000 "$W/L9.DONE"; rm -f "$W/L11.DONE"
_sv_observe_watch "$id" supervise S
grep -q '"target":"L7.DONE"' "$(_sv_lanes)/events.jsonl" && grep -q '"target":"L9.DONE"' "$(_sv_lanes)/events.jsonl" \
  && ok "the batched scan still sees each rewritten hand-in" || no "rewrite missed: $(cat "$(_sv_lanes)/events.jsonl" 2>/dev/null)"
[ "$(grep -c . "$(_sv_lanes)/events.jsonl")" = 2 ] && ok "exactly the two rewritten files fire" || no "events: $(grep -c . "$(_sv_lanes)/events.jsonl")"
case "$SV_WT" in *" L400.DONE"*) ok "SV_WT still lists the folder's hand-in targets" ;; *) no "SV_WT lost targets: [${SV_WT:0:80}]" ;; esac
fp="$(_sv_fp "$W/L7.DONE")"; [ "$fp" = "$(cat "$(_sv_wstate "$id" "$W/L7.DONE")")" ] && ok "the stored fingerprint matches _sv_fp exactly" || no "fingerprint drift: [$fp] vs [$(cat "$(_sv_wstate "$id" "$W/L7.DONE")")]"
# A same-second, same-size rewrite with new content still fires (content hash in the fingerprint).
m="$(stat -f %m "$W/L20.DONE" 2>/dev/null || stat -c %Y "$W/L20.DONE")"; echo DONE > "$W/L20.DONE"
touch -t "$(date -r "$m" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$m" +%Y%m%d%H%M.%S)" "$W/L20.DONE"
_sv_observe_watch "$id" supervise S
grep -q '"target":"L20.DONE"' "$(_sv_lanes)/events.jsonl" && ok "same mtime and size, new content: still a re-hand-in" || no "content-only rewrite missed"

echo "=== H16: slow per-file work under the lock is bounded well under the stale limit ==="
W2="$TMP/slow"; mkdir -p "$W2"; for i in $(seq 1 8); do echo done > "$W2/S$i.DONE"; done
id2="$(_sv_watch_add "$W2")"; for i in $(seq 1 8); do echo redo > "$W2/S$i.DONE"; done
osrc_proof_handin() { sleep 1; return 0; }
SECONDS=0; OSRC_SUPERVISE_LOCK_STALE=8 _sv_observe_watch "$id2" supervise S; s=$SECONDS
[ "$s" -le 3 ] && ok "a pass with slow hand-in checks stops at its budget (${s}s, stale limit 8 s)" || no "a pass with slow hand-in checks ran ${s}s with an 8 s stale limit"
# Each pass handles at least the first changed file (the budget is checked before each), so 8 passes
# finish 8 files however loaded the machine is.
for k in 1 2 3 4 5 6 7 8; do OSRC_SUPERVISE_LOCK_STALE=8 _sv_observe_watch "$id2" supervise S; done
[ "$(grep -c '"target":"S[0-9]\.DONE"' "$(_sv_lanes)/events.jsonl")" = 8 ] && ok "later passes pick up every remaining hand-in, once each" \
  || no "budgeted scan: $(grep -c '"target":"S[0-9]\.DONE"' "$(_sv_lanes)/events.jsonl")/8 hand-ins logged"

echo; echo "supervise lock: $pass passed, $fail failed"
[ "$fail" = 0 ]
