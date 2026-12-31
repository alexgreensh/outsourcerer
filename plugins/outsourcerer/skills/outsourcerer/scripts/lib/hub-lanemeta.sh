# shellcheck shell=bash
# lib/hub-lanemeta.sh: what a Mission Control track says beyond its raw state: who built it (lane,
# model), which PR carries it, and states the builders in lib/hub.sh must not round up to "Done".
# Sourced by outsourcerer.sh; function definitions only.
#
# Every track's hover reads "Lane: ...", the model, and its issues and PRs. Board tracks name them in
# the orchestrator's `hub report --board`; the tracks Outsourcerer derives on its own (jobs, sessions,
# cloud lanes) get the lane from their launch record (lib/hub.sh builders, via _osrc_hub_lane_label)
# and the PR from the GitHub cache the history pass already keeps (lib/hub-history.sh). This file
# never calls the network: a repo with no cache simply shows no PR yet.

# _osrc_lane_id <lane-json> -> sets _OSRC_LID. The builders write the id first, so it is read off the text
# with no fork; any other shape asks jq.
_osrc_lane_id() {
  local re='^\{"id":"([A-Za-z0-9._-]+)"'
  if [[ "$1" =~ $re ]]; then _OSRC_LID="${BASH_REMATCH[1]}"
  else _OSRC_LID="$(jq -r '.id // ""' <<<"$1" 2>/dev/null)"; fi
}

# _osrc_hub_lane_label <lane-code|provider> [vehicle] -> sets _OSRC_LL to a human lane name. No fork.
_osrc_hub_lane_label() {
  case "${1:-}" in
    remote) case "${2:-}" in
        '') _OSRC_LL="Cloud lane" ;;
        claude*) _OSRC_LL="Claude cloud" ;; codex*) _OSRC_LL="Codex cloud" ;; devin*) _OSRC_LL="Devin cloud" ;;
        *) _OSRC_LL="$2 cloud" ;;
      esac ;;
    dv|devin) _OSRC_LL="Devin" ;;
    cx|codex) _OSRC_LL="Codex" ;;
    cc|claude) _OSRC_LL="Claude Code" ;;
    gm|gemini|agy) _OSRC_LL="Gemini" ;;
    gi) _OSRC_LL="Gemini API" ;;
    ci) _OSRC_LL="Image" ;;
    or|openrouter|ccor|codexor) _OSRC_LL="OpenRouter" ;;
    droid) _OSRC_LL="Factory Droid" ;;
    cursor) _OSRC_LL="Cursor" ;;
    hermes) _OSRC_LL="Hermes" ;;
    warp) _OSRC_LL="Warp" ;;
    cline) _OSRC_LL="Cline" ;;
    pi) _OSRC_LL="Pi" ;;
    claudex) _OSRC_LL="Claudex" ;;
    tokenrouter) _OSRC_LL="TokenRouter" ;;
    grokbot) _OSRC_LL="Grok" ;;
    opencode) _OSRC_LL="OpenCode" ;;
    t3) _OSRC_LL="T3 Code" ;;
    local) _OSRC_LL="Local model" ;;
    *) _OSRC_LL="${1:-}" ;;
  esac
}

