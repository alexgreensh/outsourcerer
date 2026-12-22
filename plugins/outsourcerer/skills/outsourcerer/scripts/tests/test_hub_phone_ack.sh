#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_hub_phone_ack.sh -- phone sync baseline only moves on the orchestrator's ack, and the per-user
# lock has an owner (lib/hub-phone.sh). Torture findings M10 and M9 (hub-phone half).
#   1. M10: a payload the orchestrator never published is not lost. Every tick diffs against the last
#      ACKED baseline (`hub link synced`), so the next payload carries all unpublished changes and
#      removed ids; an unchanged unacked payload is not re-announced; the ack promotes the pending
#      baseline and drops the payload; a stale ack (an older payload id) is refused.
#      What an unacked payload carried is sent again even when it changed back or left the page: it may
#      have been published without the ack.
#   2. M10: an acked.json that does not parse is moved aside and the tick does a full sync that says so,
#      never a silent stop.
#   3. M9: the lock holds an owner (pid + token). A live holder older than 2 min keeps it; a dead
#      holder's lock is taken over at once; a contender that judged an OLD owner stale cannot steal
#      the new holder's lock; unlock only removes a lock that still holds our token; many contenders
#      on a dead holder's lock yield exactly one holder.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-phone-ack.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
TEST_TMP="$TMP"; trap 'rm -rf "$TEST_TMP"' EXIT
pass=0; fail=0; ok() { echo "PASS: $1"; pass=$((pass + 1)); }; bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
HOME="$TMP/home"; OSRC_HOME="$TMP/state"; export HOME OSRC_HOME; mkdir -p "$HOME" "$OSRC_HOME/hub/projects"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_HUB_NO_OPEN=1 OSRC_CATALOG_VALIDATE=0 GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_CODE_SESSION_ID OSRC_MC_SYNC OSRC_MC_SYNC_MIN; set --; . "$SRC" >/dev/null 2>&1
D="$OSRC_HOME/hub/mc-sync"; PAY="$D/payload.json"; LK="$D/lock"
EVS="$TMP/events"; : > "$EVS"
_sv_append() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$EVS"; }   # kind target detail next
nev() { grep -c '^mc-sync' "$EVS" | tr -d ' '; }
ids() { jq -c '[.projects[] | .id + ":" + .status]' "$PAY" 2>/dev/null; }
SD="$TMP/sv/S1"; mkdir -p "$SD" "$OSRC_HOME/owners/S1"; touch "$OSRC_HOME/owners/S1/lane1"
mk() { printf '{"generated_at":"x","projects":[{"id":"A","name":"A","status":"%s"},{"id":"B","name":"B","status":"%s"}],"limits":[]}' "$1" "$2" > "$SD/hub.json"; }
cmd_hub link https://claude.ai/artifact/abcdef123 >/dev/null 2>&1 || bad "pin"

