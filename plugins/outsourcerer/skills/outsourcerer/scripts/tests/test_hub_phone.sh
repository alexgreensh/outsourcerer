#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_hub_phone.sh -- Mission Control on the phone, server half (lib/hub-phone.sh).
#   1. hub link pins ONE artifact URL per user: bad links refused, a second different URL refused,
#      --force switches, off and --clear; the file is private (600) and a symlink is refused.
#   2. hub report (and mc) print the phone link only when one is pinned.
#   3. The real supervise tick (_sv_tick) emits EVENT mc-sync with the payload path for the owning
#      session; nothing again inside OSRC_MC_SYNC_MIN; nothing when only clocks moved; only the
#      changed doc after a real change; a vanished project lands in `removed`.
#   4. Caps: docs over OSRC_MC_SYNC_DOC_MAX are trimmed, collections capped at OSRC_MC_SYNC_MAX_DOCS.
#   5. Unpinned: one "create it" event per day; `hub link off` / OSRC_MC_SYNC=0 stop all of it, and
#      off never loses the pinned URL (`hub link on` resumes).
#   6. Two sessions ticking at once: the per-user lock lets exactly one emit.
#   7. The delivered wake (supervise's batch printer) keeps both the card and the mc-sync events.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-phone.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
TEST_TMP="$TMP"; trap 'rm -rf "$TEST_TMP"' EXIT
pass=0; fail=0; ok() { echo "PASS: $1"; pass=$((pass + 1)); }; bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
HOME="$TMP/home"; OSRC_HOME="$TMP/state"; export HOME OSRC_HOME; mkdir -p "$HOME" "$OSRC_HOME/hub/projects"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_HUB_NO_OPEN=1 OSRC_CATALOG_VALIDATE=0 GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_CODE_SESSION_ID OSRC_MC_SYNC OSRC_MC_SYNC_MIN; set --; . "$SRC" >/dev/null 2>&1
URL="$OSRC_HOME/hub/artifact-url"; A=https://claude.ai/artifact/abc123XYZ; B=https://claude.ai/code/artifact/0f0e-99aa-77
EV="$OSRC_HOME/lanes/events.jsonl"; PAY="$OSRC_HOME/hub/mc-sync/payload.json"
evs() { jq -c -s '[.[] | select(.kind == "mc-sync")]' "$EV" 2>/dev/null || echo '[]'; }
nev() { evs | jq length; }

echo "=== 1. hub link ==="
cmd_hub link >/dev/null 2>&1 && bad "hub link with nothing pinned succeeded" || ok "hub link with nothing pinned says so and fails"
for u in http://claude.ai/artifact/abc123 https://evil.example/artifact/abc123 'https://claude.ai/artifact/abc;rm' https://claude.ai/artifact/; do
  cmd_hub link "$u" >/dev/null 2>&1 && bad "accepted a bad link: $u"
done; [ ! -e "$URL" ] && ok "non-claude.ai, http, odd-character and empty-id links are refused" || bad "bad link written: $(cat "$URL")"
o="$(cmd_hub link "$A" 2>&1)"; [ "$(cat "$URL")" = "$A" ] && case "$o" in *"on your phone: $A"*) true ;; *) false ;; esac \
  && ok "hub link <url> pins it and prints the phone link" || bad "pin: $o"
m="$(stat -c %a "$URL" 2>/dev/null || stat -f %Lp "$URL")"; [ "$m" = 600 ] && ok "the pin file is private (600)" || bad "mode $m"
cmd_hub link "$A" >/dev/null 2>&1 && ok "pinning the same URL again is a no-op success" || bad "re-pin same URL failed"
e="$(cmd_hub link "$B" 2>&1)"; rc=$?
[ "$rc" != 0 ] && [ "$(cat "$URL")" = "$A" ] && case "$e" in *"already lives at $A"*) true ;; *) false ;; esac \
  && ok "a second, different artifact is refused and names the one every session uses" || bad "second URL: rc=$rc $e"
