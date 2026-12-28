#!/usr/bin/env bash
# test_machine.sh -- a job sent to another computer (lib/machine.sh, lib/machine-host.sh) runs once, or
# not at all, whatever the connection does. Both sides are real; the wire is a function that can cut
# the request, cut the answer, or deliver an old request late.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
TMP="$(mktemp -d)"; export HOME="$TMP" OSRC_HOME="$TMP/here"; mkdir -p "$OSRC_HOME" "$TMP/there"
trap 'rm -rf "$TMP"' EXIT
. "$SRC" >/dev/null 2>&1; set +e
. "$HERE/../lib/machine-host.sh"; . "$HERE/../lib/machine.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2', want '$3'"; }

there() { ( OSRC_HOME="$TMP/there"; "$@" ); }
WIRE=up
_machine_transport() {
  local req; req="$(cat)"
  case "$WIRE" in
    up)       printf '%s' "$req" | there _mhost_handle ;;
    noreply)  printf '%s' "$req" | there _mhost_handle >/dev/null; return 255 ;;
    late)     printf '%s' "$req" > "$TMP/late"; return 255 ;;
    garbage)  printf '%s' "$req" | there _mhost_handle >/dev/null; echo 'Welcome to this Mac'; ;;
    down)     return 255 ;;
  esac
}
JOB='{"repo":"https://example.com/a/b.git","base":"0123456789012345678901234567890123456789","brief":"say \"hi\"; $(touch x) `id`"}'
st() { _machine_get "$1" state; }
offer() { _machine_offer "$1" m1 "$JOB" >/dev/null 2>&1; }

offer a; eq "an accepted job" "$(st a)" accepted
eq "the brief arrives untouched" "$(jq -r .job.brief "$TMP/there/machine-host/jobs/a.json")" "$(printf '%s' "$JOB" | jq -r .brief)"
there _mhost_start a; _machine_sync a; eq "it runs" "$(st a)" running
WIRE=down; _machine_sync a; eq "a lost connection is unknown, not failed" "$(st a)" unknown
_machine_reclaim a && bad "a running job was handed out again" || ok "a running job is not handed out again"
WIRE=up; there _mhost_end a done lane/a abc; _machine_sync a; eq "back online, the result arrives" "$(st a) $(_machine_get a branch)" "done lane/a"
_machine_apply a '{"v":1,"id":"a","state":"running"}'; eq "a late answer does not reopen it" "$(st a)" done
WIRE=down; _machine_sync a; eq "an ended job stays ended offline" "$(st a)" done

WIRE=noreply; offer b; eq "accepted, but the answer was lost" "$(st b)" unknown
WIRE=up; _machine_reclaim b && bad "b would run twice" || ok "reclaim finds that it was accepted"
eq "and records it" "$(st b)" accepted
_machine_sync b; there _mhost_start b && ok "one start" || bad "one start"
there _mhost_start b && bad "started twice" || ok "no second start"

WIRE=late; offer c; WIRE=up
eq "a request in transit reads as absent there" "$(printf '{"v":1,"op":"status","id":"c"}' | there _mhost_handle | jq -r .state)" absent
_machine_reclaim c && ok "a job that never arrived can run here" || bad "reclaim c"
there _mhost_handle < "$TMP/late" >/dev/null; there _mhost_start c && bad "the late offer started a second worker" || ok "the late offer is refused"
eq "c" "$(st c)" refused

WIRE=down; offer d; _machine_reclaim d && bad "reclaimed without an answer" || ok "no answer, no reclaim"
_machine_cancel d >/dev/null 2>&1; eq "a cancel that did not get through" "$(st d)" unknown
WIRE=up; _machine_sync d; eq "is sent again" "$(st d)" canceled

offer e; there _mhost_start e; _machine_cancel e; eq "cancel while it runs" "$(st e)" canceling
there _mhost_end e canceled; _machine_sync e; eq "canceled once it confirms" "$(st e)" canceled
offer f; _machine_cancel f; eq "cancel before it starts" "$(st f)" canceled
there _mhost_start f && bad "a canceled job started" || ok "a canceled job never starts"

WIRE=garbage; offer g; eq "an answer that is not ours" "$(st g)" unknown; WIRE=up; _machine_sync g; eq "asked again" "$(st g)" accepted
printf 'broken' > "$TMP/there/machine-host/jobs/g.json"; _machine_sync g; eq "an unreadable record there is unknown" "$(st g)" unknown
offer h; rm "$TMP/there/machine-host/jobs/h.json"; _machine_reclaim h && bad "h reclaimed" || ok "an accepted job is never reclaimed"
_machine_sync h; eq "a record that vanished there is unknown" "$(st h)" unknown

say() { printf '%s' "$1" | there _mhost_handle | jq -r '.error // .state'; }
eq "same id, other work" "$(say "$(jq -cn --argjson j "$JOB" '{v:1,op:"offer",id:"a",job:($j+{brief:"other"})}')")" "this id already belongs to other work"
eq "a path as id" "$(say '{"v":1,"op":"cancel","id":"../x"}')" "bad id"
eq "a repo that runs a command" "$(say "$(jq -cn --argjson j "$JOB" '{v:1,op:"offer",id:"z",job:($j+{repo:"ext::sh -c id"})}')")" "bad job"
eq "not JSON" "$(say 'hello')" "bad request"

# Eight offers and eight withdrawals of one id at once: one side wins and both callers agree on it.
offer_req="$(jq -cn --argjson j "$JOB" '{v:1,op:"offer",id:"race",job:$j}')"
for i in 1 2 3 4 5 6 7 8; do
  say "$offer_req" > "$TMP/r.o$i" & say '{"v":1,"op":"withdraw","id":"race"}' > "$TMP/r.w$i" &
done; wait
eq "a race has one outcome" "$(cat "$TMP"/r.* | sort -u | wc -l | tr -d ' ')" 1
offer s; for i in 1 2 3 4 5 6; do ( there _mhost_start s && echo x >> "$TMP/starts" ) & done; wait
eq "six starts at once, one worker" "$(wc -l < "$TMP/starts" | tr -d ' ')" 1

echo; echo "RESULT: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