echo "=== 1. the baseline moves only on the ack ==="
mk a1 b1; _osrc_phone_sync_tick "$SD" 1000
[ "$(nev)" = 1 ] && jq -e '.full == true' "$PAY" >/dev/null && ok "first sync is full" || bad "first: $(nev) $(ids)"
last_ev="$(tail -1 "$EVS")"; grep -q 'hub link synced' <<<"$last_ev" && ok "the mc-sync NEXT tells the orchestrator to ack with hub link synced" || bad "NEXT: $(tail -1 "$EVS")"
cmd_hub link synced >/dev/null 2>&1 && [ ! -e "$PAY" ] && [ -f "$D/acked.json" ] && ok "hub link synced promotes the baseline and drops the published payload" || bad "ack: $(ls "$D")"
# The orchestrator never publishes payload 2: A changes, then 5 min later B changes.
mk a2 b1; _osrc_phone_sync_tick "$SD" 1400
[ "$(ids)" = '["A:a2"]' ] && ok "A's change is sent" || bad "p2: $(ids)"
mk a2 b2; _osrc_phone_sync_tick "$SD" 1800
[ "$(ids)" = '["A:a2","B:b2"]' ] && ok "unpublished: the next payload still carries A's change along with B's" || bad "M10 lost change: p3 $(ids)"
n0="$(nev)"; _osrc_phone_sync_tick "$SD" 2200
[ "$(nev)" = "$n0" ] && [ "$(ids)" = '["A:a2","B:b2"]' ] && ok "nothing new since the unacked payload: no repeat wake, payload kept" || bad "spam: $(nev) vs $n0 $(ids)"
# A removed id in an unpublished payload is not lost either.
printf '{"generated_at":"x","projects":[{"id":"A","name":"A","status":"a2"}],"limits":[]}' > "$SD/hub.json"
_osrc_phone_sync_tick "$SD" 2600
printf '{"generated_at":"x","projects":[{"id":"A","name":"A","status":"a3"}],"limits":[]}' > "$SD/hub.json"
_osrc_phone_sync_tick "$SD" 3000
jq -e '.removed == ["B"] and ([.projects[].id] == ["A"])' "$PAY" >/dev/null && ok "an unpublished removed id stays in the next payload" || bad "M10 lost removed: $(jq -c . "$PAY" 2>/dev/null)"
sid="$(jq -r '.sync // empty' "$PAY")"
last_ev="$(tail -1 "$EVS")"; [ -n "$sid" ] && grep -q "hub link synced $sid" <<<"$last_ev" && ok "payload carries a sync id and NEXT names it" || bad "sync id: '$sid' $(tail -1 "$EVS")"
cmd_hub link synced 1 >/dev/null 2>&1 && bad "a stale ack (old sync id) was accepted" || ok "an ack for an older payload id is refused (a newer payload superseded it)"
[ -e "$PAY" ] || bad "stale ack dropped the payload"
cmd_hub link synced "$sid" >/dev/null 2>&1 && [ ! -e "$PAY" ] && ok "hub link synced <id> acks the current payload" || bad "ack id: $(ls "$D")"
printf '{"generated_at":"x","projects":[{"id":"A","name":"A","status":"a4"}],"limits":[]}' > "$SD/hub.json"
_osrc_phone_sync_tick "$SD" 3400
jq -e '.full == false and .removed == [] and ([.projects[].id] == ["A"])' "$PAY" >/dev/null && ok "after the ack, the next payload diffs against the acked baseline" || bad "post-ack: $(jq -c . "$PAY" 2>/dev/null)"
o="$(cmd_hub link synced 2>&1)"; rc=$?; o2="$(cmd_hub link synced 2>&1)"; rc2=$?
[ "$rc" = 0 ] && [ "$rc2" = 0 ] && case "$o2" in *"othing"*) true ;; *) false ;; esac && ok "a second ack with nothing pending is a harmless no-op" || bad "double ack: $rc $o / $rc2 $o2"
[ ! -d "$LK" ] && ok "every ack releases the lock" || bad "lock left"

cmd_hub link synced >/dev/null 2>&1

echo "=== 1b. published but not acked, then changed back ==="
mk c1 d1; _osrc_phone_sync_tick "$SD" 3710; [ "$(ids)" = '["A:c1","B:d1"]' ] || bad "1b start: $(ids)"
cmd_hub link synced >/dev/null 2>&1
mk c2 d1; _osrc_phone_sync_tick "$SD" 4020; n0="$(nev)"; pub="$(ids)"
[ "$pub" = '["A:c2"]' ] || bad "1b: expected A:c2 to be sent, got $pub"
mk c1 d1; _osrc_phone_sync_tick "$SD" 4330
[ "$(nev)" -gt "$n0" ] && [ "$(ids)" = '["A:c1"]' ] && ok "a sent change that is taken back is sent again as it now is" || bad "H5: the phone keeps the old state: $(nev) vs $n0 $(ids)"
printf '{"generated_at":"x","projects":[{"id":"A","name":"A","status":"c1"},{"id":"B","name":"B","status":"d1"},{"id":"N","name":"N","status":"n1"}],"limits":[]}' > "$SD/hub.json"
_osrc_phone_sync_tick "$SD" 4640; mk c1 d1; _osrc_phone_sync_tick "$SD" 4950
jq -e '.removed == ["N"] and ([.projects[].id] == ["A"])' "$PAY" >/dev/null && ok "a project that came and went between two acks is removed from the phone" || bad "H5 came and went: $(jq -c . "$PAY" 2>/dev/null)"
cmd_hub link synced >/dev/null 2>&1; n0="$(nev)"; _osrc_phone_sync_tick "$SD" 5260
[ "$(nev)" = "$n0" ] && [ ! -e "$PAY" ] && ok "after the ack nothing is left over" || bad "leftover: $(nev) vs $n0 $(ls "$D")"