[ "$(cmd_hub link)" = "$A" ] && ok "hub link with no argument prints the pinned URL" || bad "print: $(cmd_hub link 2>&1)"
cmd_hub link --force "$B" >/dev/null 2>&1 && [ "$(cat "$URL")" = "$B" ] && ok "--force switches the pinned artifact" || bad "force"
cmd_hub link --clear >/dev/null 2>&1 && [ ! -e "$URL" ] && ok "--clear unpins" || bad "clear"
ln -s "$TMP/elsewhere" "$URL"; cmd_hub link "$A" >/dev/null 2>&1 && bad "wrote through a symlinked pin file" || ok "a symlinked pin file is refused"
[ ! -e "$TMP/elsewhere" ] || bad "symlink target was written"; rm -f "$URL"

echo "=== 2. phone link in hub report and mc ==="
r="$(CLAUDE_CODE_SESSION_ID=sess-rep cmd_hub_report --status building 2>/dev/null)"
case "$r" in *"on your phone"*) bad "phone line printed with nothing pinned: $r" ;; *"Mission Control updated"*) ok "hub report prints no phone line when nothing is pinned" ;; *) bad "report: $r" ;; esac
cmd_hub link "$A" >/dev/null
r="$(CLAUDE_CODE_SESSION_ID=sess-rep cmd_hub_report --status building 2>/dev/null)"
case "$r" in *"Mission Control on your phone: $A"*) ok "hub report prints the pinned phone link" ;; *) bad "report: $r" ;; esac
grep -q '_osrc_phone_say' "$HERE/../lib/hub.sh" && ok "mc prints the phone link too (hub.sh calls _osrc_phone_say)" || bad "mc does not print it"

echo "=== 3. the supervise tick emits mc-sync ==="
# Real cards; the tick runs the real export. A long tick interval would skip; 1 s and a moving clock do not.
export OSRC_SUPERVISE_TICK_SECS=1
for s in sess-a sess-b; do
  jq -n --arg n "Project $s" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{name:$n,status:"building",pct:40,summary:"first",reportedAt:$t}' > "$OSRC_HOME/hub/projects/$s.json"
  mkdir -p "$OSRC_HOME/owners/$s" "$OSRC_HOME/hub/seen/$s"; touch "$OSRC_HOME/hub/seen/$s/.beat"
done
SV="$TMP/sv/sess-a"; mkdir -p "$SV"; rm -f "$EV"; NOW="$(date +%s)"
_sv_tick "$SV" "$NOW" >/dev/null 2>&1
[ -s "$SV/hub.json" ] || bad "the tick wrote no hub.json"
cp "$SV/hub.json" "$TMP/first.json"   # the export the baseline was built from
evs | jq -e --arg p "$PAY" --arg u "$A" 'length == 1 and .[0].owner == "sess-a" and .[0].target == "phone"
   and (.[0].next | contains($p) and contains($u) and contains("if_version"))' >/dev/null \
  && ok "the tick emits one mc-sync for the owning session, NEXT naming the payload, the URL and if_version" || bad "event: $(evs)"
jq -e '.full == true and ([.projects[].id] | index("sess-a") and index("sess-b")) and (.limits | type) == "array"' "$PAY" >/dev/null \
  && ok "the first sync after pinning is full: every project doc plus limits" || bad "payload: $(jq -c '{full,ids:[.projects[].id],l:(.limits|type)}' "$PAY")"
