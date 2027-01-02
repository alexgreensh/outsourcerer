#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_hub_export_truth.sh -- the export says what is true, or says it could not read it:
#   board    a job that waits on a person shows although the board lists tracks, not jobs
#   size     a board over the 128 KB Linux allows for one argument still exports; no export is ever empty with rc 0
#   records  one unreadable record (a question, a job's meta) never hides the ones beside it
#   words    a note is not a question, "pending" is not an answer, a blocked job asks and did not fail
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-extruth.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
t(){ if jq -e "$2" >/dev/null 2>&1 <<<"$3"; then ok "$1"; else no "$1: $(head -c 600 <<<"$3")"; fi; }
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_HUB_NO_OPEN=1 OSRC_CATALOG_VALIDATE=0 GIT_CONFIG_NOSYSTEM=1
export OSRC_JOBS="$OSRC_HOME/jobs" OSRC_CLAUDE_SESSIONS_DIR="$HOME/.claude/sessions" OSRC_CLAUDE_PROJECTS_DIR="$HOME/.claude/projects"
H="$OSRC_HOME/hub"; mkdir -p "$OSRC_CLAUDE_SESSIONS_DIR" "$OSRC_CLAUDE_PROJECTS_DIR" "$OSRC_JOBS" "$H/projects" "$H/decisions" "$H/seen/s-b"
lib() { ( unset CLAUDE_CODE_SESSION_ID OUTSOURCERER_DEPTH; OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; "$@" ); }
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
job() { mkdir -p "$OSRC_JOBS/$1" "$OSRC_HOME/owners/s-b"; : > "$OSRC_HOME/owners/s-b/$1"; echo "$2" > "$OSRC_JOBS/$1/status"; echo 3 > "$OSRC_JOBS/$1/exit"; printf '{"id":"%s","provider":"codex","model":"m"}\n' "$1" > "$OSRC_JOBS/$1/meta.json"; }

echo "=== board ==="
touch "$H/seen/s-b/.beat"; job j-perm permission-blocked; job j-ask blocked; job j-named blocked; job j-ok done
jq -n --arg at "$now" '{name:"Boarded", status:"building", reportedAt:$at, board:{tasks:[{id:"t1", short:"One", status:"Building", lane:"j-named"},
  {id:"t2", short:"Two", status:"Merged", lane:"j-ask"}], decisions:[]}}' > "$H/projects/s-b.json"
doc="$(lib cmd_hub_export 2>/dev/null | jq -c '.projects[] | select(.id == "s-b")')"
t "stopped jobs without an actionable prompt go to the lead" '[.jobsWaiting[] | "\(.id)=\(.attention)=\(.attentionState)=\(.ask)"] | sort == ["j-ask=question=stuck=lead","j-perm=approval=stuck=lead"]' "$doc"
t "a job named by an open track marks that track instead of being listed twice" '.lanes[] | select(.id == "t1") | .attention == "question" and .attentionState == "stuck" and .ask == "lead"' "$doc"
t "a merged track is not reopened by an old job" '.lanes[] | select(.id == "t2") | .attention == "finished"' "$doc"
t "no working field leaks into the export" 'has("_jobs") | not' "$doc"
two="$(lib _osrc_hub_group '[{"id":"a","projectKey":"k","lanes":[],"decisions":[],"_jobs":[{"id":"x","state":"approval"}]},{"id":"b","projectKey":"k","lanes":[{"id":"y","status":"Building","proof":{"stopped":true}}],"decisions":[],"proofStops":[]}]')"
t "two sessions on one project keep their waiting jobs and their session" '.[0]._jobs == [{"id":"x","state":"approval","orch":"a"}]' "$two"

echo "=== size ==="
jq -n --arg at "$now" '("x" * 1500) as $pad | {name:"Big", status:"building", reportedAt:$at, board:{tasks:[range(0; 150) | {id:"b\(.)", short:"Track \(.)", status:"Building", note:$pad}],
  decisions:[range(0; 60) | {id:"Q\(.)", q:"Question \(.)?", why:$pad}]}}' > "$H/projects/s-big.json"
all="$(lib cmd_hub_export 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(wc -c < "$H/projects/s-big.json")" -gt 131072 ] || no "big export: rc=$rc"
t "a board over 128 KB exports whole" '(.projects[] | select(.id == "s-big") | (.lanes | length) == 150 and (.decisions | length) == 60) and (.projects | any(.id == "s-b"))' "$all"
rm -f "$H/projects/s-big.json"
out="$( (OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; _osrc_hub_name_finish() { return 0; }; _osrc_hub_export_run) 2>/dev/null)"; rc=$?
[ -z "$out" ] && [ "$rc" != 0 ] && ok "an export that could not be assembled fails out loud" || no "empty export: rc=$rc '$(head -c 80 <<<"$out")'"