echo "=== 1c. big pages, and a session on an older version ==="
jq -n '{generated_at:"x", limits:[], projects:[range(0;30) | {id:"p\(.)", name:"n", status:"s", note:("y" * 45000)}]}' > "$SD/hub.json"
_osrc_phone_sync_tick "$SD" 5600; cmd_hub link synced >/dev/null 2>&1
[ "$(wc -c < "$D/acked.json")" -gt 1200000 ] || bad "1c: the baseline is only $(wc -c < "$D/acked.json") bytes"
jq -c '.projects[3].status = "moved"' "$SD/hub.json" > "$TMP/h" && mv "$TMP/h" "$SD/hub.json"; _osrc_phone_sync_tick "$SD" 5910
[ "$(ids)" = '["p3:moved"]' ] && ok "a baseline over 1 MB still gives the changed doc" || bad "H1: a big baseline stops the sync: $(ids)"
sid="$(jq -r '.sync // empty' "$PAY")"; printf '{"full":false,"projects":[]}' > "$PAY"; printf '{"p":{},"l":"[]"}' > "$D/base.json"
cmd_hub link synced "$sid" >/dev/null 2>&1 && bad "acked a payload that another version had replaced" || ok "an ack is refused when payload.json is no longer the one it names"
n0="$(nev)"; _osrc_phone_sync_tick "$SD" 6220
[ "$(nev)" = $((n0 + 1)) ] && [ "$(ids)" = '["p3:moved"]' ] && ok "and the next tick sends it again, whatever base.json says" || bad "older version: $(nev) vs $n0 $(ids)"
cmd_hub link synced >/dev/null 2>&1; echo '{bad' > "$SD/hub.json"
e="$(_osrc_phone_sync_tick "$SD" 6600 2>&1)"; case "$e" in *"could not build the payload"*) ok "a payload that cannot be built says so" ;; *) bad "silent failure: [$e]" ;; esac
[ ! -d "$LK" ] || bad "a failed payload left the lock"
mk a5 b5; _osrc_phone_sync_tick "$SD" 7000; cmd_hub link synced >/dev/null 2>&1

echo "=== 2. a corrupt baseline never stops sync ==="
printf '{bad' > "$D/acked.json"; n0="$(nev)"
mk a5 b5; _osrc_phone_sync_tick "$SD" 7400
[ "$(nev)" = $((n0 + 1)) ] && jq -e '.full == true' "$PAY" >/dev/null && [ "$(ids)" = '["A:a5","B:b5"]' ] \
  && ok "an unreadable acked.json gives a full sync" || bad "M10 corrupt base: $(nev) vs $n0, $(ids)"
[ -f "$D/acked.json.corrupt" ] && ok "the bad baseline is moved aside to acked.json.corrupt" || bad "no acked.json.corrupt: $(ls "$D")"
last_ev="$(tail -1 "$EVS")"; grep -qi 'baseline' <<<"$last_ev" && ok "the event detail says the baseline was unreadable" || bad "detail: $(tail -1 "$EVS")"
cmd_hub link synced >/dev/null 2>&1; mk a6 b5; _osrc_phone_sync_tick "$SD" 7800
[ "$(ids)" = '["A:a6"]' ] && ok "after the ack, diffs resume against the new baseline" || bad "resume: $(ids)"
cmd_hub link synced >/dev/null 2>&1

