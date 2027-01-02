#!/usr/bin/env bash
# lib/attention.sh -- one attention state per lane, the same words everywhere:
#   needs-you       a readable approval with an action (fleet keeps its own blocked process signal)
#   stuck           it cannot move on its own: stalled after a nudge, stopped after its failed proof
#                   rounds, failed, or a lane of ours whose state nobody can read (a process
#                   `fleet` only observes from outside reads working: seen alive, nothing more known)
#   working         it is doing its job
#   waiting         nobody is on it yet and nothing is asked of you: queued, planned, parked, paused or
#                   blocked by other work (board tracks and hub lanes; a fleet process is never waiting)
#   done-unchecked  it finished (READY, done, idle at the prompt, ended) and nothing has proved it
#   done-verified   it finished and something did prove it: a passing proof.json that ran real checks
#                   (method not none or review), a MERGE review verdict, or a merge
# Derived only from data Outsourcerer already has (screen state, status files, proof.json, rounds.json,
# review verdicts, READY). No polling: it is computed when `fleet ls` or `hub export` already runs.
# The hub keeps its finer `attention` (references/hub.md, "Attention") as the reason; `attentionState`
# is the rollup. Sourced by outsourcerer.sh; defines functions only. Bash 3.2 safe.

# jq defs. attn_verified reads a lane's .status/.proof (hub) or .verdict/.proof (fleet, via osrc_attn_fleet).
_OSRC_ATTN_JQ='
def attn_proof_ok: (.proof | type) == "object" and .proof.ok == true and ((.proof.method // "") | IN("none", "review") | not);
def attn_verified: ((.status // "") | tostring | ascii_downcase | test("^\\s*(round [0-9]+ )?((checked and merged|merged|landed|shipped|released|live|approved)(?=\\s*$|[,.;:!]| [(\u2013\u2014-])|(checked and merged|merged|landed|shipped|released)(?= (to|in) | (#|v)[0-9]))")) or (.verdict // "") == "MERGE" or attn_proof_ok;
def attn_ask:
  if .attention == "approval" and (.ended != true) and ((.session // .action // "") != "")
     and ((.prompt // .note // "") | tostring | test("\\S") and
          (test("^(interactive session|auto-detached run|waiting($|;)|permission-blocked)"; "i") | not))
  then "owner" else "lead" end;
def attn_hub: (.attention // "working") as $a
  | if attn_ask == "owner" then "needs-you"
    elif ($a | IN("approval", "question", "limit", "review", "proof", "stalled", "failed")) then "stuck"
    elif $a == "waiting" then "waiting"
    elif ($a | IN("ready", "finished")) then (if attn_verified then "done-verified" else "done-unchecked" end)
    else "working" end;
def attn_fleet: (.state // "unknown") as $s | ((.state_evidence // "") | ascii_downcase) as $ev
  | if (.proof | type) == "object" and .proof.stopped == true then "stuck"
    elif ($s | IN("blocked?", "blocked")) then "needs-you"
    elif $s == "working" then "working"
    elif $s == "unknown" and .owner == "external" then "working"
    elif ($s | IN("unresponsive?", "stopped", "failed", "unknown")) then "stuck"
    elif $s == "dead" and ($ev | test("^(canceled|cancelled|interrupted)") | not) then "stuck"
    elif attn_verified then "done-verified"
    else "done-unchecked" end;'

# osrc_attn_proof_map -> {"<lane>":{ok,method,stopped}} from every $OSRC_HOME/proof/<lane>/ in one jq.
osrc_attn_proof_map() {
  local d="$OSRC_HOME/proof" f
  local -a fs=()
  for f in "$d"/*/proof.json "$d"/*/rounds.json; do [ -f "$f" ] && [ ! -L "$f" ] && fs+=("$f"); done
  [ "${#fs[@]}" -gt 0 ] || { printf '{}'; return 0; }
  jq -cn 'reduce inputs as $p ({}; (input_filename | split("/")) as $n | ($n[-2]) as $l
    | if $n[-1] == "rounds.json" then .[$l].stopped = ($p.stopped // false)
      else .[$l] += {ok: $p.ok, method: $p.method} end)' "${fs[@]}" 2>/dev/null || printf '{}'
}

# osrc_attn_fleet <snapshot-json> -> the snapshot with .attention on every item (job_id, then session_id,
# looks up proof and the latest review verdict). One jq for the snapshot.
osrc_attn_fleet() {
  local pm rm='{}'
  pm="$(osrc_attn_proof_map)"; [ -n "$pm" ] || pm='{}'
  type _osrc_hub_review_map >/dev/null 2>&1 && rm="$(_osrc_hub_review_map 2>/dev/null)"; [ -n "$rm" ] || rm='{}'
  printf '%s\n' "$1" "$pm" "$rm" | jq -cs "$_OSRC_ATTN_JQ"'
    .[1] as $pm | .[2] as $rm | .[0] | .items |= map((.job_id // .session_id // "") as $k
      | (if $k != "" and $pm[$k] then {proof: $pm[$k]} else {} end) as $p
      | (if $k != "" and $rm[$k] then {verdict: $rm[$k]} else {} end) as $v
      | . + {attention: (. + $p + $v | attn_fleet)})' 2>/dev/null || printf '%s' "$1"
}

# _fleet_ls_group <snapshot-json> <owner> <heading>: one fleet table. The ATTENTION column is the item's
# .attention (osrc_attn_fleet), derived from its state when the snapshot came without one.
_fleet_ls_group() {
  local snapshot="$1" owner="$2" heading="$3" name kind model state age cwd attn now started self_tag count
  count="$(printf '%s' "$snapshot" | jq -r --arg owner "$owner" '[.items[] | select(.owner==$owner)] | length')"
  [ "$count" -gt 0 ] || return 0
  printf '%s (%s)\n' "$heading" "$count"
  printf '%-24s %-11s %-15s %-16s %-8s %-34s %s\n' NAME KIND MODEL/LANE STATE AGE CWD ATTENTION
  now="$(date +%s)"
  while IFS=$'\t' read -r name kind model state age started cwd attn self_tag; do
    [ -n "$name" ] || name="(unnamed)"
    [ "$self_tag" = 0 ] || name="$name [$([ "$self_tag" = 1 ] && printf self || printf 'self?')]"
    if [ -z "$age" ] || [ "$age" = 0 ]; then
      case "$started" in ''|0|*[!0-9]*) age=0 ;; *)
        if [ "$started" -gt 100000000000 ]; then started=$((started / 1000)); fi
        age=$((now - started)); [ "$age" -ge 0 ] || age=0 ;;
      esac
    fi
    age="$(_fleet_human_age "$age")"
    case "$attn" in needs-you|stuck) attn="⚠$attn" ;; esac
    printf '%-24.24s %-11.11s %-15s %-16.16s %-8.8s %-34.34s %s\n' "$name" "$kind" "$model" "$state" "$age" "$cwd" "$attn"
  done < <(printf '%s' "$snapshot" | jq -r --arg owner "$owner" "$_OSRC_ATTN_JQ$_OSRC_MODEL_LABEL_JQ"' .items[] | select(.owner==$owner) |
    [(.display_name // .task_summary // .job_id // .session_id // "(unnamed)"),(.kind // .harness // "-"),
     model_label,
     (.state_label // .state // "unknown"),(.status_age // 0),(.started_at // 0),(.cwd // "-"),
     ((.attention // attn_fleet)
      + (if .model_check=="mismatch" or .model_check=="mixed" then "  WARNING MODEL DRIFT: \(.model_target) -> \(.observed_model)" else "" end)
      + (if .main then "  \(.main.name) · \(.main.state) · \(.main.opener) · \(.main.opened_at) · \(.main.purpose)" else "" end)),(.self // 0)]
    | map(tostring | gsub("[[:cntrl:]]"; " ")) | @tsv')
  printf '\n'
}