_sv_tick "$SV" $((NOW + 60)) >/dev/null 2>&1
[ "$(nev)" = 1 ] && ok "no second sync inside OSRC_MC_SYNC_MIN (5 min)" || bad "rate cap: $(nev) events"
# From here the diff runs on the captured export, edited by hand: the real export also moves with real
# time (an orchestrator going working -> idle is a genuine change), which would make the checks racy.
H="$SV/hub.json"; edit() { jq "$1" "$H" > "$TMP/h" && mv "$TMP/h" "$H"; }
cp "$TMP/first.json" "$H"   # the rate-cap tick re-exported at real time; edit the baseline's own export
cmd_hub link synced >/dev/null   # the orchestrator published the first payload and acks it: the baseline moves
edit '.generated_at += 400 | .projects |= map(.exported_at = "later" | .updated = "Fri 11 Dec, 23:59" | .cardAgeMin = 99 | .reportedAt = "2099-01-01T00:00:00Z")
      | .limits |= map(.age_s = 9 | .checked_at = 1 | .updatedAt = "x")'
_osrc_phone_sync_tick "$SV" $((NOW + 400))
[ "$(nev)" = 1 ] && ok "after the window, an export where only clocks moved sends nothing" || bad "clock-only change synced: $(jq -c '[.projects[]|.id]' "$PAY" 2>/dev/null)"
edit '.projects |= map(if .id == "sess-b" then .summary = "second" | .pct = 70 else . end)'
_osrc_phone_sync_tick "$SV" $((NOW + 800))
[ "$(nev)" = 2 ] && jq -e '.full == false and ([.projects[].id] == ["sess-b"]) and .limits == null' "$PAY" >/dev/null \
  && ok "a real change sends only the changed doc, not limits that did not change" || bad "diff: $(nev) $(jq -c '{full,ids:[.projects[].id],l:(.limits|type)}' "$PAY" 2>/dev/null)"
cmd_hub link synced >/dev/null
# A project that leaves the export (shipped and pruned, or its card gone) is listed for deletion.
edit '.projects |= map(select(.id != "sess-b"))'
_osrc_phone_sync_tick "$SV" $((NOW + 1200))
[ "$(nev)" = 3 ] && jq -e '.removed == ["sess-b"] and (.projects | length) == 0' "$PAY" >/dev/null \
  && ok "a project gone from the export lands in removed" || bad "removed: $(nev) $(jq -c . "$PAY" 2>/dev/null)"

echo "=== 4. caps ==="
big="$(jq -n '{generated_at:1, limits:[], projects:([range(0;60)] | map({id:"p\(.)", name:"n\(.)", status:"building", history:[range(0;400)|"h"], lanes:[range(0;80)|{id:"l\(.)",note:"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}]}))}')"
printf '%s\n' "$big" > "$TMP/big.json"
OSRC_MC_SYNC_DOC_MAX=3000 OSRC_MC_SYNC_MAX_DOCS=25 _osrc_phone_payload "$TMP/big.json" - "$TMP/bigp.json" 1
jq -e '(.projects | length) == 25 and .skipped == 35 and all(.projects[]; (tojson | length) <= 3000 and .truncated == true and (has("history") | not))' "$TMP/bigp.json" >/dev/null \
  && ok "collections capped at OSRC_MC_SYNC_MAX_DOCS and every doc trimmed under OSRC_MC_SYNC_DOC_MAX" || bad "caps: $(jq -c '{n:(.projects|length),skipped,max:([.projects[]|tojson|length]|max)}' "$TMP/bigp.json")"
OSRC_MC_SYNC_DOC_MAX=200 _osrc_phone_payload "$TMP/big.json" - "$TMP/bigp.json" 1
jq -e 'all(.projects[]; (tojson | length) <= 200 and .truncated == true and (has("lanes") | not))' "$TMP/bigp.json" >/dev/null \
  && ok "a doc still too big after trimming becomes a small stub" || bad "stub: $(jq -c '.projects[0]' "$TMP/bigp.json")"

echo "=== 5. unpinned and off ==="
cmd_hub link --clear >/dev/null; rm -f "$EV" "$OSRC_HOME/hub/mc-sync/last"
_osrc_phone_sync_tick "$SV" "$NOW"; _osrc_phone_sync_tick "$SV" $((NOW + 3600))
evs | jq -e 'length == 1 and (.[0].next | contains("hub link <url>")) and (.[0].detail | test("no phone artifact"))' >/dev/null \
  && ok "unpinned: one event asks to create the artifact and pin it, not again within a day" || bad "create ask: $(evs)"