echo "=== 3. the lock has an owner ==="
rm -rf "$LK"; DEAD="$(osrc_test_dead_pid)"
ago() { perl -e 'utime(time - $ARGV[1], time - $ARGV[1], $ARGV[0])' "$1" "$2"; }   # mtime <secs> ago
mkdir -p "$LK"; printf '%s %s\n' "$$" livetok > "$LK/owner"; ago "$LK" 300
_osrc_phone_lock && bad "M9: a live holder's lock older than 2 min was taken over" || ok "a live holder older than 2 min keeps the lock"
[ "$(cut -d' ' -f2 "$LK/owner" 2>/dev/null)" = livetok ] || bad "live owner file changed"
rm -rf "$LK"; mkdir -p "$LK"; printf '%s %s\n' "$DEAD" deadtok > "$LK/owner"
_osrc_phone_lock && [ "$(cut -d' ' -f2 "$LK/owner")" != deadtok ] && ok "a dead holder's lock is taken over at once" || bad "M9: dead holder not taken over: $(cat "$LK/owner" 2>/dev/null)"
mine="$(cut -d' ' -f2 "$LK/owner" 2>/dev/null)"
# B judged the OLD (dead) owner stale before we took over; its takeover must not touch our lock.
( eval "real_mv() $(type _osrc_phone_mv | sed 1,2d | sed '1s/^/{\
/')"; _osrc_phone_mv() { echo "$1" >> "$TMP/moved"; real_mv "$@"; }; _osrc_phone_takeover deadtok ) >/dev/null 2>&1 && bad "B took a lock that was no longer the stale one"
[ ! -s "$TMP/moved" ] && ok "and never moves it, so a third contender cannot slip in" || bad "M9: the new holder's lock was moved: $(cat "$TMP/moved")"
[ "$(cut -d' ' -f2 "$LK/owner" 2>/dev/null)" = "$mine" ] && [ -n "$mine" ] && ok "a contender that judged the old owner stale cannot steal the new holder's lock" || bad "M9: ABA steal: $(cat "$LK/owner" 2>/dev/null)"
( _OSRC_PHONE_TOKEN=othertok; _osrc_phone_unlock )
[ "$(cut -d' ' -f2 "$LK/owner" 2>/dev/null)" = "$mine" ] && ok "another holder's unlock leaves our lock alone" || bad "M9: foreign unlock removed our lock"
_osrc_phone_unlock; [ ! -e "$LK" ] && ok "our own unlock releases it" || bad "own unlock: $(ls -a "$LK")"
# A record of what was sent that cannot be read confirms nothing, and says so.
cp "$D/acked.json" "$TMP/acked.was" 2>/dev/null; had="$(cat "$D/base.pending.json" 2>/dev/null)"
for broken in '{"id":' '{}'; do printf '%s' "$broken" > "$D/base.pending.json"; rm -f "$PAY"
  msg="$(_osrc_phone_ack "" 2>&1)" && bad "an unreadable record was confirmed: $msg"
  case "$msg" in *unreadable*"nothing was confirmed"*) cmp -s "$D/acked.json" "$TMP/acked.was" && ok "an unreadable record ($broken) is refused, the baseline stays" || bad "baseline moved" ;; *) bad "unreadable record: $msg" ;; esac
done
rm -f "$D/base.pending.json"; [ -z "$had" ] || printf '%s' "$had" > "$D/base.pending.json"
# An ownerless (pre-owner, or crashed mid-create) lock still ages out after 2 min.
mkdir -p "$LK"; touch -t 202001010000 "$LK"
_osrc_phone_lock && ok "an ownerless lock older than 2 min is taken over" || bad "ownerless old"
_osrc_phone_unlock; mkdir -p "$LK"
_osrc_phone_lock && bad "a fresh ownerless lock was taken over" || ok "a fresh ownerless lock is respected"
rm -rf "$LK"
# Many contenders on a dead holder's lock: never two holders at once (each winner holds it 2 s).
mkdir -p "$LK"; printf '%s %s\n' "$DEAD" deadtok > "$LK/owner"; touch -t 202001010000 "$LK"; : > "$TMP/won"; : > "$TMP/overlap"
i=0; while [ "$i" -lt 12 ]; do
  ( if _osrc_phone_lock; then echo x >> "$TMP/won"; mkdir "$TMP/held" 2>/dev/null || echo x >> "$TMP/overlap"
      sleep 2; rmdir "$TMP/held" 2>/dev/null; _osrc_phone_unlock; fi ) &
  i=$((i + 1)); done; wait
w="$(wc -l < "$TMP/won" | tr -d ' ')"; o="$(wc -l < "$TMP/overlap" | tr -d ' ')"
[ "$w" -ge 1 ] && [ "$o" = 0 ] && ok "12 contenders on a dead holder's lock: one holder at a time ($w took it in turn)" || bad "M9: $o overlapping holders ($w wins)"
deb=0; for x in "$D"/lock.*; do [ -e "$x" ] && deb=1; done
[ ! -e "$LK" ] && [ "$deb" = 0 ] && ok "no lock or takeover debris left" || bad "debris: $(ls -a "$D")"

echo "--- $pass passed, $fail failed ---"
[ "$fail" = 0 ]
