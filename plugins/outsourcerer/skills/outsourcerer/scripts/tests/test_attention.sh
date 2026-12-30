#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_attention.sh -- one attention state per lane (lib/attention.sh): needs-you, working, done-unchecked,
# done-verified, stuck. Each state is proved on both surfaces that show it:
#   hub     _osrc_hub_truth adds attentionState next to the finer attention; a real export carries it;
#   fleet   osrc_attn_fleet tags snapshot items from state, proof.json, rounds.json and review verdicts;
#           fleet ls prints an ATTENTION column, fleet ls --json and fleet show carry it.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-attention.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_HUB_NO_OPEN=1 OSRC_CATALOG_VALIDATE=0 GIT_CONFIG_NOSYSTEM=1
export OSRC_JOBS="$OSRC_HOME/jobs" OSRC_CLAUDE_SESSIONS_DIR="$HOME/.claude/sessions" OSRC_CLAUDE_PROJECTS_DIR="$HOME/.claude/projects"
mkdir -p "$OSRC_CLAUDE_SESSIONS_DIR" "$OSRC_CLAUDE_PROJECTS_DIR" "$OSRC_JOBS" "$OSRC_HOME/hub/projects"
lib() { ( unset CLAUDE_CODE_SESSION_ID OUTSOURCERER_DEPTH; OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1
  _reconcile_status() { cat "$OSRC_JOBS/$1/status" 2>/dev/null; }
  "$@" ); }
proof() { # <lane> <ok> <method> [stopped]
  mkdir -p "$OSRC_HOME/proof/$1"
  jq -cn --arg l "$1" --argjson ok "$2" --arg m "$3" '{lane:$l, head:"abc1234", ok:$ok, method:$m, stamp:"t"}' > "$OSRC_HOME/proof/$1/proof.json"
  [ -z "${4:-}" ] || echo '{"fails":3,"stopped":true}' > "$OSRC_HOME/proof/$1/rounds.json"
}

echo "=== hub: attentionState per lane ==="
in='{"lanes":[
 {"id":"a","state":"approval","session":"a","note":"Allow the build?"},{"id":"q","state":"question"},{"id":"l","state":"limit"},
 {"id":"v","status":"Building","reviewNeedsYou":{"item":"i1"}},
 {"id":"w","state":"working","status":"Building"},
 {"id":"s","status":"Building"},{"id":"p","status":"Building","proof":{"stopped":true}},{"id":"f","status":"Failed"},
 {"id":"r","status":"Review"},{"id":"rp","status":"Review","proof":{"ok":true,"method":"cmd"}},
 {"id":"d","status":"Done"},{"id":"dn","status":"Done","proof":{"ok":true,"method":"none"}},{"id":"dr","status":"Done","proof":{"ok":true,"method":"review"}},
 {"id":"df","status":"Done","proof":{"ok":false,"method":"cmd"}},
 {"id":"wt","status":"waiting"},{"id":"pk","status":"Parked"},{"id":"td","status":"todo"},{"id":"bl","status":"Blocked"},
 {"id":"m","status":"Merged"},{"id":"ap","status":"Approved"},{"id":"c","status":"Canceled"}],
 "alerts":[{"kind":"stalled","lane":"s","text":"x"}]}'
out="$(lib _osrc_hub_truth "$in" "$(date +%s)")"
want='{"a":"needs-you","q":"stuck","l":"stuck","v":"stuck","w":"working","s":"stuck","p":"stuck","f":"stuck",
 "r":"done-unchecked","rp":"done-verified","d":"done-unchecked","dn":"done-unchecked","dr":"done-unchecked","df":"done-unchecked",
 "wt":"waiting","pk":"waiting","td":"waiting","bl":"waiting",
 "m":"done-verified","ap":"done-verified","c":"done-unchecked"}'
got="$(jq -c '[.lanes[] | {(.id): .attentionState}] | add' <<<"$out" 2>/dev/null)"
jq -en --argjson w "$want" --argjson g "${got:-null}" '$w == $g' >/dev/null \
  && ok "hub: every lane gets one of the six states, by the documented rules" || no "hub states: $got"
jq -e '[.lanes[] | .attention] | all(type == "string")' >/dev/null <<<"$out" \
  && ok "hub: the finer attention reason stays next to it" || no "attention reason lost"
jq -e '[.lanes[].attentionState] | unique - ["needs-you","working","waiting","done-unchecked","done-verified","stuck"] == []' >/dev/null <<<"$out" \
  && ok "hub: no value outside the six" || no "hub: out-of-vocabulary state"

echo "=== hub: a real export ==="
mkdir -p "$OSRC_HOME/owners/s-at" "$OSRC_HOME/hub/seen/s-at"; touch "$OSRC_HOME/hub/seen/s-at/.beat"
for j in j1:running j2:done j3:done; do
  mkdir -p "$OSRC_JOBS/${j%%:*}"; : > "$OSRC_HOME/owners/s-at/${j%%:*}"
  echo "${j#*:}" > "$OSRC_JOBS/${j%%:*}/status"; echo '{"provider":"codex"}' > "$OSRC_JOBS/${j%%:*}/meta.json"