echo "=== records ==="
echo '[{"q":""},"oops",7,{"q":"Ship it?","options":"yes"},{"id":"K","q":"Which one?","options":["a","b"]}]' > "$H/decisions/s-d.json"
d="$(lib _osrc_hub_decisions s-d)"
t "a broken question is skipped; ids keep their place in the file" '[.[] | "\(.id):\(.options | length)"] == ["D4:0","K:2"]' "$d"
echo '[{"id":"A","q":"One?","status":"answered"},{"id":"B","q":"Two?","status":"Decided"},{"id":"C","q":"Three?"},{"id":"D","q":"Four?","status":"open"}]' > "$H/decisions/s-d.json"
t "a question answered in other words is done, the open ones still wait" 'map(.status) == ["done","done","wait","open"]' "$(lib _osrc_hub_decisions s-d)"
echo '{"id":' > "$OSRC_JOBS/j-ok/meta.json"
t "a job whose record is broken is still listed with its id" '.job_id == "j-ok" and .status == "done"' "$(lib _job_json j-ok)"
c="$(lib _osrc_hub_history_cands_fast)"
case "$c" in *"j-ask|job|"*"|blocked|requested m|"*) ok "one unreadable job record does not empty the history of the others" ;; *) no "history: $c" ;; esac
t "an unreadable project never folds away as quiet" '.quiet == false and (.exportError | length) > 0' "$(lib _osrc_hub_stub_project s-x 1 now why)"
for id in .. . a/b; do out="$(lib cmd_cancel "$id" 2>&1)"; case "$out" in *"not a job id"*) ;; *) no "cancel $id: $out" ;; esac; done; ok "cancel refuses an id that is a path"

echo "=== words ==="
b="$(jq -n '{board:{tasks:[{id:"t"}], decisions:[{id:"R", title:"Never push on Friday"}, {id:"T", title:"Ship on Friday?"}, {id:"P", q:"Price?", answer:"pending"},
  {id:"A", q:"Name?", answer:"Fern"}, {id:"O", title:"Pick a color", options:"red"}, {id:"S", title:"Old", status:"Answered"}]}}')"
out="$(lib _osrc_hub_apply_board '{"decisions":[],"lanes":[]}' "$b")"
t "a rule is a note, a title with ? is a question, pending is not an answer" '[.decisions[] | "\(.id)=\(.status)"] == ["R=note","T=wait","P=wait","A=done","O=note","S=done"] and (.decisions[2] | has("answer") | not)' "$out"
old="$(lib eval 'jq -r --argjson lim 60 --argjson now "$(date +%s)" "$_OSRC_QUESTION_JQ $_SG_OLD_JQ"' <<<"$(jq '.board.decisions | map(. + {askedAt:"2020-01-01T00:00:00Z"})' <<<"$b")")"
[ "$old" = "T (Ship on Friday?), P (Price?)" ] && ok "the stop guard asks only about what the page calls open" || no "stale questions: $old"
# A board keeps the finished jobs that still need a verdict, and a merged card keeps its board whichever session leads.
now="$(date +%s)"; D='{"id":"p","liveLanes":0,"decisions":[],"lanes":[{"id":"j1","short":"j1","status":"Done","state":"done","ended":true,"reviewNeedsYou":{"item":"r1"}},{"id":"j2","short":"j2","status":"Done","state":"done","ended":true,"proof":{"stopped":true}},{"id":"j3","short":"j3","status":"Done","state":"done","ended":true}]}'
C='{"board":{"freeze":"Thu","tasks":[{"id":"T1","short":"One","status":"Building","pct":40}]}}'
bd="$(lib _osrc_hub_apply_board "$D" "$C")"; out="$(lib _osrc_hub_truth "$bd" "$now")"
t "finished work that needs a verdict shows under a board, settled work does not" '[.jobsWaiting[] | "\(.id)=\(.attention)"] == ["j1=review","j2=proof"]' "$out"
for at in 9 1; do
  A='{"id":"s1","projectKey":"k","orchestrators":[{"id":"s1","lastAt":'$at'}],"liveLanes":1,"decisions":[],"lanes":[]}'
  B="$(lib _osrc_hub_apply_board '{"id":"s2","projectKey":"k","orchestrators":[{"id":"s2","lastAt":5}],"liveLanes":1,"decisions":[],"lanes":[]}' "$C")"
  t "the board stays on the card (other session active at $at)" '.[0] | .boardTracks == 1 and .freeze == "Thu" and .pct == 40' "$(lib _osrc_hub_group "[$A,$B]")"
