#!/usr/bin/env bash
# test_hub_states.sh: every status word a board can write means the same thing to the export (hub-truth.sh dcat,
# lattn, dnow; attention.sh attn_hub) and to the page (hub-work.js stage). No network, no writes.
set -u
S="$(cd "$(dirname "$0")/.." && pwd)"
command -v node >/dev/null 2>&1 || { echo "SKIP: node not installed"; exit 0; }
. "$S/lib/hub-truth.sh"; . "$S/lib/attention.sh"
W='merged|Checked and merged|Landed|shipped|released|live|done|finished|complete|completed|canceled|cancelled|closed|failed'
W="$W|unverified|paused|in review|Round 6 in review|review|reviewed|approved|ready|ready to merge|ready for review|handed in"
W="$W|fixing|fixing review|reviewing|blocked|idle|queued|planned|todo|to do|waiting|parked|not started|on hold|building|running|working||Merged, main green"
out="$(jq -rn --arg w "$W" "$_OSRC_HUB_DERIVE_JQ $_OSRC_ATTN_JQ"' $w | split("|")[] | {status: .} | . as $l
  | (.attention = lattn([])) | [.status, ($l | dcat), .attention, attn_hub, ($l | dnow | tostring)] | @tsv' \
  | node "$S/tests/hub_states.js" "$S/lib/hub-assets/hub-work.js" 2>&1)"
t="$(jq -rn "$_OSRC_HUB_DERIVE_JQ"' [{status: "Queued"}, {status: "Parked"}] | dcount | dtext | "\(.status)|\(.summary)"')"
[ "$t" = "idle|2 lanes: 2 not started or parked" ] && out="$out
PASS: a project with only queued work is not building" || out="$out
FAIL: queued-only project reads: $t"
printf '%s\n' "$out"
p="$(grep -c '^PASS' <<<"$out")"; f="$(grep -vc '^PASS' <<<"$out")"
echo "RESULT: $p passed, $f failed"; [ "$f" = 0 ] && [ "$p" -ge 40 ]