done
proof j3 true cmd
c="$(lib cmd_hub_export 2>/dev/null | jq -c '.projects[] | select(.id == "s-at")')"
jq -e '([.lanes[] | {(.id): .attentionState}] | add) == {"j1":"working","j2":"done-unchecked","j3":"done-verified"}' >/dev/null <<<"$c" \
  && ok "export: working, done-unchecked and done-verified (passing proof.json) come out of real job state" \
  || no "export: $(jq -c '[.lanes[]?|{id,attention,attentionState,proof}]' <<<"$c")"

echo "=== fleet: osrc_attn_fleet ==="
proof jp true cmd; proof jn true none; proof jx false cmd stopped
mkdir -p "$OSRC_HOME/review/items"
echo '{"lane":"jm","state":"verdict","stale":false,"verdict":"MERGE","verdict_ts":1}' > "$OSRC_HOME/review/items/jm-1.json"
snap='{"items":[
 {"owner":"managed","job_id":"jb","state":"blocked?","state_label":"Waiting on you"},
 {"owner":"managed","job_id":"jw","state":"working"},
 {"owner":"managed","job_id":"ju","state":"unresponsive?"},
 {"owner":"cc-peer","session_id":"ss","state":"stopped"},
 {"owner":"managed","job_id":"jd","state":"dead","state_evidence":"failed"},
 {"owner":"managed","job_id":"jc","state":"dead","state_evidence":"canceled"},
 {"owner":"managed","job_id":"jk","state":"unknown"},
 {"owner":"external","session_id":"ex","state":"unknown","state_evidence":"read-only observation"},
 {"owner":"managed","job_id":"jx","state":"completed"},
 {"owner":"managed","job_id":"jq","state":"completed"},
 {"owner":"cc-peer","session_id":"si","state":"idle"},
 {"owner":"managed","job_id":"jn","state":"completed"},
 {"owner":"managed","job_id":"jp","state":"completed"},
 {"owner":"managed","job_id":"jm","state":"completed"}]}'
f="$(lib osrc_attn_fleet "$snap")"
want='{"jb":"needs-you","jw":"working","ju":"stuck","ss":"stuck","jd":"stuck","jc":"done-unchecked","jk":"stuck","ex":"working","jx":"stuck",
 "jq":"done-unchecked","si":"done-unchecked","jn":"done-unchecked","jp":"done-verified","jm":"done-verified"}'
got="$(jq -c '[.items[] | {(.job_id // .session_id): .attention}] | add' <<<"$f" 2>/dev/null)"
jq -en --argjson w "$want" --argjson g "${got:-null}" '$w == $g' >/dev/null \
  && ok "fleet: state, proof.json, rounds.json and a MERGE verdict give the five states" || no "fleet states: $got"

echo "=== fleet ls ==="
listing="$(lib _fleet_ls_group "$f" managed Managed)"
grep -q 'ATTENTION$' <<<"$(head -2 <<<"$listing")" && ok "fleet ls: the table has an ATTENTION column" || no "header: $(head -2 <<<"$listing")"
grep -q '⚠needs-you' <<<"$listing" && grep -q '⚠stuck' <<<"$listing" && grep -q 'done-verified' <<<"$listing" \
  && grep -q 'done-unchecked' <<<"$listing" && grep -Eq ' working$' <<<"$listing" \
  && ok "fleet ls: all five states print, needs-you and stuck flagged" || no "listing: $listing"
[ "$(grep -c 'needs-you' <<<"$listing")" = 1 ] && ok "fleet ls: only the waiting row says needs-you" || no "needs-you rows: $listing"
plain="$(lib _fleet_ls_group '{"items":[{"owner":"cc-peer","task_summary":"x","state":"blocked?"}]}' cc-peer Peers)"
grep -q '⚠needs-you' <<<"$plain" && ok "fleet ls: a snapshot without attention still gets one from its state" || no "plain: $plain"
mkdir -p "$OSRC_JOBS/jp"; echo done > "$OSRC_JOBS/jp/status"; echo '{"id":"jp","provider":"codex","label":"proved"}' > "$OSRC_JOBS/jp/meta.json"
# The real fleet path, minus the machine-wide process scan (every process on this computer, minutes under load).
# and minus `claude agents` (the real account's agent list). Everything from the snapshot on is the real code.
fleet() { ( unset CLAUDE_CODE_SESSION_ID OUTSOURCERER_DEPTH; OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1
  _reconcile_status() { cat "$OSRC_JOBS/$1/status" 2>/dev/null; }
  _external_session_observations() { printf '%s' "$1"; }; _fleet_cc_cli_reconcile() { printf '%s' "$1"; }
  "$@" ); }
js="$(fleet cmd_fleet_ls --json 2>/dev/null)"
jq -e '.items[] | select(.job_id == "jp") | .attention == "done-verified"' >/dev/null <<<"$js" \
  && ok "fleet ls --json carries attention end to end" || no "fleet ls --json: $(jq -c '[.items[]?|{job_id,state,attention}]' <<<"$js" 2>/dev/null || printf '%s' "$js" | head -3)"
sh="$(fleet cmd_fleet_show jp 2>/dev/null)"
grep -q '^State: .* · attention: done-verified$' <<<"$sh" && ok "fleet show prints attention on the State line" || no "fleet show: $sh"

echo "=== no polling ==="
[ "$(grep -v '^ *#' "$HERE/../lib/attention.sh" | grep -Ec '\bsleep\b|\buntil\b|while true')" = 0 ] \
  && ok "lib/attention.sh has no loop that polls" || no "attention.sh polls"

echo "RESULTS: $pass pass $fail fail"
[ "$fail" -eq 0 ]
