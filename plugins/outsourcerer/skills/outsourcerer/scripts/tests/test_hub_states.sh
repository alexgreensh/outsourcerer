#!/usr/bin/env bash
# test_hub_states.sh: every status word a board can write means the same thing to the export (hub-truth.sh dcat,
# lattn, dnow; attention.sh attn_hub) and to the page (hub-work.js stage). No network, no writes.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
export HOME="$(mktemp -d "${TMPDIR%/}/osrc-states.XXXXXX")"; trap 'rm -rf "$HOME"' EXIT
S="$(cd "$(dirname "$0")/.." && pwd)"
command -v node >/dev/null 2>&1 || { echo "SKIP: node not installed"; exit 0; }
. "$S/lib/hub-truth.sh"; . "$S/lib/attention.sh"
W='merged|Checked and merged|Landed|shipped|released|live|done|finished|complete|completed|canceled|cancelled|closed|failed'
W="$W|unverified|paused|in review|Round 6 in review|review|reviewed|approved|ready|ready to merge|ready for review|handed in"
W="$W|fixing|fixing review|reviewing|blocked|idle|queued|planned|todo|to do|waiting|parked|not started|on hold|building|running|working||Merged, main green"
W="$W|done?|stopped|interrupted|error|timed out|timeout|wedged|killed|rejected|permission-blocked|can't check|Done!|Waiting on review|Blocked by CI|parked until Monday"
W="$W|Merged to main|Done (PR #82)|Shipped in 0.19|Blocked - needs Alex|Failed to start|Done — all green|  Done  |Live in 2 hours|Ready to start"
# A job's own state next to a word that says something else: the page follows the export.
W="$W|In review+failed|Building+failed|Blocked+done|Building+done|Queued+idle|Fixing review+done"
out="$(jq -rn --arg w "$W" "$_OSRC_HUB_DERIVE_JQ $_OSRC_ATTN_JQ"' $w | split("|")[] | split("+") | {status: .[0], state: (.[1] // "")} | . as $l
  | (.attention = lattn([])) | [.status, .state, ($l | dcat), .attention, attn_hub, ($l | dnow | tostring)] | @tsv' \
  | node "$S/tests/hub_states.js" "$S/lib/hub-assets/hub-work.js" 2>&1)"
t="$(jq -rn "$_OSRC_HUB_DERIVE_JQ"' [{status: "Queued"}, {status: "Parked"}] | dcount | dtext | "\(.status)|\(.summary)"')"
[ "$t" = "idle|2 lanes: 2 not started or parked" ] && out="$out
PASS: a project with only queued work is not building" || out="$out
FAIL: queued-only project reads: $t"
printf '%s\n' "$out"
p="$(grep -c '^PASS' <<<"$out")"; f="$(grep -vc '^PASS' <<<"$out")"
echo "RESULT: $p passed, $f failed"; [ "$f" = 0 ] && [ "$p" -ge 60 ]