done
# Runs without an owner: real counts, and one that waits keeps the card.
sleep 60 & sp=$!; mkdir -p "$OSRC_HOME/jobs"
for i in 1 2 3; do mkdir -p "$OSRC_HOME/jobs/un$i"; echo running > "$OSRC_HOME/jobs/un$i/status"; echo $sp > "$OSRC_HOME/jobs/un$i/pid"; echo '{}' > "$OSRC_HOME/jobs/un$i/meta.json"; done
mkdir -p "$OSRC_HOME/jobs/un4"; echo permission-blocked > "$OSRC_HOME/jobs/un4/status"; echo '{}' > "$OSRC_HOME/jobs/un4/meta.json"
t "three runs without an owner count as three" '.sessionsNow == 3 and .liveLanes == 1' "$(lib _osrc_hub_unowned_project "$now" 10:00)"
rm -rf "$OSRC_HOME"/jobs/un[123]; kill $sp 2>/dev/null
t "one that waits on you is on the page by itself" '[.projects[] | select(.id == "unowned") | .lanes[].attention] == ["approval"]' "$(lib cmd_hub_export)"
lib eval 'OSRC_HUB_FAST=1 _osrc_hub_unowned_has_live' && ok "the live page keeps it too" || no "the fast check drops a waiting run"
# A busy day leaves hundreds of finished runs: the card lists the newest, every one that waits, and says how many it left out.
for i in $(seq 101 160); do mkdir -p "$OSRC_JOBS/un$i"; echo done > "$OSRC_JOBS/un$i/status"; echo 0 > "$OSRC_JOBS/un$i/exit"; echo '{}' > "$OSRC_JOBS/un$i/meta.json"; done
mkdir -p "$OSRC_HOME/proof/un102" "$OSRC_HOME/review/items"; echo '{"stopped": true, "fails": 3}' > "$OSRC_HOME/proof/un102/rounds.json"
echo '{"id":"un103-r","lane":"un103","state":"needs-you"}' > "$OSRC_HOME/review/items/un103-r.json"
echo '{"id":"un104-r","lane":"un104","state":"approved"}' > "$OSRC_HOME/review/items/un104-r.json"
echo '{"id":' > "$OSRC_HOME/review/items/un101-r.json"; touch -t 202001010000 "$OSRC_JOBS/un4" "$OSRC_JOBS/un103"   # one unreadable record; two that wait since long ago
mkdir -p "$OSRC_JOBS/un100"; echo done > "$OSRC_JOBS/un100/status"; touch -t 202001010000 "$OSRC_JOBS/un100"
mine="$(printf '%s\n' un160 j-ok j-ask j-named j-perm)"; picked="$(lib _osrc_hub_unowned_jobs "$mine")"
[ "$(grep -c '^un' <<<"$picked")" = 23 ] && ok "60 finished runs become the newest 20 and the 3 that wait" || no "picked: $(tr '\n' ' ' <<<"$picked")"
[ "$(grep -xc -e un4 -e un102 -e un103 <<<"$picked")" = 3 ] && ok "a run that waits (permission, proof, review) is never cut, however old" || no "a waiting run is missing: $(tr '\n' ' ' <<<"$picked")"
grep -qx un159 <<<"$picked" && ! grep -qx -e un160 -e un104 -e un100 <<<"$picked" && ok "claimed, settled and day-old runs take no place" || no "wrong rows: $(tr '\n' ' ' <<<"$picked")"
[ "$(tail -n 1 <<<"$picked")" = +37 ] && ok "the runs left out are counted" || no "count: $(tail -n 1 <<<"$picked")"
zero="$(OSRC_HUB_UNOWNED_ENDED=0 lib _osrc_hub_unowned_jobs "$mine" | tr '\n' ' ')"
[ "$zero" = "un102 un103 un4 +57 " ] && ok "OSRC_HUB_UNOWNED_ENDED=0 lists only what waits" || no "zero: $zero"
t "the card shows the picked rows and says how many more there were" '(.lanes | length) == 23 and (.tagline | test(" 38 more finished in the last day"))' "$(lib _osrc_hub_unowned_project "$now" 10:00)"
# The page's own path (OSRC_HUB_FAST=1) with one reason to wait at a time, and nothing running.
fast() { rm -rf "$OSRC_HOME/hub/cache" "$OSRC_HOME/hub/flight"; OSRC_HUB_FAST=1 lib cmd_hub_export 2>/dev/null | jq -c '[.projects[] | select(.id == "unowned") | .lanes[] | select(.attentionState != "done-unchecked" and .attentionState != "done-verified") | .id]'; }
rm -rf "$OSRC_JOBS/un4" "$OSRC_HOME/proof/un102"
[ "$(fast)" = '["un103"]' ] && ok "the live page keeps a card whose only reason is your review" || no "review only, fast: $(fast)"
rm -f "$OSRC_HOME"/review/items/un10[13]-r.json; mkdir -p "$OSRC_JOBS/un4"; echo permission-blocked > "$OSRC_JOBS/un4/status"; echo '{}' > "$OSRC_JOBS/un4/meta.json"; touch -t 202001010000 "$OSRC_JOBS/un4"
[ "$(fast)" = '["un4"]' ] && ok "and one whose only reason is an old permission question" || no "old blocked, fast: $(fast)"
printf 'RESULT: %s passed, %s failed\n' "$pass" "$fail"; [ "$fail" = 0 ]
