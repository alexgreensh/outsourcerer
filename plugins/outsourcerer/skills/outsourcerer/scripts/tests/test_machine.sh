#!/usr/bin/env bash
# test_machine.sh -- a job sent to another computer (lib/machine.sh, lib/machine-host.sh) runs once, or
# not at all, whatever the connection does. Both sides are real; the wire is a function that can cut
# the request, cut the answer, or deliver an old request late.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/machine.XXXXXX")" || exit 1
export HOME="$TMP" OSRC_HOME="$TMP/here"; mkdir -p "$OSRC_HOME" "$TMP/there"
trap 'rm -rf "$TMP"' EXIT
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1; set +e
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
    lostexit) printf '%s' "$req" | there _mhost_handle; return 255 ;;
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
eq "two requests refused" "$(say '{"v":1,"op":"status","id":"a"} {"v":1,"op":"cancel","id":"b"}')" "bad request"
eq "no newline in an id" "$(say '{"v":1,"op":"status","id":"a\n"}')" "bad id"
eq "origin with embedded credentials" "$(say "$(jq -cn --argjson j "$JOB" '{v:1,op:"offer",id:"z",job:($j+{repo:"https://user@example.com/a/b"})}')")" "bad job"
WIRE=lostexit; offer lost; eq "SSH 255 overrides even a complete answer" "$(st lost)" unknown
WIRE=up; _machine_sync lost; eq "same job recovered" "$(st lost)" accepted
WIRE=down; offer withdrawn; _machine_reclaim withdrawn; WIRE=up; _machine_sync withdrawn
eq "a lost withdrawal is retried, never reoffered" "$(st withdrawn)" refused

# Eight offers and eight withdrawals of one id at once: one side wins and both callers agree on it.
offer_req="$(jq -cn --argjson j "$JOB" '{v:1,op:"offer",id:"race",job:$j}')"
for i in 1 2 3 4 5 6 7 8; do
  say "$offer_req" > "$TMP/r.o$i" & say '{"v":1,"op":"withdraw","id":"race"}' > "$TMP/r.w$i" &
done; wait
eq "a race has one outcome" "$(cat "$TMP"/r.* | sort -u | wc -l | tr -d ' ')" 1
offer s; for i in 1 2 3 4 5 6; do ( there _mhost_start s && echo x >> "$TMP/starts" ) & done; wait
eq "six starts at once, one worker" "$(wc -l < "$TMP/starts" | tr -d ' ')" 1

offer stale
_osrc_jq_set "$TMP/there/machine-host/jobs/stale.json" '.created=1'
_machine_sync stale; eq "no logged-in worker reaches an ending" "$(st stale)" failed
offer launcher; there _mhost_start launcher
_osrc_jq_set "$TMP/there/machine-host/jobs/launcher.json" '.started=1'
_machine_sync launcher; eq "a dead launcher ends" "$(st launcher)" failed
there _mhost_link launcher too-late && bad "linked after expiry" || ok "a late launcher cannot detach"
offer dead; there _mhost_start dead; there _mhost_link dead shadow
mkdir -p "$TMP/there/jobs/shadow"; echo running > "$TMP/there/jobs/shadow/status"
echo 1 > "$TMP/there/jobs/shadow/started_at"
( OSRC_JOBS="$TMP/there/jobs"; _machine_sync dead )
eq "dead linked supervisor reconciles" "$(st dead) $(cat "$TMP/there/jobs/shadow/status")" "failed interrupted"
offer vanished; there _mhost_start vanished; there _mhost_link vanished missing
_machine_sync vanished; eq "missing bg folder ends the hosted job" "$(st vanished)" failed
offer interrupted; there _mhost_start interrupted; there _mhost_link interrupted launching
mkdir -p "$TMP/there/jobs/launching"; echo launching > "$TMP/there/jobs/launching/status"
echo 1 > "$TMP/there/jobs/launching/started_at"
( OSRC_JOBS="$TMP/there/jobs"; _machine_sync interrupted )
eq "death after link but before detach" "$(st interrupted)" failed
offer pending; there _mhost_start pending; there _mhost_link pending queued
mkdir -p "$TMP/there/jobs/queued"; echo launching > "$TMP/there/jobs/queued/status"
date +%s > "$TMP/there/jobs/queued/started_at"
( OSRC_JOBS="$TMP/there/jobs"; _machine_cancel pending )
eq "cancel reaches the normal bg job" "$(st pending) $(cat "$TMP/there/jobs/queued/status")" "canceled canceled"