_osrc_phone_sync_tick "$SV" $((NOW + 90000)); [ "$(nev)" = 2 ] && ok "the create ask repeats after 24 h" || bad "24h: $(nev)"
cmd_hub link off >/dev/null; _osrc_phone_sync_tick "$SV" $((NOW + 200000))
[ "$(nev)" = 2 ] && ok "hub link off stops the asks" || bad "off: $(nev)"
cmd_hub link on >/dev/null; cmd_hub link "$A" >/dev/null; rm -f "$OSRC_HOME/hub/mc-sync/last"
cmd_hub link off >/dev/null; _osrc_phone_sync_tick "$SV" $((NOW + 210000))
[ "$(nev)" = 2 ] && [ "$(cmd_hub link 2>/dev/null)" = "$A" ] && ok "hub link off with a pin stops syncing and keeps the one pinned URL" || bad "off with pin: $(nev) $(cmd_hub link 2>&1)"
cmd_hub link on >/dev/null; _osrc_phone_sync_tick "$SV" $((NOW + 220000))
[ "$(nev)" = 3 ] && ok "hub link on resumes syncing to the same artifact" || bad "on: $(nev)"
rm -f "$OSRC_HOME/hub/mc-sync/last" "$OSRC_HOME/hub/mc-sync/acked.json"
OSRC_MC_SYNC=0 _osrc_phone_sync_tick "$SV" $((NOW + 300000)); [ "$(nev)" = 3 ] && ok "OSRC_MC_SYNC=0 stops syncing" || bad "env off: $(nev)"

echo "=== 6. two sessions at once ==="
rm -f "$EV" "$OSRC_HOME/hub/mc-sync/last" "$OSRC_HOME/hub/mc-sync/acked.json"
SV2="$TMP/sv/sess-b"; mkdir -p "$SV2"; cp "$SV/hub.json" "$SV2/hub.json"
_osrc_phone_sync_tick "$SV" "$NOW" & _osrc_phone_sync_tick "$SV2" "$NOW" & wait
[ "$(nev)" = 1 ] && ok "two ticks at once: exactly one session syncs" || bad "concurrent: $(nev) $(evs)"
[ ! -d "$OSRC_HOME/hub/mc-sync/lock" ] && ok "the lock is released" || bad "lock left behind"

echo "=== 6b. an empty session is never woken for the phone ==="
rm -f "$OSRC_HOME/hub/mc-sync/last" "$OSRC_HOME/hub/mc-sync/acked.json"; n0="$(nev)"
SV3="$TMP/sv/sess-empty"; mkdir -p "$SV3"; cp "$SV/hub.json" "$SV3/hub.json"
_osrc_phone_sync_tick "$SV3" "$NOW"
[ "$(nev)" = "$n0" ] && ok "a session with no lanes and no card gets no mc-sync (its supervise still says done all)" || bad "empty session woken: $(evs)"

echo "=== 7. the delivered wake keeps card and mc-sync apart ==="
tab="$(printf '\t')"
rows="12${tab}100${tab}card${tab}card${tab}card stale${tab}hub report${tab}id1
12${tab}101${tab}mc-sync${tab}phone${tab}2 docs${tab}publish x${tab}id2"
out="$(_sv_deliver "$TMP/ledger" "$rows" batch 2>/dev/null)"
case "$out" in *"EVENT card card"*"EVENT mc-sync phone"*|*"EVENT mc-sync phone"*"EVENT card card"*) ok "one wake prints both EVENT card and EVENT mc-sync" ;; *) bad "deliver: $out" ;; esac

echo "--- $pass passed, $fail failed ---"
[ "$fail" = 0 ]