# _osrc_hub_pr_heads [repo-slug] [merged] -> {"<branch>": "#N", ...} from the cached `gh pr list` (hub/cache/gh-*.json),
# open PRs winning over closed ones, newest first. With a slug, only that repo's cache is read. With
# "merged", retain every merged head and destination for branches used more than once.
_osrc_hub_pr_heads() {
  local f fs=()
  for f in "$OSRC_HOME"/hub/cache/gh-*.json; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    [ -z "${1:-}" ] || [ "$f" = "$OSRC_HOME/hub/cache/gh-$(printf '%s' "$1" | tr '/' '_').json" ] || continue
    fs+=("$f")
  done
  [ "${#fs[@]}" -gt 0 ] || { printf '{}'; return 0; }
  jq -cs --arg m "${2:-}" '[.[] | (.prs // [])[]? | objects | select((.headRefName // "") != "" and .number != null)]
    | if $m == "merged" then reduce (.[] | select(.mergedAt and .headRefOid and .baseRefName)) as $p
        ({}; .[$p.headRefName] += [$p | {headRefOid,baseRefName}]) else
      sort_by((if (.closedAt // .mergedAt) then 0 else 1 end), .number)
    | map({key: .headRefName, value: ("#" + (.number | tostring))}) | from_entries end' "${fs[@]}" 2>/dev/null || printf '{}'
}

# Remote rows use the same full-head evidence as the lane poller. Jobs may have only a lane id.
_osrc_hub_landed() {
  local f
  if [ -n "${2:-}" ] && type _osrc_review_head_landed >/dev/null 2>&1; then
    _osrc_review_head_landed "$1" "$2"; return $?
  fi
  [ "$(jq -r '.landed // false' "$OSRC_HOME/remote/$1.json" 2>/dev/null)" = true ] && return 0
  for f in "$OSRC_HOME/review/items/$1"-*.json; do
    _osrc_review_current "$f" "$1" || continue
    [ -f "$f" ] && jq -e --arg l "$1" --arg h "${2:-}" '.lane == $l and .state == "closed" and .closed_reason == "merged" and ($h == "" or .head == $h)' "$f" >/dev/null 2>&1 && return 0
  done
  return 1
}

# _osrc_hub_lanes_prs <lanes-json> <repo-slug> -> the lanes, each with a branch and no prs given the
# PR whose head is that branch. An Approved lane reads Merged when a merged PR carried the approved head
# into the base its review named (a squash merge leaves no other trace here).
_osrc_hub_lanes_prs() {
  local h mg='{}' ok='{}'
  case "$1" in *'"branch"'*) ;; *) printf '%s' "$1"; return 0 ;; esac   # no branch anywhere: nothing to look up
  # No repo known: every repo's cache matched by branch name gave a lane on "main" another repo's PR.
  [ -n "${2:-}" ] || { printf '%s' "$1"; return 0; }
  h="$(_osrc_hub_pr_heads "$2")"
  [ "$h" = '{}' ] && { printf '%s' "$1"; return 0; }
  case "$1" in *'"Approved"'*)
    mg="$(_osrc_hub_pr_heads "$2" merged)"
    ok="$(_osrc_hub_review_items | jq -cs '[.[] | select(.state == "verdict" and .verdict == "MERGE" and (.stale | not))]
      | group_by(.lane) | map(max_by(.verdict_ts // 0) | {key: (.lane | tostring), value: {head, base: (.base // "main")}}) | from_entries' 2>/dev/null)"
    [ -n "$ok" ] || ok='{}' ;;
  esac
  printf '%s\n' "$1" "$h" "$mg" "$ok" | jq -cn 'input as $l | input as $h | input as $mg | input as $ok | $l | map(
    if ((.prs // "") == "") and ((.branch // "") != "") and $h[.branch] then . + {prs: $h[.branch]} else . end
    | $ok[.id // ""] as $a
    | if .status == "Approved" and $a and any($mg[.branch // ""][]?; .headRefOid == $a.head and .baseRefName == $a.base)
      then . + {status: "Merged", pct: 100} else . end)' 2>/dev/null || printf '%s' "$1"
}

# ---- states the builders must not round up -------------------------------------------------------
_osrc_hub_job_state() {
  local id="$1" jd="$OSRC_JOBS/$1" st rc
  st="$(_reconcile_status "$id" 2>/dev/null || cat "$jd/status" 2>/dev/null)"
  case "$st" in running|working|live|launching|stalled\?|exploring\?|no-progress-writes)
    # A supervisor may outlive the delegate whose exit it has already recorded. Exit 0 is not proof of
    # done until reconcile has seen the OSRC::DONE marker: unverified, the same as reconcile would say
    # without it, so a lane never reads Done and then flips back to Unverified.
    if [ -s "$jd/exit" ]; then
      rc="$(cat "$jd/exit" 2>/dev/null)"
      case "$rc" in 0) st='done?' ;; ''|*[!0-9]*) : ;; *) st=failed ;; esac
    fi ;;
  esac
  # No state was ever written, no process of its own is left and nothing moved for ten minutes: it is not working.
  case "$st" in ''|'?')
    if [ -n "$(find "$jd" -maxdepth 0 -type d -mmin +10 2>/dev/null)" ] && ! _osrc_job_pid_alive "$jd" "$(cat "$jd/pid" 2>/dev/null)" \
      && ! kill -0 "$(cat "$jd/supervisor_pid" 2>/dev/null || echo x)" 2>/dev/null; then st=interrupted; fi ;;
  esac
  # Still launching because every job slot is taken (lib/job_slots.sh): nothing is being built yet.
  [ "$st" != launching ] || ! _osrc_slots_queued "$id" || st=queued
  printf '%s' "$st"
}

# _osrc_hub_ad_failed <id> -> 0 when an auto-detached run recorded a non-zero exit (autodetach/<id>.rc):
# it failed, whatever a done verdict or the closed pane suggests. No fork.
_osrc_hub_ad_failed() {
  local rc="" f="$OSRC_HOME/autodetach/$1.rc"
  [ -s "$f" ] || return 1
  IFS= read -r rc 2>/dev/null < "$f"; rc="${rc//[!0-9]/}"
  [ -n "$rc" ] && [ "$rc" != 0 ]
}
# _osrc_hub_paused <id> <state> -> 0 when the disk policy paused this still-running lane (lib/disk_policy.sh).
_osrc_hub_paused() {
  [ "${2:-}" = gone ] && return 1; _osrc_job_ended "${2:-}" && return 1
  type _osrc_disk_target_paused >/dev/null 2>&1 && _osrc_disk_target_paused "$1" 2>/dev/null
}

# _osrc_hub_person_lanes -> the lanes whose review or proof stopped for a person, one id per line.
_osrc_hub_person_lanes() {
  _osrc_hub_review_items | jq -r 'select(.state == "needs-you") | .lane // empty' 2>/dev/null
  grep -l '"stopped": *true' "$OSRC_HOME"/proof/*/rounds.json 2>/dev/null | sed 's|/rounds.json$||; s|.*/||'
  return 0
}

# _osrc_hub_unowned_jobs <claimed-ids> -> the jobs no session claims that are worth a row, one id per line,
# then "+N" for the finished ones left out. Listed: every job that is not over; every one that waits on a
# person, however old; and from the last day the newest OSRC_HUB_UNOWNED_ENDED (20) that ended. A fleet leaves
# hundreds of finished jobs a day, and each row costs a dozen processes on every export.
_osrc_hub_unowned_jobs() {
  local nl='
' jd id st recent waits cap="${OSRC_HUB_UNOWNED_ENDED:-20}" keep="" over="" fin=0
  case "$cap" in ''|*[!0-9]*) cap=20 ;; esac
  recent="$(find "$OSRC_JOBS/" -mindepth 1 -maxdepth 1 -mmin -1440 2>/dev/null | sed 's|.*/||')"
  waits="$(_osrc_hub_person_lanes)"
  for jd in "$OSRC_JOBS"/*/; do
    [ -d "$jd" ] || continue
    id="${jd%/}"; id="${id##*/}"
    case "$nl$1$nl" in *"$nl$id$nl"*) continue ;; esac
    st=""; [ ! -f "$jd/status" ] || IFS= read -r st 2>/dev/null < "$jd/status" || :
    if ! _osrc_job_ended "$st"; then keep="$keep$id$nl"; continue; fi
    case "$st" in *blocked) keep="$keep$id$nl"; continue ;; esac
    case "$nl$waits$nl" in *"$nl$id$nl"*) keep="$keep$id$nl"; continue ;; esac
    case "$nl$recent$nl" in *"$nl$id$nl"*) ;; *) continue ;; esac
    over="$over$id$nl"; fin=$((fin + 1))
  done
  { printf '%s' "$keep"; [ "$cap" -eq 0 ] || printf '%s' "$over" | tail -n "$cap"; } | LC_ALL=C sort
  [ "$fin" -le "$cap" ] || printf '+%s\n' "$((fin - cap))"
}