# Separate state, login and checkout on each side, a real detached supervisor
# and a real incremental bundle. Only the network and the model are fixtures.
export REAL_GIT="$(command -v git)" ENGINE="$SRC" FIXTURE="$TMP"
mkdir -p "$TMP/bin" "$TMP/client" "$TMP/desktop" "$TMP/origin"
cat > "$TMP/bin/ssh" <<'SSH'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$FIXTURE/ssh.log"
for option in StrictHostKeyChecking=yes ForwardAgent=no BatchMode=yes ConnectTimeout=6; do
  case " $* " in *" $option "*) ;; *) exit 99 ;; esac
done
while [ "$1" != -- ]; do shift; done
[ "$#" = 3 ] && [ "$3" = 'PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" "$HOME/.outsourcerer/bin/outsourcerer.sh" machine rpc' ] || exit 98
case "$2" in
  busy) cat >/dev/null; echo '{"v":1,"id":"probe","room":0,"gaps":[]}'; exit ;;
  offline) exit 255 ;;
  user@desk) ;;
  *) exit 97 ;;
esac
export HOME="$FIXTURE/desktop" OSRC_HOME="$FIXTURE/desktop/state" SSH_CONNECTION=fixture
cd "$HOME"
req="$(cat)"
op="$(jq -r .op <<<"$req")"
echo "$op" >> "$FIXTURE/requests"
if [ "$op" = bundle ] && mkdir "$FIXTURE/first-transfer" 2>/dev/null; then
  bash "$ENGINE" machine rpc <<<"$req"
  exit 255
fi
exec bash "$ENGINE" machine rpc <<<"$req"
SSH
cat > "$TMP/bin/git" <<'GIT'
#!/bin/bash
set -eu
case "$1" in
  clone)
    [ "$3" = -- ] && [ "$4" = https://example.invalid/project.git ] || exit 89
    export GIT_ALLOW_PROTOCOL=file
    exec "$REAL_GIT" clone --no-checkout -- "$FIXTURE/origin" "$5" ;;
  fetch|push|pull|ls-remote) exit 88 ;;
