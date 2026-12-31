#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_notify_paths.sh -- every user-facing event reaches the person, exactly once, and a failed
# send is retried:
#   H8  _osrc_event (spend, caps, cash cap 80% and park) notifies like _sv_append does; the 80%
#       warning and the park are two notifications, not one swallowed by the dedupe.
#   M7  composer-blocked (the D21 freeze) notifies as needs-you; neutral rows (drift, mc-sync,
#       unreviewed...) between two reminders do not re-arm the dedupe.
#   M8  a send that fails is not marked sent: the next reminder retries it.
#   M9  the notify lock has a holder: it is broken when that holder is dead or 60 s old (a pid can be
#       reused), two contenders never both hold it, a release never removes another holder's lock,
#       and its name is one that versions before 0.20 do not use.
#   M10 what happens while a send runs is not lost, and a notifier that ignores TERM is killed.
#   M6  approval rows stay live while the pane shows menu-unsent (menu still open).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; L="$HERE/../lib"; FXS="$HERE/fixtures/screen"
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-notify-paths.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME" "$TMP/bin"
unset OSRC_NOTIFY_QUIET OSRC_NOTIFY_MAX OSRC_NOTIFY_WINDOW OSRC_JOB_DIR CLAUDE_CODE_SESSION_ID
export OSRC_NOTIFY=1 OSRC_NOTIFY_MAX=50
export OSRC_NOTIFY_CMD='printf "%s|%s|%s|%s\n" "$2" "$OSRC_NOTIFY_LANE" "$OSRC_NOTIFY_STATE" "$OSRC_NOTIFY_KIND" >> "$NOTIFY_OUT"'
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
fresh() { export OSRC_HOME="$TMP/h$1" NOTIFY_OUT="$TMP/out$1"; mkdir -p "$OSRC_HOME"; : > "$NOTIFY_OUT"; }
# bounded <fn> ...: run a lock call with a 20 s ceiling, so a spinning lock fails instead of hanging
bounded() { ( "$@" ) & local p=$!; ( sleep 20; kill "$p" 2>/dev/null ) & local k=$!; wait "$p"; local r=$?; kill "$k" 2>/dev/null; wait "$k" 2>/dev/null; return $r; }
sent() { awk 'END { print NR }' "$NOTIFY_OUT" 2>/dev/null; }
ev() { ( . "$L/supervise.sh"; . "$L/atomic-claim.sh"; . "$L/notify.sh"
         while [ $# -ge 2 ]; do _sv_append "$1" "$2" "detail" "next" test; shift 2; done ) }
# spend-side helpers _osrc_event needs, as the real loader provides them
spend() { ( have(){ command -v "$1" >/dev/null 2>&1; }; _mkdir_private(){ mkdir -p "$1"; }; _owner_sid(){ :; }
            . "$L/supervise.sh"; . "$L/atomic-claim.sh"; . "$L/notify.sh"; . "$L/spend.sh" 2>/dev/null; "$@" ) >/dev/null 2>&1; }

echo "=== H8: _osrc_event notifies ==="
fresh 1
spend _osrc_event limit job-cap "cap:5h now:91" "status job-cap" cap
grep -q '|job-cap|needs-you|limit$' "$NOTIFY_OUT" && ok "a caps limit event (_osrc_event) notifies" || no "caps limit via _osrc_event: [$(cat "$NOTIFY_OUT")]"
spend _osrc_event limit job-cash 'cash-cap:$5 spent:$4.10 (82%)' "status job-cash" cashcap
spend _osrc_event limit job-cash 'cash-cap parked: spent $5.10 of $5 (note from out.log)' "result job-cash" cashcap
[ "$(grep -c '|job-cash|' "$NOTIFY_OUT")" = 2 ] && ok "cash cap 80% and park: two notifications" || no "cash cap rows: [$(cat "$NOTIFY_OUT")]"
grep -q '^job-cash: cash cap 80% spent|job-cash|' "$NOTIFY_OUT" && ok "80% headline is its own" || no "80% headline: [$(cat "$NOTIFY_OUT")]"
grep -q '^job-cash: cash cap reached, parked|job-cash|needs-you|' "$NOTIFY_OUT" && ok "park headline names the park" || no "park headline: [$(cat "$NOTIFY_OUT")]"
grep -qF '$' "$NOTIFY_OUT" && no "event detail leaked" || ok "no event detail in the notification"
spend _osrc_event approval launch "paid lane needs --spend-ok" "rerun with --spend-ok" spend
grep -q '|launch|needs-you|approval$' "$NOTIFY_OUT" && ok "a spend approval refusal notifies" || no "spend approval: [$(cat "$NOTIFY_OUT")]"
# the real cash-cap poll path (lib/cashcap.sh) drives the 80% row
fresh 1c; jd="$OSRC_HOME/jobs/j80"; mkdir -p "$jd"
cashpoll() { . "$L/cashcap.sh"; _osrc_cashcap_spent(){ echo 4.2; }
  jq -n '{applied:true,parked:false,cap:5}' > "$1/cashcap.json"; _osrc_cashcap_poll "$1" 0; }
spend cashpoll "$jd"
grep -q '^j80: cash cap 80% spent|j80|' "$NOTIFY_OUT" && ok "real _osrc_cashcap_poll at 84% notifies" || no "cashcap poll: [$(cat "$NOTIFY_OUT")] $(cat "$OSRC_HOME/lanes/events.jsonl" 2>/dev/null | head -2)"

echo "=== M7: composer-blocked notifies; neutral rows keep the dedupe ==="
fresh 2
ev composer-blocked K1
grep -q '^K1: composer blocked|K1|needs-you|composer-blocked$' "$NOTIFY_OUT" && ok "composer-blocked -> needs-you" || no "composer-blocked: [$(cat "$NOTIFY_OUT")]"
ev approval K2 drift K2 approval K2 unreviewed K2 approval K2 mc-sync K2 approval-not-landed K2
[ "$(grep -c '|K2|' "$NOTIFY_OUT")" = 1 ] && ok "drift/unreviewed/mc-sync between reminders: still one" || no "neutral re-arm: [$(cat "$NOTIFY_OUT")]"
ev approved K2 approval K2
[ "$(grep -c '|K2|' "$NOTIFY_OUT")" = 2 ] && ok "approved still re-arms" || no "approved re-arm: [$(cat "$NOTIFY_OUT")]"
ev idle K3 approval K3 idle K3 approval K3
[ "$(grep -c '|K3|' "$NOTIFY_OUT")" = 2 ] && ok "idle still re-arms" || no "idle re-arm: [$(cat "$NOTIFY_OUT")]"

echo "=== M8: a failed send is not marked sent, the reminder retries ==="
fresh 3
OSRC_NOTIFY_CMD='exit 7' ev approval R1
[ "$(sent)" = 0 ] || no "exit 7 wrote output?"
[ ! -f "$OSRC_HOME/notify/lanes/R1" ] && ok "failed send: lane not marked sent" || no "failed send marked: $(cat "$OSRC_HOME/notify/lanes/R1")"
grep -q 'failed R1' "$OSRC_HOME/notify/log" && ok "failed send logged" || no "no failed log: $(cat "$OSRC_HOME/notify/log" 2>/dev/null)"
ev approval R1
[ "$(sent)" = 1 ] && ok "the next reminder delivers it" || no "retry: $(sent)"
ev approval R1; [ "$(sent)" = 1 ] && ok "and then dedupes" || no "dup after retry: $(sent)"
fresh 3b; export OSRC_NOTIFY_MAX=1
OSRC_NOTIFY_CMD='exit 7' ev approval R2
ev approval R3
[ "$(sent)" = 1 ] && ok "a failed send does not use up the rate cap" || no "cap counted a failure: $(sent) $(cat "$OSRC_HOME/notify/log")"
export OSRC_NOTIFY_MAX=50
fresh 3c
OSRC_NOTIFY_TIMEOUT=1 OSRC_NOTIFY_CMD='sleep 30' ev question R4
[ ! -f "$OSRC_HOME/notify/lanes/R4" ] && ok "a timed-out send is not marked sent" || no "timeout marked sent"

tick() { ( . "$L/atomic-claim.sh"; . "$L/notify.sh"; OSRC_NOW=$(( $(date +%s) + $1 )) _osrc_notify_drain tick ); }
t0="$(date +%s)"; OSRC_NOTIFY_TIMEOUT=25 OSRC_NOTIFY_CMD='sleep 60' ev question R5 question R6 question R7
[ $(( $(date +%s) - t0 )) -lt 25 ] && ok "after a send that hung, events wait for the retry" || no "a hung notifier held three events for $(( $(date +%s) - t0 ))s"
tick 70; grep -q 'Needs you: R4, R5, R6, R7' "$NOTIFY_OUT" && ok "and the retry tells all of them" || no "after the hang: [$(cat "$NOTIFY_OUT")]"
fresh 3d; export OSRC_NOTIFY_MAX=1; ev question S1 done S1 question S1; export OSRC_NOTIFY_MAX=50
[ "$(sent)" = 1 ] || no "cap 1, but $(sent) sent"
tick 70; [ "$(grep -c '^S1: needs a decision' "$NOTIFY_OUT")" = 2 ] && ok "asked, finished while the cap held it, asked again: the new question is told" || no "a new question under the cap is lost: [$(cat "$NOTIFY_OUT")]"
ev question S1; [ "$(sent)" = 2 ] && ok "and only once" || no "told again: $(sent)"

echo "=== M10: events during a send, and a notifier that will not stop ==="
slow='printf "%s|%s|%s|%s\n" "$2" "$OSRC_NOTIFY_LANE" "$OSRC_NOTIFY_STATE" "$OSRC_NOTIFY_KIND" >> "$NOTIFY_OUT"; case "$2" in *approval*) sleep 4 ;; esac'
during() { # <lane>: an approval whose send takes 4 s, then the later kinds while it is still going out
  local l="$1" n=0; shift
  OSRC_NOTIFY_TIMEOUT=20 OSRC_NOTIFY_CMD="$slow" ev approval "$l" & local p=$!
  while [ "$(sent)" = 0 ] && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
  while [ $# -gt 0 ]; do ev "$1" "$l"; shift; done; wait "$p"; }
fresh 5; during E1 approved; ev approval E1
[ "$(grep -c '^E1: approval held' "$NOTIFY_OUT")" = 2 ] && ok "approved while its notification went out: the next approval is told" || no "approved during a send: [$(cat "$NOTIFY_OUT")]"
fresh 5b; during E2 done
grep -q '^E2: finished|' "$NOTIFY_OUT" && ok "finished while the approval went out: told too" || no "done during a send lost: [$(cat "$NOTIFY_OUT")]"
fresh 5c; ev approval F1 failed F1; grep -q '^F1: failed|' "$NOTIFY_OUT" && ok "a lane that fails after its approval was told: told" || no "failed after approval: [$(cat "$NOTIFY_OUT")]"
ev limit F2 limit-resumed F2 approval F2
[ "$(grep -c '|F2|' "$NOTIFY_OUT")" = 2 ] && ok "limit, resumed, then an approval: both told" || no "limit-resumed does not re-arm: [$(cat "$NOTIFY_OUT")]"
fresh 5d
spend _osrc_event approval paidlane "paid lane" "rerun" spend; spend _osrc_event approval paidlane "paid lane" "rerun" spend
[ "$(sent)" = 1 ] && ok "the same refused paid lane twice in a row: once" || no "refusal dup: $(sent)"
touch -t 202001010000 "$OSRC_HOME/notify/lanes/paidlane"; spend _osrc_event approval paidlane "paid lane" "rerun" spend
[ "$(sent)" = 2 ] && ok "and again an hour later" || no "a refused lane is silent for ever: $(sent)"
fresh 5e; t0="$(date +%s)"
( OSRC_NOTIFY_TIMEOUT=1 OSRC_NOTIFY_CMD='echo $$ > "$OSRC_HOME/stuck"; trap "" TERM; while :; do sleep 1; done' ev approval G1 ) & p=$!
( sleep 40; kill -KILL "$p" 2>/dev/null; pkill -KILL -P "$p" 2>/dev/null ) & k=$!
wait "$p"; r=$?; kill "$k" 2>/dev/null; wait "$k" 2>/dev/null
[ "$r" = 0 ] && [ $(( $(date +%s) - t0 )) -lt 35 ] && ok "a notifier that ignores TERM is killed ($(( $(date +%s) - t0 ))s)" || no "the notifier blocked its caller (rc $r)"
p="$(cat "$OSRC_HOME/stuck" 2>/dev/null)"; sleep 0.3
if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then ok "and it is really gone"; else no "the notifier is still running (pid ${p:-unknown})"; [ -z "$p" ] || kill -KILL "$p" 2>/dev/null; fi

echo "=== M9: the notify lock has a holder ==="
fresh 4; d="$OSRC_HOME/notify"; mkdir -p "$d"
# stat answers slowly, so every contender sees the same stale lock before any breaks it
for t in stat; do r="$(command -v $t)"; printf '#!/bin/sh\nsleep 0.4\nexec %s "$@"\n' "$r" > "$TMP/bin/$t"; chmod +x "$TMP/bin/$t"; done
# a lock without a holder, left 2020 by a run killed while taking it: six contenders break it at once
mkdir "$d/.turn"; touch -t 202001010000 "$d/.turn"
dead="$(osrc_test_dead_pid)"
: > "$TMP/holders"
for i in 1 2 3 4 5 6; do
  ( PATH="$TMP/bin:$PATH"; . "$L/atomic-claim.sh"; . "$L/notify.sh"
    if _osrc_notify_lock "$d"; then
      echo "in $i" >> "$TMP/holders"; mkdir "$TMP/cs" 2>/dev/null || echo "OVERLAP $i" >> "$TMP/holders"
      sleep 0.6; rmdir "$TMP/cs" 2>/dev/null; _osrc_notify_unlock "$d"
    fi ) &
done; wait
grep -q OVERLAP "$TMP/holders" && no "two holders at once: $(tr '\n' ' ' < "$TMP/holders")" || ok "a stale lock broken by six contenders: never two holders"
grep -q '^in ' "$TMP/holders" && ok "the stale lock (dead owner) was taken over" || no "nobody got the lock: $(cat "$TMP/holders")"
# a dead holder's lock is taken over at once
rm -rf "$d/.turn"; mkdir "$d/.turn"; printf '%s\n%s x\n' "$dead" "$dead" > "$d/.turn/pid"
( . "$L/atomic-claim.sh"; . "$L/notify.sh"; bounded _osrc_notify_lock "$d" ) && ok "a lock whose owner is dead is taken over" || no "dead owner's lock not taken over (or hung)"
# a live holder's lock is respected, but not for ever: after 60 s that pid belongs to something else
rm -rf "$d/.turn"; mkdir "$d/.turn"; printf '%s\n%s x\n' "$$" "$$" > "$d/.turn/pid"
( . "$L/atomic-claim.sh"; . "$L/notify.sh"; bounded _osrc_notify_lock "$d" ) && no "broke a live holder's lock" || ok "a lock with a live holder is not broken"
# a release removes only its own lock
( . "$L/atomic-claim.sh"; . "$L/notify.sh"; _osrc_notify_unlock "$d" )
[ -d "$d/.turn" ] && ok "unlock by a non-owner leaves the holder's lock" || no "unlock removed another holder's lock"
OSRC_NOTIFY_CMD="${OSRC_NOTIFY_CMD}" ev done U1
[ "$(sent)" = 0 ] && [ -f "$d/pending/U1" ] && grep -q 'lock-busy U1' "$d/log" && ok "news that finds the lock taken is queued and logged" || no "lock busy: sent $(sent), $(ls "$d/pending" 2>/dev/null), $(cat "$d/log" 2>/dev/null)"
touch -t 202001010000 "$d/.turn"
( . "$L/atomic-claim.sh"; . "$L/notify.sh"; bounded _osrc_notify_lock "$d" ) && ok "an old lock whose pid was reused is taken over" || no "a reused pid silences notifications for ever"
rm -rf "$d/.turn"
[ ! -e "$d/.lock" ] && ok "the lock name of earlier versions is left alone" || no "made $d/.lock, which 0.19 spins on"

echo "=== M6: approval rows stay live while the menu is open under unsent text ==="
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/tmux"; chmod +x "$TMP/bin/tmux"
for fx in cc-menu-composer-unsent cc-menu-composer-unsent-wrapped cc-menu-composer-unsent-keyed; do
  out="$( PATH="$TMP/bin:$PATH"; have(){ command -v "$1" >/dev/null 2>&1; }
    . "$L/screen.sh"; . "$L/handin_local.sh"
    _sv_target_stopped(){ return 1; }; _osrc_screen_engine_of(){ echo cc; }
    _osrc_screen_capture(){ cat "$FXS/$fx.ansi"; }
    _osrc_screen_analyze_text cc <<<"$(_osrc_screen_capture x)"; st="$OSRC_SCR_STATE"
    printf '%s ' "$st"; _sv_rows_live "$(printf '1\t100\tapproval\tlane1\tdetail\tnext\tid1')" )"
  case "$out" in "menu-unsent "*approval*lane1*) ok "$fx: approval row delivered" ;; *) no "$fx: [$out]" ;; esac
done

echo "=== $pass passed, $fail failed ==="
[ "$fail" -eq 0 ]
