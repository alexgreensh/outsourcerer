#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_notify.sh — a lane entering needs-you or done sends ONE notification to the person
# (lib/notify.sh): each state's headline, dedupe per lane+state with re-arm, the rate cap, quiet
# hours (held, then sent by the reminder), channel choice (custom command, osascript, notify-send,
# none) and one real `supervise` run whose approval event reaches the stub channel.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"; FX="$SCRIPT_DIR/fixtures/supervise"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-notify.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/panes" "$TMP/home"
export HOME="$TMP/home" OSRC_HEARTBEAT_DISABLED=1 OSRC_BLIND_TURN_GUARD=0 OSRC_STREAM=1
unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID OSRC_NOTIFY_QUIET OSRC_NOTIFY_MAX OSRC_NOTIFY_WINDOW
export OSRC_NOTIFY=1 OSRC_NOTIFY_CMD='printf "%s|%s|%s|%s|%s\n" "$1" "$2" "$OSRC_NOTIFY_LANE" "$OSRC_NOTIFY_STATE" "$OSRC_NOTIFY_KIND" >> "$NOTIFY_OUT"'
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
desk_on() { mkdir -p "$OSRC_HOME/notify"; echo on > "$OSRC_HOME/notify/desktop"; }   # what `outsourcerer notify on` writes
fresh() { export OSRC_HOME="$TMP/h$1" NOTIFY_OUT="$TMP/out$1"; mkdir -p "$OSRC_HOME"; : > "$NOTIFY_OUT"; }
# ev <kind> <target>...: log events through the real event sink, in one sourced shell.
# tick: what every supervise poll and beacon tick does with news that is still waiting.
tick() { ( . "$SCRIPT_DIR/../lib/atomic-claim.sh"; . "$SCRIPT_DIR/../lib/notify.sh"; _osrc_notify_drain tick ) }
# Only the two modules the sink needs are sourced (the full script takes seconds on a loaded host);
# the end-to-end case at the bottom drives the whole script.
ev() { ( . "$SCRIPT_DIR/../lib/supervise.sh"; . "$SCRIPT_DIR/../lib/atomic-claim.sh"; . "$SCRIPT_DIR/../lib/notify.sh"
         while [ $# -ge 2 ]; do _sv_append "$1" "$2" "detail with \$(rm -rf /) and code" "next" test; shift 2; done ) }
sent() { awk 'END { print NR }' "$NOTIFY_OUT" 2>/dev/null; }
# 2026-12-11 12:00 local and 03:00 local, as epochs, for quiet-hour tests.
noon="$(date -j -f '%Y-%m-%d %H:%M:%S' '2026-12-11 12:00:00' +%s 2>/dev/null || date -d '2026-12-11 12:00:00' +%s)"
night="$(date -j -f '%Y-%m-%d %H:%M:%S' '2026-12-11 03:00:00' +%s 2>/dev/null || date -d '2026-12-11 03:00:00' +%s)"
export OSRC_NOW="$noon"

echo "=== each state: one notification, fixed headline, no lane output ==="
fresh 1
export OSRC_NOTIFY_MAX=10   # the cap has its own section; six lanes here must all be told
ev approval L1 question L2 limit L3 failed L4 done L5 approval-not-landed L6
[ "$(sent)" = 6 ] && ok "six lanes, six notifications" || no "want 6, got $(sent): $(cat "$NOTIFY_OUT")"
grep -qx 'Outsourcerer: needs you|L1: approval held|L1|needs-you|approval' "$NOTIFY_OUT" && ok "approval -> needs-you, 'approval held'" || no "approval: $(cat "$NOTIFY_OUT")"
grep -qx 'Outsourcerer: needs you|L2: needs a decision|L2|needs-you|question' "$NOTIFY_OUT" && ok "question -> needs-you, 'needs a decision'" || no "question"
grep -qx 'Outsourcerer: needs you|L3: limit reached|L3|needs-you|limit' "$NOTIFY_OUT" && ok "limit -> needs-you, 'limit reached'" || no "limit"
grep -qx 'Outsourcerer: needs you|L4: failed|L4|needs-you|failed' "$NOTIFY_OUT" && ok "failed -> needs-you, 'failed'" || no "failed"
grep -qx 'Outsourcerer|L5: finished|L5|done|done' "$NOTIFY_OUT" && ok "done -> done, 'finished'" || no "done"
grep -qx 'Outsourcerer: needs you|L6: approval held|L6|needs-you|approval-not-landed' "$NOTIFY_OUT" && ok "approval-not-landed -> needs-you" || no "not-landed"
grep -q 'rm -rf\|detail with' "$NOTIFY_OUT" && no "event detail leaked into a notification" || ok "event detail text never reaches the notification"
[ "$(grep -c . "$OSRC_HOME/lanes/events.jsonl")" = 6 ] && ok "every event row is still logged" || no "events.jsonl rows wrong"
unset OSRC_NOTIFY_MAX
fresh 1b; ev approval D1 question D2 limit D3 failed D4 done D5 approval D6
[ "$(sent)" = 5 ] && ok "default cap: 6 lanes in one window -> 5 told, the 6th held" || no "default cap: $(sent)"

echo "=== not lane states: no notification ==="
fresh 2
ev idle L1 stalled L1 approved L1 drift L1 done all failed supervise card card
[ "$(sent)" = 0 ] && ok "idle/stalled/approved/drift and fleet rows (done all, failed supervise, card) send nothing" || no "sent: $(cat "$NOTIFY_OUT")"

echo "=== dedupe per lane+state, re-armed when the lane moves on ==="
fresh 3
ev approval L1 approval L1 approval-not-landed L1 question L1
[ "$(sent)" = 1 ] && ok "repeat approval, reminder and a question in the same needs-you state: one notification" || no "dedupe: $(cat "$NOTIFY_OUT")"
ev done L1
[ "$(sent)" = 2 ] && ok "needs-you -> done is a new state: told" || no "done after needs-you: $(sent)"
ev done L1; [ "$(sent)" = 2 ] && ok "done twice: once" || no "done dup: $(sent)"
ev approved L1 approval L1
[ "$(sent)" = 3 ] && ok "after another event kind (approved), the next approval is told again" || no "re-arm: $(sent)"
ev approval L2; [ "$(sent)" = 4 ] && ok "same state on another lane is its own notification" || no "other lane: $(sent)"

echo "=== rate cap: held, then sent by the reminder after the window ==="
fresh 4
export OSRC_NOTIFY_MAX=2 OSRC_NOTIFY_WINDOW=600
ev approval C1 approval C2 approval C3 approval C4
[ "$(sent)" = 2 ] && ok "cap 2 per window: 4 lanes -> 2 sent" || no "cap: $(sent)"
grep -q 'held-cap C3 needs-you' "$OSRC_HOME/notify/log" && ok "capped event is logged as held" || no "no held-cap log"
OSRC_NOW=$((noon + 300)) ev approval C3; [ "$(sent)" = 2 ] && ok "a reminder inside the window is still capped" || no "cap leak: $(sent)"
OSRC_NOW=$((noon + 601)) ev approval C3 approval C4
[ "$(sent)" = 3 ] && grep -qx 'Outsourcerer: needs you|Needs you: C3, C4.|C3 C4|needs-you|digest' "$NOTIFY_OUT" && ok "after the window, one notification names every held lane" || no "held never delivered: $(cat "$NOTIFY_OUT")"
OSRC_NOW=$((noon + 700)) ev approval C3; [ "$(sent)" = 3 ] && ok "and they are deduped from then on" || no "dup after cap: $(sent)"
unset OSRC_NOTIFY_MAX OSRC_NOTIFY_WINDOW

echo "=== quiet hours: held, sent by the first reminder after quiet ends ==="
fresh 5
export OSRC_NOTIFY_QUIET=22-7
OSRC_NOW="$night" ev question Q1
[ "$(sent)" = 0 ] && ok "03:00 inside 22-7 (wraps midnight): nothing sent" || no "quiet leak: $(sent)"
grep -q 'held-quiet Q1' "$OSRC_HOME/notify/log" && ok "quiet event logged as held" || no "no held-quiet log"
OSRC_NOW="$noon" ev question Q1
[ "$(sent)" = 1 ] && ok "12:00 reminder after quiet: told once" || no "after quiet: $(sent)"
OSRC_NOTIFY_QUIET=9-17 OSRC_NOW="$noon" ev done Q2; [ "$(sent)" = 1 ] && ok "12:00 inside 9-17 (same-day range): held" || no "day range: $(sent)"
OSRC_NOTIFY_QUIET=13-17 OSRC_NOW="$noon" ev done Q2; [ "$(sent)" = 2 ] && ok "12:00 outside 13-17: sent" || no "outside range: $(sent)"
OSRC_NOTIFY_QUIET=junk OSRC_NOW="$noon" ev done Q3; [ "$(sent)" = 3 ] && ok "a malformed quiet setting never silences" || no "junk quiet: $(sent)"
unset OSRC_NOTIFY_QUIET

echo "=== news waits until it is told: no reminder and no lane record needed ==="
fresh 5b
OSRC_NOTIFY_CMD='exit 7' ev done W1
[ "$(sent)" = 0 ] && [ -f "$OSRC_HOME/notify/pending/W1" ] && ok "a finished lane whose notification failed stays queued" || no "failed done not queued: $(ls -R "$OSRC_HOME/notify")"
OSRC_NOW=$((noon + 20)) tick; [ "$(sent)" = 0 ] && ok "a tick waits out the pause after a failure" || no "tick ignored the pause"
OSRC_NOW=$((noon + 61)) tick
grep -qx 'Outsourcerer|W1: finished|W1|done|done' "$NOTIFY_OUT" && ok "the next tick tells it, same words" || no "never resent: [$(cat "$NOTIFY_OUT")]"
OSRC_NOW=$((noon + 200)) tick; [ "$(sent)" = 1 ] && [ ! -f "$OSRC_HOME/notify/pending/W1" ] && ok "once" || no "told again: $(sent)"
OSRC_NOTIFY_CMD='exit 7' ev done W2
for i in 1 2 3 4 5 6 7; do OSRC_NOW=$((noon + 4000 * i)) OSRC_NOTIFY_CMD='exit 7' tick; done
grep -q 'failed W2 .*(try 2, again in 120 s)' "$OSRC_HOME/notify/log" && grep -q 'again in 1200 s' "$OSRC_HOME/notify/log" && ! grep -qE 'again in (1[3-9]|[2-9][0-9])[0-9][0-9] s' "$OSRC_HOME/notify/log" && ok "the pause grows to 20 min and no further" || no "backoff: $(cat "$OSRC_HOME/notify/log")"
OSRC_NOW=$((noon + 90000)) tick; [ "$(sent)" = 1 ] && grep -q 'dropped-old W2' "$OSRC_HOME/notify/log" && ok "after a day it is dropped, and the log says so" || no "old news: $(cat "$OSRC_HOME/notify/log")"
fresh 5c
OSRC_NOTIFY_QUIET=22-7 OSRC_NOW="$night" ev done N1 approval N2 done N3 cash-cap-warn N4
OSRC_NOTIFY_QUIET=22-7 OSRC_NOW=$((night + 600)) tick; [ "$(sent)" = 0 ] && ok "a tick inside quiet hours sends nothing" || no "quiet tick leak"
OSRC_NOTIFY_QUIET=22-7 OSRC_NOW="$noon" tick
[ "$(sent)" = 1 ] && grep -qx 'Outsourcerer: needs you|Needs you: N2. Cash cap 80% spent: N4. Finished: N1, N3.|N1 N2 N3 N4|needs-you|digest' "$NOTIFY_OUT" && ok "after quiet hours one notification says all of it" || no "digest: [$(cat "$NOTIFY_OUT")]"
fresh 5d; OSRC_NOTIFY_QUIET=22-7 OSRC_NOW="$night" ev done a1 done a2 done a3 done a4 done a5 done a6 done a7
OSRC_NOW="$noon" tick; grep -qx 'Outsourcerer|Finished: a1, a2, a3, a4, a5 and 2 more.|.*' "$NOTIFY_OUT" && ok "a long list is cut with a count" || no "long digest: [$(cat "$NOTIFY_OUT")]"
fresh 5e; OSRC_NOTIFY_QUIET=22-7 OSRC_NOW="$night" ev approval b1 approved b1
OSRC_NOW="$noon" tick; [ "$(sent)" = 0 ] && ok "news that stopped being true while it waited is not told" || no "stale news: [$(cat "$NOTIFY_OUT")]"

echo "=== channels ==="
ch() { ( . "$SCRIPT_DIR/../lib/atomic-claim.sh"; . "$SCRIPT_DIR/../lib/notify.sh"; _osrc_notify_channel ) }
mkdir -p "$TMP/mac" "$TMP/linux" "$TMP/bare"
for d in mac linux bare; do
  for t in date stat awk grep cut tr cat rm mv mkdir rmdir sleep sh jq sed head wc dirname basename pwd ps tail sort env perl readlink find ls touch; do
    p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -sf "$p" "$TMP/$d/$t"
  done
done
printf '#!/bin/sh\necho Darwin\n' > "$TMP/mac/uname"; printf '#!/bin/sh\necho "osascript $*" >> "$NOTIFY_OUT"\n' > "$TMP/mac/osascript"
printf '#!/bin/sh\necho Linux\n' > "$TMP/linux/uname"; printf '#!/bin/sh\necho "notify-send $*" >> "$NOTIFY_OUT"\n' > "$TMP/linux/notify-send"
printf '#!/bin/sh\necho Linux\n' > "$TMP/bare/uname"
chmod +x "$TMP"/*/uname "$TMP/mac/osascript" "$TMP/linux/notify-send"
desk_on
[ "$(ch)" = cmd ] && ok "OSRC_NOTIFY_CMD wins" || no "cmd channel: $(ch)"
[ "$(OSRC_NOTIFY=0 ch)" = none ] && ok "OSRC_NOTIFY=0 turns it off" || no "off: $(OSRC_NOTIFY=0 ch)"
[ "$(OSRC_NOTIFY_CMD='' PATH="$TMP/mac" ch)" = osascript ] && ok "macOS without a hook: osascript" || no "mac: $(OSRC_NOTIFY_CMD='' PATH="$TMP/mac" ch)"
[ "$(OSRC_NOTIFY_CMD='' PATH="$TMP/linux" ch)" = notify-send ] && ok "Linux with notify-send: notify-send" || no "linux: $(OSRC_NOTIFY_CMD='' PATH="$TMP/linux" ch)"
[ "$(OSRC_NOTIFY_CMD='' PATH="$TMP/bare" ch)" = none ] && ok "no channel at all: off" || no "bare: $(OSRC_NOTIFY_CMD='' PATH="$TMP/bare" ch)"
fresh 6; desk_on; OSRC_NOTIFY_CMD='' PATH="$TMP/mac" ev approval M1
grep -q '^osascript .*display notification.* Outsourcerer: needs you M1: approval held$' "$NOTIFY_OUT" && ok "osascript gets title and body as arguments (not spliced into the script)" || no "osascript call: $(cat "$NOTIFY_OUT")"
fresh 7; desk_on; OSRC_NOTIFY_CMD='' PATH="$TMP/linux" ev done N1
grep -qx 'notify-send -a Outsourcerer -- Outsourcerer N1: finished' "$NOTIFY_OUT" && ok "notify-send call" || no "notify-send call: $(cat "$NOTIFY_OUT")"
fresh 8; desk_on; OSRC_NOTIFY_CMD='' PATH="$TMP/bare" ev approval B1
[ ! -d "$OSRC_HOME/notify/lanes" ] && ok "no channel: nothing recorded as sent" || no "bare recorded state"

echo "=== a hung notifier is cut off and never blocks the event log ==="
fresh 9
t0="$(date +%s)"
OSRC_NOTIFY_TIMEOUT=1 OSRC_NOTIFY_CMD='sleep 30' ev approval H1
t1="$(date +%s)"
[ $((t1 - t0)) -le 6 ] && ok "hung hook bounded ($((t1 - t0))s)" || no "hung hook took $((t1 - t0))s"
grep -q '"target":"H1"' "$OSRC_HOME/lanes/events.jsonl" && ok "event row logged anyway" || no "row lost"
OSRC_NOTIFY_CMD='exit 3' ev question H2; grep -q '"target":"H2"' "$OSRC_HOME/lanes/events.jsonl" && ok "a failing hook does not fail the event sink" || no "failing hook broke append"

echo "=== end to end: a real supervise run on an approval pane notifies once ==="
unset OSRC_NOW
mkdir -p "$TMP/e2ebin"; ln -s "$SCRIPT_DIR/fake-bin/tmux-files" "$TMP/e2ebin/tmux"
export FAKE_TMUX_DIR="$TMP/panes" OSRC_CLAUDE_PROJECTS_DIR="$TMP/projects" OSRC_CLAUDE_SESSIONS_DIR="$TMP/ccsessions"
export OSRC_SUPERVISE_POLL=1 OSRC_SUPERVISE_CONFIRM=0 OSRC_SUPERVISE_SETTLE=0 OSRC_SUPERVISE_TICK_SECS=86400
fresh 10; mkdir -p "$OSRC_HOME/jobs" "$OSRC_HOME/sessions" "$OSRC_HOME/supervise/S" "$OSRC_HOME/owners/S"
date +%s > "$OSRC_HOME/supervise/S/tick.time"; : > "$OSRC_HOME/owners/S/a1"; cp "$FX/codex-approval.ansi" "$TMP/panes/a1.screen"
out="$(PATH="$TMP/e2ebin:$PATH" perl -e 'alarm shift; exec @ARGV' 60 "$SRC" supervise --session S 2>"$TMP/err")"
grep -q '^EVENT approval a1 ' <<<"$out" && ok "supervise prints EVENT approval a1" || no "supervise: [$out] $(tail -3 "$TMP/err")"
grep -qx 'Outsourcerer: needs you|a1: approval held|a1|needs-you|approval' "$NOTIFY_OUT" && [ "$(sent)" = 1 ] && ok "and the person got exactly one notification" || no "e2e notify: $(cat "$NOTIFY_OUT")"
out="$(PATH="$TMP/e2ebin:$PATH" OSRC_SUPERVISE_REMIND=0 OSRC_SUPERVISE_MAX_SECS=3 perl -e 'alarm shift; exec @ARGV' 60 "$SRC" supervise --session S 2>"$TMP/err")"
[ "$(sent)" = 1 ] && ok "the same approval seen again by the next supervise: still one" || no "e2e dup: $(cat "$NOTIFY_OUT")"
mkdir -p "$OSRC_HOME/notify/pending"; printf 'done 77 %s done\n' "$(date +%s)" > "$OSRC_HOME/notify/pending/gone1"
out="$(PATH="$TMP/e2ebin:$PATH" OSRC_SUPERVISE_REMIND=0 OSRC_SUPERVISE_MAX_SECS=3 perl -e 'alarm shift; exec @ARGV' 60 "$SRC" supervise --session S 2>"$TMP/err")"
grep -qx 'Outsourcerer|gone1: finished|gone1|done|done' "$NOTIFY_OUT" && ok "a real supervise tells news about a lane that is no longer in its registry" || no "supervise does not drain: $(cat "$NOTIFY_OUT")"

echo "=== $pass passed, $fail failed ==="
[ "$fail" -eq 0 ]