esac
exec "$REAL_GIT" "$@"
GIT
cat > "$TMP/bin/codex" <<'CX'
#!/bin/bash
set -eu
case "$1" in
  login) echo "Logged in using ChatGPT" ;;
  exec)
    case "$PWD" in "$FIXTURE"/desktop/state/machine-host/checkouts/*) ;; *) exit 86 ;; esac
    [ ! -e ignored.txt ] && [ -z "${SSH_CONNECTION:-}" ] || exit 85
    case "$*" in *'$(touch injected)'*) ;; *) exit 84 ;; esac
    echo claimed >> "$FIXTURE/claims"
    echo finished > answer
    git add answer
    git commit -qm answer
    echo "OSRC::DONE signed off"
    ;;
  *) exit 87 ;;
esac
CX
printf '#!/bin/sh\necho Aqua\n' > "$TMP/bin/launchctl"
printf '#!/bin/sh\nexit 88\n' > "$TMP/bin/curl"
chmod +x "$TMP/bin/"*
fixture() {
  local home="$TMP/$1"; shift
  env -i HOME="$home" OSRC_HOME="$home/state" TMPDIR="$TMP" PATH="$TMP/bin:$PATH" \
    FIXTURE="$TMP" ENGINE="$SRC" REAL_GIT="$REAL_GIT" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
    GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=test@example.invalid \
    OSRC_MC_AUTO_OPEN=0 OSRC_HEARTBEAT_DISABLED=1 OSRC_FLEET_SUPERVISION=0 OSRC_POLL=1 OSRC_BLIND_TURN_GUARD=0 \
    OSRC_NOTIFY=0 OSRC_CLOUD_ACK=1 OSRC_MODELS_AUTO_REFRESH=0 OSRC_CATALOG_VALIDATE=0 OSRC_NO_ADVISE=1 \
    OSRC_DISK_POLICY_POLL=1 OSRC_DISK_MONITOR_IDLE_TICKS=1 "$@"
}
client() { fixture client bash "$SRC" "$@"; }
desktop() { ( cd "$TMP/desktop" && fixture desktop bash "$SRC" "$@" ); }
cd "$TMP/origin" || exit 1
fixture client git init -q && echo ignored.txt > .gitignore && fixture client git add .gitignore &&
  fixture client git commit -qm base && fixture client git remote add origin https://example.invalid/project.git || exit 1
echo private > ignored.txt
client machine add desk user@desk && client machine add busy && client machine add gone offline || exit 1
eq "list registered name and target" "$(client machine ls | grep desk)" $'desk\tuser@desk'
client machine add desk other >/dev/null 2>&1 && bad "silent retarget" || ok "cannot silently retarget"
client machine add unsafe '-oProxyCommand=x' >/dev/null 2>&1 && bad "unsafe target" || ok "no SSH options as a host"
client machine rm gone && eq "remove" "$(client machine ls | wc -l | tr -d ' ')" 2
diag="$(client machine doctor desk)"
case "$diag" in *'needs-you sign in'*) ok "doctor identifies the missing worker" ;; *) bad "doctor: $diag" ;; esac
fixture desktop env SSH_CONNECTION=fixture bash "$SRC" machine worker --once >/dev/null 2>&1 &&
  bad "SSH ran the worker" || ok "SSH cannot launch a desktop worker"
desktop machine worker --once && client machine doctor desk && ok "worker ready" || bad "worker readiness"
echo dirty > 'draft notes'; echo more >> .gitignore
before="$(wc -l < "$TMP/ssh.log")"
refusal="$(client bg --on desk edit -m luna 'make a change' 2>&1)"
case "$refusal" in *'.gitignore'*'draft notes'*) ok "names modified and untracked paths" ;; *) bad "dirty: $refusal" ;; esac
eq "dirty work never offered" "$(wc -l < "$TMP/ssh.log")" "$before"
rm 'draft notes'; echo ignored.txt > .gitignore
client exclude add luna >/dev/null || exit 1
refusal="$(client bg --on desk edit -m luna 'test exclusion' 2>&1)"
case "$refusal" in *exclud*) ok "sender checks exclusions" ;; *) bad "no exclusion: $refusal" ;; esac
client exclude rm luna >/dev/null || exit 1
eq "exclusion happens before transport" "$(wc -l < "$TMP/ssh.log")" "$before"
jobid="$(client bg --on auto edit -m luna 'Write answer, preserve $(touch injected) as data')" || bad "dispatch"
if [ -n "$jobid" ]; then
  record="$TMP/client/state/machines/jobs/$jobid.json"
  eq "auto selects a worker with room" "$(jq -r .machine "$record")" desk
  eq "received a durable offer" "$(jq -r .state "$record")" accepted
  desktop machine worker --once || bad "worker tick"
  desktop machine worker --once || bad "second tick"
  client machine rm desk && client machine add desk offline || bad "retarget registry"
  if client wait "$jobid" --for 18 2>"$TMP/wait.log"; then ok "remote wait completes"
  else
    bad "wait failed"
    cat "$TMP/wait.log" "$TMP/desktop/state/machine-host/$jobid.log" "$TMP/desktop/state/jobs/"*/out.log >&2
  fi
  grep -F "$jobid unknown" "$TMP/wait.log" >/dev/null && ok "lost transfer stays unknown until a clean retry" || bad "lost bundle labeled done"
  eq "sent job includes the linked job's ending" "$(client status --json "$jobid" | jq -r .status)" done
  eq "one delegate" "$(cat "$TMP/claims")" claimed
  eq "branch fetched without a push" "$(git show "machine/$jobid:answer")" finished
  [ ! -f answer ] && [ ! -e injected ] && [ ! -e "$TMP/desktop/injected" ] && ok "checkout untouched" || bad "unsafe side effect"
  client result "$jobid" | grep -F 'signed off' >/dev/null && ok "result message" || bad "missing result"
  grep -F 'touch injected' "$TMP/ssh.log" && bad "prompt in SSH command" || ok "fixed command"
  eq "one local reservation" "$(jq -r --arg id "$jobid" 'select(.run_id==$id)|.lane' "$TMP/client/state/ledger.jsonl")" cx
  eq "commit belongs to the advertised branch" "$(git rev-parse "machine/$jobid")" "$(jq -r .head "$record")"
  eq "only one bundle retry" "$(grep -cx bundle "$TMP/requests")" 2
  eq "a transfer retry never offers the job again" "$(grep -cx offer "$TMP/requests")" 1
else bad "missing job id"; fi

echo; echo "RESULT: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
