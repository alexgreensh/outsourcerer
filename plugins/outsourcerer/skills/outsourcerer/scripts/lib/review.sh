#!/usr/bin/env bash
# lib/review.sh -- the single-reviewer queue. Sourced by outsourcerer.sh; functions only.
#
#   review queue add <lane-or-branch> [--brief FILE] [--repo R] | queue ls
#   review reviewer [<tmux-session> [--replace]]    set / show THE reviewer
#   review next [--force] [--final]  send the oldest queued item (one in flight, ever)
#   review show <item> | ack <item> | requeue <item> | drop <item> | sendback <item> | rotate | events
#
# Item = $OSRC_HOME/review/items/<lane>-<sha7>.json, deduped by registration, lane and full head.
# Verdict contract (item fields): sha_at_ready (the head we queued), sha_reviewed (the head the
# reviewer was briefed on and judged), verdict (MERGE|CHANGES|BLOCK), findings (path of the verdict
# file, body below its first line). A push after READY supersedes a queued review of the old sha and
# marks an in-flight or finished one `stale`, so an old MERGE can never be mistaken for the new head.
# Nothing here merges anything. Merging stays with the orchestrator; this only surfaces it.
#
# Send-back channel for lanes that cannot receive `session send` (cloud sessions): CHANGES/BLOCK
# verdicts print a NEXT of `review sendback <item>`, which writes review/REVIEW-<lane>-<sha7>.md and prints a
# ready-to-relay message for the orchestrator to deliver however that lane takes input. Chosen over
# pushing a review/<lane> ref because a push is outward-facing and needs write access to a branch a
# cloud lane may own or protect; the orchestrator is already the relay, and a local file cannot fail
# on credentials at 03:00.

declare -F _osrc_lock >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/remote.sh"   # its lock and clock, for a caller that loads this file alone
_osrc_rv_dir() { printf '%s/review' "$OSRC_HOME"; }
_osrc_rv_item() { printf '%s/review/items/%s.json' "$OSRC_HOME" "$1"; }

_osrc_review_reviewer() { local f="$OSRC_HOME/review/reviewer.json"; [ -f "$f" ] && jq -r '.session // ""' "$f" 2>/dev/null; }

# ---- reading the reviewer's screen ------------------------------------------------------------
# Prefers L3's osrc_screen_state when present. Until then a conservative wrapper: only a clearly
# empty composer with no spinner in the last lines counts as idle. Unknown never sends.
_osrc_review_screen() { # <session> -> idle|working|approval|unknown (first word only)
  local s="$1" st st_out text tail_text
  if type osrc_screen_state >/dev/null 2>&1; then
    st_out="$(osrc_screen_state "$s" 2>/dev/null)"; st="$(printf '%s\n' "$st_out" | head -1)"
    case "$st" in
      idle) printf idle ;;
      # `composer` = ready with no turn yet (a fresh reviewer: fine) OR holding unsent text (typing the
      # request would submit that text with it). Only the evidence tells them apart.
      composer) case "$(printf '%s\n' "$st_out" | sed -n 2p)" in *"no turn yet"*) printf idle ;; *) printf unknown ;; esac ;;
      working) printf working ;;
      approval|question|menu-unsent) printf approval ;;
      *) printf unknown ;;
    esac
    return 0
  fi
  text="$(tmux capture-pane -p -t "$s" 2>/dev/null)" || { printf unknown; return 0; }
  tail_text="$(printf '%s\n' "$text" | grep -v '^[[:space:]]*$' | tail -n 14)"
  [ -n "$tail_text" ] || { printf unknown; return 0; }
  if printf '%s\n' "$tail_text" | grep -qE '\[y/N\]|\(y/n\)|Do you want to (proceed|continue|make)|❯[[:space:]]*[0-9]+\.[[:space:]]*Yes|Press enter to confirm'; then printf approval; return 0; fi
  if printf '%s\n' "$tail_text" | grep -qE 'esc to interrupt|^[[:space:]]*[✻✽✶✳✢·*⏺] [A-Za-zé]+… \(|[0-9]+[smh] · [↓↑]|⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏'; then printf working; return 0; fi
  if printf '%s\n' "$tail_text" | grep -qE '^[[:space:]]*❯[[:space:]]*$'; then printf idle; return 0; fi
  printf unknown
}

_osrc_review_ctx_pct() { # <session> -> context-bar percent from the Claude Code footer, or empty
  tmux capture-pane -p -t "$1" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 6 \
    | grep -oE '[█▓▒░]{5,} *[0-9]{1,3}%' | tail -1 | grep -oE '[0-9]{1,3}%' | tr -d '%'
}

# ---- sending -----------------------------------------------------------------------------------
# Managed sessions (started with `session start`) go through the vetted send path. Anything else is a
# plain tmux pane: type literally, Enter, then prove the text left the composer (one Enter retry).
_osrc_review_send() { # <session> <one-line message>
  local s="$1" m="$2" probe tail_text i rc
  if type _managed_endpoint_live >/dev/null 2>&1 && _managed_endpoint_live "$s" "$s" 2>/dev/null; then
    _managed_session_send "$s" "$m"; rc=$?
    # rc 2 = the text left the composer (submitted) but delivery to the model is not independently
    # receipted. Treated as sent; if it never landed, the reviewer reads idle and, after the send grace,
    # osrc_review_events raises "idle without a verdict".
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; return
  fi
  tmux has-session -t "=$s" 2>/dev/null || return 1
  probe="$(printf '%s' "$m" | cut -c1-24)"
  _osrc_keys_ok "$s" || return 1   # an open prompt would take the keys
  tmux send-keys -t "$s" -l -- "$m" || return 1
  sleep "${OSRC_REVIEW_SEND_PAUSE:-0.3}"
  for i in 1 2; do
    _osrc_keys_enter_ok "$s" || return 1   # a menu opened: Enter would answer it
    tmux send-keys -t "$s" Enter || return 1
    sleep "${OSRC_REVIEW_SEND_PAUSE:-0.3}"
    tail_text="$(tmux capture-pane -p -t "$s" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 8)"
    # still sitting typed in the composer line? then Enter was eaten; try once more
    printf '%s\n' "$tail_text" | grep -qF "❯ $probe" || return 0
  done
  return 1
}

# ---- items -------------------------------------------------------------------------------------
_osrc_review_registration() {
  local lf="$OSRC_HOME/remote/$1.json"
  [ -f "$lf" ] || return 0
  jq -er 'objects | .registration // ""' "$lf" 2>/dev/null
}

_osrc_review_current() { # item [lane [full head]]
  local lane="${2:-}" reg
  [ -s "$1" ] || return 1
  [ -n "$lane" ] || lane="$(jq -er '.lane' "$1" 2>/dev/null)" || return 1
  reg="$(_osrc_review_registration "$lane")" || return 1
  jq -e --arg lane "$lane" --arg reg "$reg" --arg h "${3:-}" '
    .lane==$lane and (.registration // "")==$reg and ($h=="" or .head==$h)
  ' "$1" >/dev/null 2>&1
}

# Queue and Mission Control share one filtered snapshot. Skip unreadable items
# individually and fail closed if the corresponding lane cannot be decoded.
_osrc_review_items() { # [json] otherwise print paths
  local mode="${1:-paths}" p output
  set -- "$OSRC_HOME"/review/items/*.json
  [ -e "${1:-}" ] || return 0
  set -- "$OSRC_HOME"/remote/*.json "$@"
  [ -f "$1" ] || shift
  for p in "$@"; do [ -s "$p" ] || { mode="$mode-each"; break; }; done   # jq reads an empty record as no record
  # Read the registrations first. Fall back to individual reads on a torn
  # record so one damaged file cannot hide another lane's queue.
  if [ "$mode" = "${mode%-each}" ] && output="$(jq -nrc --arg mode "$mode" '
    foreach inputs as $r ({};
      (input_filename | gsub("\\\\"; "/")) as $path |
      if ($path | split("/")[-2])=="items" then
        .emit = (if ($r.registration // "") == (.regs[$r.lane] // "")
                 then (if $mode=="json" then $r else $path end) else null end)
      else .emit=null | .regs[$path | split("/")[-1] | rtrimstr(".json")] = ($r.registration // "") end;
      .emit // empty)' "$@" 2>/dev/null)"; then
    [ -z "$output" ] || printf '%s\n' "$output"
  else
    for p in "$OSRC_HOME"/review/items/*.json; do
      _osrc_review_current "$p" || continue
      if [ "${mode%-each}" = json ]; then jq -c objects "$p"; else printf '%s\n' "$p"; fi
    done
  fi
  return 0
}

# A reviewer of a removed lane may still finish after the same head is queued again.
_osrc_review_verdict_path() {
  local reg
  reg="$(jq -r '.registration // ""' "$(_osrc_rv_item "$1")")" || return 1
  case "$reg" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  printf '%s/review/%s%s.VERDICT' "$OSRC_HOME" "$1" "${reg:+.$reg}"
}

# _osrc_review_enqueue <lane> <head> [brief] [source]: atomic create-or-skip. 0 created, 1 existed.
_osrc_review_enqueue() {
  local lk="$OSRC_HOME/review/.next.lock" rc=0
  mkdir -p "$OSRC_HOME/review/items" || return 1
  _osrc_lock "$lk" || return 1
  _osrc_review_publish "$@" || rc=$?
  _osrc_unlock "$lk" || return 1
  return "$rc"
}

_osrc_review_publish() {
  local lane="$1" head="$2" brief="${3:-}" src="${4:-manual}" sha7 id f lf branch url transport base now rer=false
  local reg tmp again='{}'
  sha7="${head:0:7}"; id="$lane-$sha7"; f="$(_osrc_rv_item "$id")"
  reg="$(_osrc_review_registration "$lane")" || return 1
  # A crash could leave the previous writer's empty reservation. Never reset a
  # real item (including an intentional drop) for this registration and head.
  if _osrc_review_current "$f" "$lane" "$head" && jq -e '.state | strings | . != "" and . != "superseded"' "$f" >/dev/null; then
    # Only the lane poll clears the stale mark, after the returning head passed. Asking by hand never revives a verdict.
    [ "$src" != auto ] || _osrc_review_settled "$lane" "$head" || _osrc_jq_set "$f" '.stale=false | .stale_by=""'
    return 1
  fi
  # A replaced review keeps what it still owed: a full round, who asked for it, and the brief they gave.
  ! _osrc_review_current "$f" "$lane" "$head" || again="$(jq -c --arg new "$([ "$src" = auto ] || printf '%s' "$brief")" 'select(.state=="superseded") | {source}
    + (if .source=="manual" and (.brief // "")!="" and $new=="" then {brief} else {} end) + (if .needs_final==true then {needs_final:true} else {} end)' "$f")"
  [ -n "$again" ] || again='{}'
  _osrc_review_item_exists_for_lane "$lane" && rer=true   # before we create our own file
  lf="$(_osrc_lane_json "$lane")"; now="$(_osrc_now)"
  if [ -f "$lf" ]; then
    branch="$(jq -r '.poll_branch // .branch' "$lf")"; url="$(jq -r .url "$lf")"; transport="$(jq -r .transport "$lf")"; base="$(jq -r '.base // "main"' "$lf")"
    [ -n "$brief" ] || brief="$(jq -r '.brief // ""' "$lf")"
  else
    branch="${_OSRC_RV_BRANCH:-$lane}"; url="${_OSRC_RV_URL:-}"; transport="${_OSRC_RV_TRANSPORT:-git}"; base="${_OSRC_RV_BASE:-main}"
  fi
  tmp="$(mktemp "$f.new.XXXXXX")" || return 1
  jq -n --arg reg "$reg" --arg id "$id" --arg lane "$lane" --arg head "$head" --arg branch "$branch" --arg url "$url" --arg tr "$transport" \
    --arg families "$(_swarm_enqueue_fields "$lane" "$head" "$branch" 2>/dev/null)" \
    --argjson again "$again" --arg base "$base" --arg brief "$brief" --arg src "$src" --argjson now "$now" --argjson rer "$rer" \
    --arg proof "$(type osrc_proof_stamp_for >/dev/null 2>&1 && osrc_proof_stamp_for "$lane" "$head")" \
    --argjson hon "$(_osrc_review_honesty "$lane" "$head")" '
    {id:$id, lane:$lane, proof:$proof, honesty:$hon, branch:$branch, url:$url, transport:$tr, base:$base, brief:$brief, source:$src,
     sha_at_ready:$head, sha_reviewed:"", head:$head, state:"queued", enq_ts:$now, sent_ts:0, rereview:$rer,
     verdict:"", verdict_ts:0, findings:"", stale:false, stale_by:"", acked:false, invalid_first_line:""}
     + (try ($families|fromjson) catch {review_family:"unknown"})
     + $again + (if $reg=="" then {} else {registration:$reg} end)' > "$tmp" \
    && _osrc_review_current "$tmp" "$lane" "$head" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  return 0
}

# Honesty findings from the lane's proof.json for exactly this head ([] otherwise): lib/honesty_life.sh.
_osrc_review_honesty() { # <lane> <head>
  local f="$OSRC_HOME/proof/$1/proof.json"
  if type _osrc_honesty_findings >/dev/null 2>&1 && [ -f "$f" ] && [ "$(jq -r '.head // ""' "$f" 2>/dev/null)" = "$2" ]; then
    _osrc_honesty_findings "$f"
  else printf '[]'; fi
}

_osrc_review_item_exists_for_lane() { # any earlier item (any state) for this lane? exact lane match, not a name prefix
  local p
  for p in $(_osrc_review_items); do [ "$(jq -r .lane "$p")" = "$1" ] && return 0; done
  return 1
}

_osrc_review_item_state() { # <lane> <head> -> state of that exact head's item; empty for none, or one a push replaced
  local p="$(_osrc_rv_item "$1-${2:0:7}")"
  _osrc_review_current "$p" "$1" "$2" && jq -r '.state // empty | select(. != "superseded")' "$p"
  return 0
}

_osrc_review_requeue_cmd() { # <lane> <head> -> the command that gets this head reviewed
  local p="$(_osrc_rv_item "$1-${2:0:7}")"
  if _osrc_review_current "$p" "$1" "$2"; then printf '%s review requeue %s-%s' "$(_osrc_self)" "$1" "${2:0:7}"
  else printf '%s review queue add %s' "$(_osrc_self)" "$1"; fi
}

_osrc_review_item_known() { _osrc_review_current "$(_osrc_rv_item "$1-${2:0:7}")" "$1" "$2"; } # <lane> <head>: any item, even a replaced one

_osrc_review_settled() { # <lane> <head>: rc 0 when this head has a review item that counts
  local p="$(_osrc_rv_item "$1-${2:0:7}")"
  [ -n "$(_osrc_review_item_state "$1" "$2")" ] && jq -e '.stale!=true' "$p" >/dev/null
}

# Called by the lane poll when a lane's head moves.
_osrc_review_supersede() { # <lane> <new-head>
  local lane="$1" new="$2" p st h
  for p in $(_osrc_review_items); do
    [ "$(jq -r .lane "$p")" = "$lane" ] || continue
    h="$(jq -r .head "$p")"; st="$(jq -r .state "$p")"
    [ "$h" != "$new" ] || continue   # back on a commit it had left: _osrc_lane_review_pass brings its review back
    case "$st" in
      queued) _osrc_jq_set "$p" --arg by "$new" '.state="superseded" | .stale=true | .stale_by=$by' ;;
      inflight|verdict) _osrc_jq_set "$p" --arg by "$new" '.stale=true | .stale_by=$by' ;;
      needs-you) _osrc_jq_set "$p" --arg by "$new" '.state="superseded" | .stale=true | .stale_by=$by' ;;   # the new head gets its own review
    esac
  done
}

_osrc_review_lane_removed() { # <lane>: delete that lane's items and files; a lane re-added under the same id starts clean
  local p id vf
  for p in "$OSRC_HOME/review/items/$1"-*.json; do
    [ -f "$p" ] || continue
    [ "$(jq -r .lane "$p")" = "$1" ] || continue
    id="${p##*/}"; id="${id%.json}"
    vf="$(_osrc_review_verdict_path "$id")" || continue
    rm -f "$p" "$OSRC_HOME/review/$id.md" "$vf" "$OSRC_HOME/review/REVIEW-$id.md"
  done
}

# ---- merged-head sweep -------------------------------------------------------------------------
# A queued item whose head is already contained in its base landed without a verdict (merged by
# hand, or reviewed somewhere the queue never saw); left queued it alerts "READY, no review
# started" forever. Close it as merged. Local git only, queued items only, no fetch: a head that
# cannot be proven merged stays queued.
_osrc_review_item_merged() { # <item-or-lane-json> <head> -> 0 when the destination base contains head
  local p="$1" head="$2" base lane lf repo url ref
  base="$(jq -r '.base // "main"' "$p")"
  case "$head" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
  git check-ref-format "refs/heads/$base" >/dev/null || return 1
  lane="$(jq -r '.lane // .id // ""' "$p")"; lf="$(_osrc_lane_json "$lane")"
  if [ -f "$lf" ]; then
    url="$(_osrc_lane_fetch_url "$lf")" || return 1
    repo="$(jq -r '.repo // ""' "$lf")"
  else
    url="$(jq -r '.url // ""' "$p")"; repo=""
  fi
  case "$url" in
    /*|file:///*) repo="${url#file://}"; ref="refs/heads/$base" ;;
    *)
      [ -d "$repo" ] && [ "$(git -C "$repo" remote get-url origin 2>/dev/null)" = "$url" ] || return 1
      ref="refs/remotes/origin/$base" ;;
  esac
  git -C "$repo" merge-base --is-ancestor "$head" "$ref" 2>/dev/null
}

_osrc_review_sweep_merged() { # [owner-slug]: close waiting items whose head already landed in base
  # Events and hub exports call this often; an unmerged item is re-proved at most every
  # OSRC_REVIEW_MERGED_SECS (5 min, far under the 15 min alert threshold) via .merged_checked_ts.
  local p slug="${1:-}" lane now last gap head reg update lk="$OSRC_HOME/review/.next.lock"
  now="$(_osrc_now)"; gap="${OSRC_REVIEW_MERGED_SECS:-300}"
  for p in "$OSRC_HOME"/review/items/*.json; do
    [ -f "$p" ] || continue
    case "$(jq -r '.state // ""' "$p" 2>/dev/null)" in queued|needs-you) ;; *) continue ;; esac
    if [ -n "$slug" ]; then
      lane="$(jq -r '.lane // ""' "$p" 2>/dev/null)"
      [ -e "$OSRC_HOME/owners/$slug/$lane" ] || continue
    fi
    last="$(jq -r '.merged_checked_ts // 0' "$p" 2>/dev/null)"
    [ "$last" -gt 0 ] 2>/dev/null && [ $(( now - last )) -lt "$gap" ] && continue
    head="$(jq -er .head "$p")" || continue
    reg="$(jq -er '.registration // ""' "$p")" || continue
    _osrc_review_current "$p" || continue
    if _osrc_review_item_merged "$p" "$head"; then
      update='.state="closed" | .closed_reason="merged" | .closed_ts=$now'
    else
      update='.merged_checked_ts=$now'
    fi
    _osrc_lock "$lk" || continue
    if _osrc_review_current "$p" && jq -e --arg head "$head" --arg reg "$reg" '
      (.registration // "")==$reg and (.state=="queued" or .state=="needs-you") and .head==$head' "$p" >/dev/null; then
      _osrc_jq_set "$p" --argjson now "$now" "$update"
    fi
    _osrc_unlock "$lk"
  done
  return 0
}

_osrc_review_item_closed_merged() { # <lane> <head> -> rc0 when that head's item closed as merged
  local p="$(_osrc_rv_item "$1-${2:0:7}")"
  _osrc_review_current "$p" "$1" "$2" \
    && [ "$(jq -r '.state // ""' "$p" 2>/dev/null)" = closed ] \
    && [ "$(jq -r '.closed_reason // ""' "$p" 2>/dev/null)" = merged ]
}

# Did this exact head land? An approval alone is not a merge: the branch may have been deleted without one.
# Local evidence only: the lane's own record, its review item, the base branch, or a merged PR of an approved head
# (a squash merge leaves no other trace).
_osrc_review_head_landed() { # <lane> <head>
  local f slug; f="$(_osrc_lane_json "$1")"
  [ -n "$2" ] && [ "$(jq -r .head "$f" 2>/dev/null)" = "$2" ] || return 1
  [ "$(jq -r '.landed // false' "$f" 2>/dev/null)" = true ] && return 0
  _osrc_review_item_closed_merged "$1" "$2" && return 0
  if jq -e '.branch_deleted == true' "$f" >/dev/null && _osrc_review_item_merged "$f" "$2"; then return 0; fi
  [ "$(_osrc_review_verdict_for "$1" "$2")" = MERGE ] && type _osrc_hub_pr_heads >/dev/null 2>&1 || return 1
  slug="$(_osrc_hub_gh_slug "$(_osrc_lane_fetch_url "$f")" remote)"; [ -n "$slug" ] || return 1
  _osrc_hub_pr_heads "$slug" merged | jq -e --arg head "$2" --slurpfile lane "$f" '
    $lane[0] as $l | any(.[$l.poll_branch // $l.branch][]?;
      .headRefOid == $head and .baseRefName == ($l.base // "main"))' >/dev/null 2>&1
}

_osrc_review_verdict_for() { # <lane> <head> -> verdict of a VALID (non-stale) review of exactly this head
  local p="$(_osrc_rv_item "$1-${2:0:7}")"
  _osrc_review_current "$p" "$1" "$2" || return 0
  if [ "$(jq -r '.verdict // ""' "$p")" = MERGE ]; then
    [ "$(jq -r '.review_scope // ""' "$p")" = full ] && [ "$(jq -r '.review_scope_head // ""' "$p")" = "$2" ] || return 0
  fi
  [ "$(jq -r .state "$p")" = verdict ] && [ "$(jq -r .stale "$p")" = false ] && [ "$(jq -r .head "$p")" = "$2" ] && jq -r .verdict "$p"
  return 0
}

_osrc_review_last_verdict_ts() { # <lane>
  local p best=0 t
  for p in $(_osrc_review_items); do
    [ "$(jq -r .lane "$p")" = "$1" ] || continue
    t="$(jq -r '.verdict_ts // 0' "$p")"; [ "$t" -gt "$best" ] && best="$t"
  done
  printf '%s' "$best"
}

_osrc_review_resolve() { # <id-or-unique-prefix> -> item id
  local want="$1" p n=0 hit=""
  _osrc_review_current "$(_osrc_rv_item "$want")" && { printf '%s' "$want"; return 0; }
  for p in $(_osrc_review_items); do
    case "$(basename "$p" .json)" in "$want"*) n=$((n+1)); hit="$(basename "$p" .json)" ;; esac
  done
  # a bare lane id means its newest item
  if [ "$n" -ge 1 ]; then
    if [ "$n" -gt 1 ]; then
      hit=""
      for p in "$OSRC_HOME"/review/items/"$want"-*.json; do
        _osrc_review_current "$p" "$want" || continue
        if [ -z "$hit" ] || [ "$p" -nt "$(_osrc_rv_item "$hit")" ]; then hit="${p##*/}"; hit="${hit%.json}"; fi
      done
      [ -n "$hit" ] || return 1
    fi
    printf '%s' "$hit"; return 0
  fi
  return 1
}

# ---- verdict ingestion ----------------------------------------------------------------------
# The stated-verdict parser lives in lib/review_sev.sh; load it when review.sh is sourced on its own.
type _osrc_sev_verdict >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/review_sev.sh" 2>/dev/null || true
# The first line of the registration's verdict file is the stated verdict (lib/review_sev.sh):
# "VERDICT: MERGE" | "VERDICT: CHANGES must-fix=<n> nit=<n> pre-existing=<n>" | "VERDICT: BLOCK".
# Routing reads only that line. A malformed first line goes back to the REVIEWER once (the file is
# moved to <item>.VERDICT.bad1 and .bad_verdicts=1); a second one parks the item in state needs-you.
_osrc_review_ingest() {
  local lk="$OSRC_HOME/review/.next.lock" rc=0
  [ -d "$OSRC_HOME/review/items" ] || return 0
  _osrc_lock "$lk" || return 1
  _osrc_review_ingest_locked || rc=$?
  _osrc_unlock "$lk" || return 1
  return "$rc"
}

_osrc_review_ingest_locked() {
  local p id vf first raw v now settle age lane sv mf nit pre bad why
  now="$(_osrc_now)"; settle="${OSRC_VERDICT_SETTLE_SECS:-30}"
  for p in $(_osrc_review_items); do
    case "$(jq -r .state "$p")" in
      inflight) ;;
      verdict)
        if [ "$(jq -r '.verdict // ""' "$p")" = MERGE ] && { [ "$(jq -r '.review_scope // ""' "$p")" != full ] || [ "$(jq -r '.review_scope_head // ""' "$p")" != "$(jq -r .head "$p")" ]; }; then
          [ "$(jq -r '.stale // false' "$p")" != true ] || continue
          lane="$(jq -r .lane "$p")"
          [ -f "$(_osrc_lane_json "$lane")" ] || continue
          _osrc_jq_set "$p" '.state="queued" | .needs_final=true | .verdict="" | .sent_ts=0 | .acked=false'
        fi
        continue ;;
      *) continue ;;
    esac
    id="$(jq -r .id "$p")"; vf="$(_osrc_review_verdict_path "$id")" || continue
    [ -s "$vf" ] || continue
    why="the first line is not a stated VERDICT line"
    if sv="$(_osrc_sev_verdict "$vf")"; then
        read -r first mf nit pre raw <<<"$sv"
        why="$(_osrc_sev_contradiction "$vf" "$first" "$mf" "$raw")"
    fi
    if [ -z "$why" ]; then
        if [ "$first" = MERGE ] && { [ "$(jq -r '.review_scope // ""' "$p")" != full ] || [ "$(jq -r '.review_scope_head // ""' "$p")" != "$(jq -r .head "$p")" ]; }; then
          # Incremental success schedules a full round on this same head; it cannot finish a lane.
          # A head the branch has left gets none: it is queued again if the branch returns and passes.
          _osrc_jq_set "$p" '.state=(if .stale==true then "superseded" else "queued" end) | .needs_final=true | .verdict="" | .sent_ts=0 | .acked=false'
          continue
        fi
        _osrc_jq_set "$p" --arg v "$first" --arg raw "$raw" --argjson now "$now" --arg vf "$vf" \
          --argjson mf "$mf" --argjson nit "$nit" --argjson pre "$pre" \
          '.state="verdict" | .verdict=$v | .verdict_raw=$raw | .verdict_ts=$now | .sha_reviewed=.head | .findings=$vf | .invalid_first_line=""
           | .counts={must_fix:$mf, nit:$nit, pre_existing:$pre}
           | .notes=(if ($v == "MERGE" and ($nit + $pre) > 0) or $pre > 0 then $vf else "" end)'
        if [ "$raw" = CHANGES ] && type _rules >/dev/null 2>&1; then
          { _osrc_sev_findings "$vf" must-fix; _osrc_sev_findings "$vf" nit; } |
            _rules review "$p" || echo "Review saved, but rule learning failed." >&2
        fi
        [ "$pre" -eq 0 ] || _osrc_review_note_pre "$(jq -r .lane "$p")" "$id" "$vf" "$pre"
    else
        age=$(( $(date +%s) - $(stat -c %Y "$vf" 2>/dev/null || stat -f%m "$vf" 2>/dev/null || date +%s) ))   # real file mtime vs real clock
        [ "$age" -ge "$settle" ] || continue
        bad="$(jq -r '.bad_verdicts // 0' "$p")"
        mv -f "$vf" "$vf.bad$((bad + 1))" 2>/dev/null || continue   # the reviewer rewrites it; never re-read the bad one
        if [ "$bad" -ge 1 ]; then
          _osrc_jq_set "$p" --arg l "$(head -1 "$vf.bad$((bad + 1))" | cut -c1-60)" --arg w "$why" '.state="needs-you" | .bad_verdicts=2 | .invalid_first_line=$l | .invalid_why=$w'
        else
          _osrc_jq_set "$p" --arg l "$(head -1 "$vf.bad1" | cut -c1-60)" --arg w "$why" '.bad_verdicts=1 | .invalid_first_line=$l | .invalid_why=$w'
        fi
    fi
  done
}

# Pre-existing findings (problems the change did not introduce) are kept as notes on any verdict, MERGE or
# CHANGES: the item's .notes plus one section per item in review/notes/<lane>.md. Never a sendback.
_osrc_review_note_pre() { # <lane> <item-id> <verdict-file> <count>
  local d="$OSRC_HOME/review/notes" t
  _osrc_id_ok "$1" 2>/dev/null || return 0
  mkdir -p "$d" 2>/dev/null || return 0
  grep -qxF "## $2" "$d/$1.md" 2>/dev/null && return 0
  t="$(_osrc_sev_findings "$3" pre)"; [ -n "$t" ] || t="($4 pre-existing, no ## Pre-existing section: see $3)"
  printf '## %s\n%s\n\n' "$2" "$t" >> "$d/$1.md"
}

# ---- brief -------------------------------------------------------------------------------------
_osrc_review_previous() { # <lane> <head> -> newest earlier verdict item with usable evidence
  local p lane="$1" head="$2" sha ts best=0 bestpath="" id findings
  while IFS= read -r p; do
    [ "$(jq -r '.lane // ""' "$p")" = "$lane" ] || continue
    [ "$(jq -r '.state // ""' "$p")" = verdict ] || continue
    sha="$(jq -r '.sha_reviewed // ""' "$p")"; [ "$sha" != "$head" ] || continue
    case "$sha" in ''|*[!0-9a-fA-F]*) continue ;; esac
    [ "${#sha}" -eq 40 ] || [ "${#sha}" -eq 64 ] || continue
    id="$(jq -r '.id // ""' "$p")"
    case "$id" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
    [ "${#id}" -le 80 ] || continue
    findings="$(jq -r '.findings // ""' "$p")"
    [ "$findings" = "$(_osrc_review_verdict_path "$id")" ] && [ -f "$findings" ] && [ ! -L "$findings" ] || continue
    ts="$(jq -r '.verdict_ts // 0' "$p")"; case "$ts" in ''|*[!0-9]*) continue ;; esac
    if [ "$ts" -ge "$best" ]; then best="$ts"; bestpath="$p"; fi
  done < <(_osrc_review_items)
  [ -n "$bestpath" ] || return 1
  printf '%s' "$bestpath"
}

_osrc_review_write_brief() { # <item-id> [final] -> writes review/<id>.md
  local p="$(_osrc_rv_item "$1")" out="$OSRC_HOME/review/$1.md" lane branch head url tr base brief vf fetch prev sha findings report session_root resolved scope=full final="${2:-}"
  lane="$(jq -r .lane "$p")"; branch="$(jq -r .branch "$p")"; head="$(jq -r .head "$p")"; url="$(jq -r .url "$p")"
  _osrc_id_ok "$lane" || return 1
  tr="$(jq -r .transport "$p")"; base="$(jq -r .base "$p")"; brief="$(jq -r .brief "$p")"; vf="$(_osrc_review_verdict_path "$1")" || return 1
  prev="$(_osrc_review_previous "$lane" "$head")" || prev=""
  [ "$(jq -r '.needs_final // false' "$p")" != true ] || final=final
  if [ -n "$prev" ] && [ "$final" != final ]; then scope=incremental; fi
  if [ -n "$prev" ]; then sha="$(jq -r .sha_reviewed "$prev")"; findings="$(jq -r .findings "$prev")"; fi
  report=""; [ -n "$brief" ] && report="$(dirname "$brief")/../out/$lane-REPORT.md"
  if [ -f "$report" ] && [ ! -L "$report" ]; then
    session_root="$(cd "$(dirname "$brief")/.." 2>/dev/null && pwd -P)"
    resolved="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$report")"
    case "$resolved" in "$session_root"/out/*) report="$resolved" ;; *) report="" ;; esac
  fi
  if [ "$tr" = gh ]; then fetch="https://github.com/$url.git"; else fetch="$url"; fi
  {
    printf '# Review request: %s @ %s\n\n' "$lane" "${head:0:7}"
    # Only the fact. The command after it is for the operator, not for the reviewer reading this.
    local family="${3:-Review family: unknown}"
    printf '%s\n\n' "${family%%. *}"
    printf -- '- Lane: %s\n- Branch: %s\n- Head sha (review exactly this): %s\n- Remote: %s\n- Base to diff against: %s\n' "$lane" "$branch" "$head" "$fetch" "$base"
    ! type osrc_proof_stamp_for >/dev/null 2>&1 || printf -- '- Proof: %s\n' "$(osrc_proof_stamp_for "$lane" "$head")"
    ! type osrc_proof_review_note >/dev/null 2>&1 || osrc_proof_review_note "$lane" "$head" | sed 's/^/- Reviewer must check: /'
    printf '\n'
    printf '## Get the change\n\n```\ngit fetch %s %s && git log --oneline FETCH_HEAD -20\n' "$(_osrc_q "$fetch")" "$(_osrc_q "$branch")"
    if [ -n "$prev" ] && [ "$final" != final ]; then
      printf 'git diff %s FETCH_HEAD   # changes since the last reviewed commit\n' "$sha"
    else
      printf 'git diff origin/%s...FETCH_HEAD   # full diff, required for a final merge review\n' "$base"
      [ "$tr" = gh ] && printf 'gh api repos/%s/compare/%s...%s -H "Accept: application/vnd.github.diff"\n' "$url" "$base" "$branch"
    fi
    printf '```\n\nIf FETCH_HEAD is not %s, the lane moved: say so in the verdict and review %s anyway.\n\n' "${head:0:7}" "${head:0:7}"
    if [ -n "$brief" ] && [ -f "$brief" ]; then
      # A re-review already judged the brief last round: point at it instead of pasting it again.
      if [ "$scope" = incremental ]; then printf 'The lane'"'"'s brief: %s (you reviewed against it last round; open it only if a fix needs it).\n\n' "$brief"
      else printf '## The lane'"'"'s own brief (what it was asked to build)\n\n'; cat "$brief"; printf '\n\n'; fi
    fi
    if [ -n "$prev" ]; then
      printf '## Prior must-fix findings: verify each fix with evidence\n\n'
      _osrc_sev_prior "$findings" | sed -E '/^[^[:space:]]/s/^([-*+]|[0-9]+[.)])?[[:space:]]*(\[ \][[:space:]]*)?/- [ ] /'
      printf '\n'
      if [ -f "$report" ] && [ ! -L "$report" ]; then
        printf '## Latest report round\n\n'
        awk 'tolower($0) ~ /^##[[:space:]]+round([[:space:]:-]|$)/ { text=$0 "\n"; found=1; active=1; next } active && /^##[[:space:]]/ { active=0 } active { text=text $0 "\n" } END { if (found) printf "%s", text; else print "No round section found; request the current round from the lane." }' "$report"
        printf '\n'
      else
        printf '## Latest report round\n\nReport not available; request the current round from the lane.\n\n'
      fi
    fi
    printf '## Where to write the verdict\n\nWrite exactly this file: %s\n\nThe FIRST line is the verdict, exactly one of these (routing reads only this line):\n```\nVERDICT: MERGE\nVERDICT: CHANGES must-fix=<n> nit=<n> pre-existing=<n>\nVERDICT: BLOCK\n```\nCount your findings: must-fix>=1 sends the lane back; must-fix=0 merges with your nits and pre-existing (problems the change did not introduce) kept as notes. BLOCK means it must not land at all. Below line 1, findings with file:line and the fix, under the headings `## Must-fix`, `## Nits`, `## Pre-existing`. A prior finding that is now fixed: `- [x] <finding> fixed`.\nDo not merge, push or edit the branch. You are the only reviewer; take items one at a time.\n' "$vf"
    [ "$scope" != incremental ] || printf '\nThis is an incremental round. A MERGE here queues a full-diff final round on this same head before the lane can finish.\n'
  } > "$out" || return 1
  _osrc_jq_set "$p" --arg scope "$scope" --arg head "$head" '.review_scope=$scope | .review_scope_head=$head' || return 1
  printf '%s' "$out"
}

# ---- rotation ----------------------------------------------------------------------------------
# After K reviews (default 2) or context bar over OSRC_REVIEW_CTX_MAX (35%).
_osrc_review_rotation_due() { # <session> -> prints reason, rc 0 when due
  local s="$1" f="$OSRC_HOME/review/reviewer.json" n k ctx max
  k="${OSRC_REVIEW_ROTATE_K:-2}"; max="${OSRC_REVIEW_CTX_MAX:-35}"
  n="$(jq -r '.reviews // 0' "$f" 2>/dev/null)"; [ -n "$n" ] || n=0
  if [ "$n" -ge "$k" ] 2>/dev/null; then printf '%s reviews done (limit %s)' "$n" "$k"; return 0; fi
  ctx="$(_osrc_review_ctx_pct "$s")"
  if [ -n "$ctx" ] && [ "$ctx" -gt "$max" ] 2>/dev/null; then printf 'context %s%% (limit %s%%)' "$ctx" "$max"; return 0; fi
  return 1
}

_osrc_review_idle_retire() { # <session> <now> <screen> <queued> <inflight>
  local s="$1" now="$2" scr="$3" queued="$4" inflight="$5" marker="$OSRC_HOME/review/idle.$1" since mins lk p st endpoint_lock=""
  case "$s" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if [ "$scr" != idle ] || [ "$queued" -ne 0 ] || [ -n "$inflight" ]; then rm -f "$marker"; return 0; fi
  if [ ! -f "$marker" ]; then printf '%s\n' "$now" > "$marker"; return 0; fi
  read -r since < "$marker"; case "$since" in ''|*[!0-9]*) printf '%s\n' "$now" > "$marker"; return 0 ;; esac
  mins="${OSRC_REVIEW_IDLE_MIN:-50}"; case "$mins" in ''|*[!0-9]*) mins=50 ;; esac
  [ $((now - since)) -ge $((mins * 60)) ] || return 0
  lk="$OSRC_HOME/review/.next.lock"; _osrc_lock "$lk" || return 0
  if type _endpoint_mutation_lock >/dev/null 2>&1; then
    _endpoint_mutation_lock "$s" || { _osrc_unlock "$lk"; return 0; }
    endpoint_lock="$(printf '%s' "$s" | cksum | awk '{print $1}')"
  fi
  if [ "$(_osrc_review_reviewer)" != "$s" ] || [ "$(_osrc_review_screen "$s")" != idle ] || ! _managed_endpoint_live "$s" "$s"; then
    [ -z "$endpoint_lock" ] || _endpoint_mutation_unlock "$endpoint_lock"
    _osrc_unlock "$lk"; return 0
  fi
  for p in $(_osrc_review_items); do
    st="$(jq -r '.state // ""' "$p")"
    case "$st" in queued|inflight) [ -z "$endpoint_lock" ] || _endpoint_mutation_unlock "$endpoint_lock"; _osrc_unlock "$lk"; rm -f "$marker"; return 0 ;; esac
  done
  OUTSOURCERER_TMUX="$s" "$SCRIPT_PATH" session stop >/dev/null 2>&1
  if ! tmux has-session -t "=$s" 2>/dev/null; then
    _osrc_jq_set "$OSRC_HOME/review/reviewer.json" '.session="" | .retired=true' && rm -f "$marker"
  fi
  [ -z "$endpoint_lock" ] || _endpoint_mutation_unlock "$endpoint_lock"
  _osrc_unlock "$lk"
}

# ---- events ------------------------------------------------------------------------------------
osrc_review_events() {
  have jq || return 0
  type _osrc_cwd_safe >/dev/null 2>&1 && _osrc_cwd_safe
  [ -d "$OSRC_HOME/review/items" ] || [ -n "$(_osrc_review_reviewer)" ] || return 0
  local s now un renotify rv_renotify p id lane sha7 st inflight="" nq=0 oldest="" scr rot send_grace v nextc stale   # unreviewed: first at 15 min, then every 15
  now="$(_osrc_now)"; s="$(_osrc_review_reviewer)"
  un="$(_osrc_mins "${OSRC_UNREVIEWED_MIN:-15}")"; renotify="$(_osrc_mins "${OSRC_RENOTIFY_MIN:-15}")"
  rv_renotify="$(_osrc_mins "${OSRC_REVIEW_IDLE_RENOTIFY_MIN:-2}")"; send_grace="${OSRC_REVIEW_SEND_GRACE_SECS:-45}"
  _osrc_review_ingest
  _osrc_review_sweep_merged   # a head that already landed must not read as awaiting review
  for p in $(_osrc_review_items); do
    id="$(jq -r .id "$p")"; lane="$(jq -r .lane "$p")"; sha7="$(jq -r '.head[0:7]' "$p")"; st="$(jq -r .state "$p")"
    stale="$(jq -r .stale "$p")"
    case "$st" in
      queued) nq=$((nq+1)); [ -n "$oldest" ] || oldest="$id"
        # acked = a person has seen it (review ack): it stays queued but no longer nags.
        if [ "$(jq -r .acked "$p")" != true ] && [ $(( now - $(jq -r .enq_ts "$p") )) -ge "$un" ] && _osrc_ev_due "$lane" "unreviewed:$id" "$un"; then
          _osrc_emit unreviewed "$lane" "READY $sha7 queued $(( (now - $(jq -r .enq_ts "$p")) / ${OSRC_TIME_UNIT:-60} ))m with no review started (item $id)" "$(_osrc_review_next_cmd "$s")"
        fi ;;
      inflight) inflight="$id" ;;
      verdict)
        [ "$(jq -r .acked "$p")" = false ] || continue
        v="$(jq -r .verdict "$p")"
        if [ "$stale" = true ]; then nextc="$(_osrc_self) review show $id"; else
          case "$v" in MERGE) nextc="$(_osrc_self) review show $id" ;; *) nextc="$(_osrc_self) review sendback $id" ;; esac
        fi
        if _osrc_ev_due "$lane" "verdict:$id" "$renotify"; then
          _osrc_emit done "$lane" "VERDICT $v $sha7$( [ -z "$(jq -r '.notes // ""' "$p")" ] || printf ' with notes (nit=%s pre-existing=%s)' "$(jq -r .counts.nit "$p")" "$(jq -r .counts.pre_existing "$p")")$( [ "$stale" = true ] && printf ' STALE: lane moved to %s, re-review pending' "$(jq -r '.stale_by[0:7]' "$p")")" "$nextc"
        fi ;;
    esac
    if [ "$st" = inflight ] && [ "$(jq -r .invalid_first_line "$p")" != "" ] && _osrc_ev_due "$lane" "badverdict:$id" "$renotify"; then
      _osrc_emit question "$lane" "verdict for $id is not usable: $(jq -r '.invalid_why // "malformed"' "$p") (first line: $(jq -r .invalid_first_line "$p")); back to the reviewer once, a second one goes to a person" "OUTSOURCERER_TMUX=$s $(_osrc_self) session send \"Rewrite $(_osrc_review_verdict_path "$id") ($(jq -r '.invalid_why // "malformed"' "$p" | sed 's/"//g')): $(_osrc_sev_format | sed 's/"//g'), with counts that match the findings\""
    fi
    if [ "$st" = needs-you ] && _osrc_ev_due "$lane" "rvneedsyou:$id" "$renotify"; then
      _osrc_emit failed "$lane" "review $id: the reviewer wrote an unusable verdict twice (last: $(jq -r '.invalid_why // "malformed"' "$p")); needs a person, the verdict is not guessed" "$(_osrc_self) review show $id"
    fi
  done
  [ -n "$s" ] || return 0
  if ! tmux has-session -t "=$s" 2>/dev/null; then
    if _osrc_ev_due .reviewer "rvgone:$s" "$renotify" && { [ "$nq" -gt 0 ] || [ -n "$inflight" ]; }; then
      _osrc_emit failed "$s" "reviewer session is gone with $nq queued and ${inflight:-no} item in flight" "$(_osrc_self) review rotate"
    fi
    return 0
  fi
  scr="$(_osrc_review_screen "$s")"
  _osrc_review_idle_retire "$s" "$now" "$scr" "$nq" "$inflight"
  if [ -n "$inflight" ]; then
    local sent; sent="$(jq -r .sent_ts "$(_osrc_rv_item "$inflight")")"
    if [ "$scr" = idle ] && [ $(( now - sent )) -ge "$send_grace" ] && _osrc_ev_due .reviewer "rvstopped:$inflight" "$renotify"; then
      _osrc_emit idle "$s" "reviewer went idle without writing a verdict for $inflight (stopped, or asked a question)" "OUTSOURCERER_TMUX=$s $(_osrc_self) session read"
    elif [ "$scr" = approval ] && _osrc_ev_due .reviewer "rvapproval:$s" "$renotify"; then
      _osrc_emit approval "$s" "reviewer is at a prompt while reviewing $inflight" "OUTSOURCERER_TMUX=$s $(_osrc_self) session read"
    fi
    return 0
  fi
  if [ "$nq" -gt 0 ] && [ "$scr" = idle ] && _osrc_ev_due .reviewer "rvidle:$s" "$rv_renotify"; then
    rot="$(_osrc_review_rotation_due "$s")" && _osrc_emit idle "$s" "reviewer idle, $nq queued (oldest $oldest); rotation due: $rot, start a fresh reviewer" "$(_osrc_self) review rotate" \
      || _osrc_emit idle "$s" "reviewer idle, $nq queued (oldest $oldest)" "$(_osrc_self) review next"
  fi
  return 0
}

_osrc_review_next_cmd() { # <reviewer-or-empty>
  if [ -z "$1" ]; then printf '%s review reviewer <tmux-session>' "$(_osrc_self)"
  else printf '%s review next' "$(_osrc_self)"; fi
}

# ---- commands ----------------------------------------------------------------------------------
cmd_review() {
  local sub="${1:-}"; shift || true
  have jq || die "review needs jq"
  case "$sub" in
    queue) case "${1:-}" in add) shift; _osrc_review_queue_add "$@" ;; ls|list|"") _osrc_review_queue_ls ;; *) die "review queue add <lane-or-branch> [--brief F] [--repo R] | ls" ;; esac ;;
    reviewer) _osrc_review_set_reviewer "$@" ;;
    next) _osrc_review_next "$@" ;;
    show) _osrc_review_show "${1:-}" ;;
    ack) local i; i="$(_osrc_review_resolve "${1:-}")" || die "no such review item"; _osrc_jq_set "$(_osrc_rv_item "$i")" '.acked=true' && echo "acked $i" ;;
    requeue) _osrc_review_requeue "$@" ;;
    drop) _osrc_review_drop "${1:-}" ;;
    sendback) _osrc_review_sendback "${1:-}" ;;
    rotate) _osrc_review_rotate ;;
    events) osrc_review_events ;;
    *) die "review: queue add <lane-or-branch> [--brief F] | queue ls | reviewer [<tmux-session> [--replace]] | next [--force] | show|ack|requeue|drop|sendback <item> | rotate | events" ;;
  esac
}

_osrc_review_drop() { # under the queue lock: a review being queued again must not overwrite the drop
  local i p was rc=0 lk="$OSRC_HOME/review/.next.lock" who='[.registration // "", .head]'
  i="$(_osrc_review_resolve "${1:-}")" || die "no such review item"
  p="$(_osrc_rv_item "$i")"; was="$(jq -c "$who" "$p")"
  _osrc_lock "$lk" || die "the review queue is busy, $i was not dropped: run review drop $i again"
  # the lane may have been removed and added again while this waited: that review is another one
  if [ "$(jq -c "$who" "$p" 2>/dev/null)" != "$was" ]; then rc=2
  else _osrc_jq_set "$p" '.state="dropped"' || rc=1; fi
  _osrc_unlock "$lk"
  [ "$rc" != 2 ] || die "$i was replaced by a newer review meanwhile, nothing was dropped"
  [ "$rc" = 0 ] && echo "dropped $i"
}

_osrc_review_queue_add() {
  local target="${1:-}" brief="" repo="" lf head id rr n
  [ -n "$target" ] || die "review queue add <lane-or-branch> [--brief F] [--repo R]"
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in --brief) brief="${2:-}"; shift 2 ;; --repo) repo="${2:-}"; shift 2 ;; *) die "review queue add: unknown option '$1'" ;; esac
  done
  [ -z "$brief" ] || [ -f "$brief" ] || die "--brief file not found: $brief"
  [ -z "$brief" ] || brief="$(cd "$(dirname "$brief")" && pwd)/$(basename "$brief")"
  lf="$(_osrc_lane_json "$target")"
  if [ -f "$lf" ]; then
    _osrc_lane_poll "$target" force
    head="$(jq -r .head "$lf")"; [ -n "$head" ] || die "lane $target has no pushed branch yet"
    id="$target"
  else
    # a bare branch name: resolve the repo now, no lane record needed
    case "$target" in *[!A-Za-z0-9._/-]*|-*|"") die "'$target' is neither a registered lane nor a usable branch name" ;; esac
    rr="$(_osrc_repo_resolve "$repo")" || die "cannot resolve a repo for branch '$target' (pass --repo)"
    _OSRC_RV_TRANSPORT="${rr%%	*}"; _OSRC_RV_URL="${rr#*	}"; _OSRC_RV_BRANCH="$target"
    if [ "$_OSRC_RV_TRANSPORT" = gh ]; then head="$(_osrc_net gh api "repos/$_OSRC_RV_URL/commits/$target" --jq .sha 2>/dev/null)"
    else head="$(_osrc_net git ls-remote "$_OSRC_RV_URL" "refs/heads/$target" 2>/dev/null | awk 'NR==1{print $1}')"; fi
    [ -n "$head" ] || die "branch $target not found on $_OSRC_RV_URL"
    id="$(printf '%s' "$target" | tr '/' '-')"
    export _OSRC_RV_TRANSPORT _OSRC_RV_URL _OSRC_RV_BRANCH
  fi
  if _osrc_review_enqueue "$id" "$head" "$brief" manual; then
    n=$(_osrc_review_count_queued)
    echo "queued $id-${head:0:7} (position $n of $n queued)"
  elif [ -n "$(_osrc_review_item_state "$id" "$head")" ]; then
    echo "already queued or reviewed: $id-${head:0:7} (dedupe by lane + head sha). Use: review requeue $id-${head:0:7}"
  else
    unset _OSRC_RV_TRANSPORT _OSRC_RV_URL _OSRC_RV_BRANCH
    echo "could not queue $id-${head:0:7}, retry review queue add" >&2
    return 1
  fi
  unset _OSRC_RV_TRANSPORT _OSRC_RV_URL _OSRC_RV_BRANCH
}

_osrc_review_count_queued() { local p n=0; for p in $(_osrc_review_items); do [ "$(jq -r .state "$p")" = queued ] && n=$((n+1)); done; printf '%s' "$n"; }

_osrc_review_queue_ls() {
  local p any=0 s now; s="$(_osrc_review_reviewer)"; now="$(_osrc_now)"
  _osrc_review_ingest
  echo "reviewer: ${s:-(none: review reviewer <tmux-session>)}"
  printf '%-34s %-10s %-8s %-7s %s\n' ITEM STATE VERDICT AGE NOTE
  for p in $(_osrc_review_items); do
    any=1
    printf '%-34s %-10s %-8s %-7s [Review family: %s] %s\n' "$(jq -r .id "$p")" "$(jq -r .state "$p")" "$(jq -r '.verdict // ""' "$p")" \
      "$(( (now - $(jq -r .enq_ts "$p")) / ${OSRC_TIME_UNIT:-60} ))m" \
      "$(jq -r '.review_family // "unknown"' "$p")" \
      "$( [ "$(jq -r .stale "$p")" = true ] && printf 'STALE (lane at %s)' "$(jq -r '.stale_by[0:7]' "$p")"; [ "$(jq -r .rereview "$p")" = true ] && printf ' re-review'; [ -z "$(jq -r '.proof // ""' "$p")" ] || printf ' [%s]' "$(jq -r .proof "$p")")"
  done
  [ "$any" = 1 ] || echo "(queue empty)"
}

_osrc_review_set_reviewer() {
  local s="${1:-}" replace="" old f="$OSRC_HOME/review/reviewer.json"
  if [ -z "$s" ]; then
    old="$(_osrc_review_reviewer)"; [ -n "$old" ] && echo "$old" || echo "(no reviewer set)"; return 0
  fi
  [ "${2:-}" != "--replace" ] || replace=1
  case "$s" in ''|*[!A-Za-z0-9._-]*) die "invalid tmux session name '$s'" ;; esac
  tmux has-session -t "=$s" 2>/dev/null || die "no tmux session '$s' (start the reviewer first: session start ...)"
  old="$(_osrc_review_reviewer)"
  if [ -n "$old" ] && [ "$old" != "$s" ] && tmux has-session -t "=$old" 2>/dev/null && [ -z "$replace" ]; then
    die "reviewer '$old' is still alive. There is one reviewer at a time: stop it first ($(_osrc_self) with OUTSOURCERER_TMUX=$old session stop), or pass --replace to switch anyway (the old one is left running, not killed)"
  fi
  mkdir -p "$OSRC_HOME/review"
  if [ "$old" = "$s" ]; then echo "reviewer is already $s"; return 0; fi
  jq -n --arg s "$s" --argjson now "$(_osrc_now)" '{session:$s, since_ts:$now, reviews:0}' > "$f.new" && mv -f "$f.new" "$f"
  _owner_record "$s"
  echo "reviewer set: $s${old:+ (replaced $old)}"
  [ -z "$old" ] || [ -z "$replace" ] || echo "note: $old is still running; stop it so there is only one reviewer"
}

_osrc_review_next() {
  local force="" final="" s p chosen="" inflight="" scr id brief msg vf now rot lk n
  local target="" head=""
  if [ "${1:-}" = --exact ]; then
    [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 2
    target="$2"; head="$3"; shift 3
  fi
  while [ "$#" -gt 0 ]; do case "$1" in --force) force=1 ;; --final) final=final ;; *) echo "review next: unknown option $1" >&2; return 2 ;; esac; shift; done
  local family_line="" missing=""
  s="$(_osrc_review_reviewer)" || s=""
  if [ -z "$s" ]; then missing="no reviewer set: review reviewer <tmux-session>"
  elif ! tmux has-session -t "=$s" 2>/dev/null; then missing="reviewer session '$s' is gone: $(_osrc_self) review rotate"; fi
  mkdir -p "$OSRC_HOME/review"; lk="$OSRC_HOME/review/.next.lock"
  _osrc_lock "$lk" || { echo "another review next is running" >&2; return 3; }
  now="$(_osrc_now)"
  [ -n "$missing" ] || _osrc_review_ingest_locked
  # oldest queued first (the items list is name-sorted, so order explicitly by enqueue time)
  for p in "$OSRC_HOME"/review/items/*.json; do
    _osrc_review_current "$p" || continue
    case "$(jq -r .state "$p")" in
      inflight) inflight="$(jq -r .id "$p")"; continue ;;
      queued)
        if [ -n "$target" ]; then
          jq -e --arg target "$target" --arg head "$head" '.lane==$target and .head==$head and .stale!=true' "$p" >/dev/null || continue
        fi ;;
      *) continue ;;
    esac
    if [ -z "$chosen" ] || [ "$(jq -r .enq_ts "$p")" -lt "$(jq -r .enq_ts "$chosen")" ]; then chosen="$p"; fi
  done
  if [ -n "$missing" ]; then
    _osrc_unlock "$lk"
    if [ -n "$chosen" ]; then _swarm_review_next_line "$chosen" "" 2>/dev/null || printf 'Review family: unknown'; echo; fi
    echo "$missing" >&2; return 2
  fi
  if [ -n "$inflight" ]; then _osrc_unlock "$lk"; echo "one review in flight already: $inflight (never more than one). Verdict goes to $(_osrc_review_verdict_path "$inflight")"; return 3; fi
  if [ -z "$chosen" ]; then _osrc_unlock "$lk"; echo "queue empty"; [ -z "$target" ] || return 1; return 0; fi
  # Probe before the idle check so a slow model lookup cannot age a clear screen.
  family_line="$(_swarm_review_next_line "$chosen" "$s" 2>/dev/null)" || family_line="Review family: unknown"
  printf '%s\n' "$family_line"
  scr="$(_osrc_review_screen "$s")"
  if [ "$scr" != idle ]; then _osrc_unlock "$lk"; echo "reviewer $s is $scr, not idle: not sending" >&2; return 4; fi
  if [ -z "$force" ] && rot="$(_osrc_review_rotation_due "$s")"; then
    _osrc_unlock "$lk"; echo "reviewer rotation due ($rot): $(_osrc_self) review rotate   (or --force to send anyway)" >&2; return 5
  fi
  id="$(jq -r .id "$chosen")"
  brief="$(_osrc_review_write_brief "$id" "$final" "$family_line")" || { _osrc_unlock "$lk"; echo "could not write the review brief" >&2; return 1; }
  vf="$(_osrc_review_verdict_path "$id")" || { _osrc_unlock "$lk"; return 1; }; rm -f "$vf"
  msg="Review request $id: read $brief and follow it. Write your verdict to $vf ($(_osrc_sev_format | sed 's/"//g')). One review at a time."
  if _osrc_review_send "$s" "$msg"; then
    _osrc_jq_set "$chosen" --argjson now "$now" '.state="inflight" | .sent_ts=$now' || { _osrc_unlock "$lk"; return 1; }
    n="$OSRC_HOME/review/reviewer.json"
    [ -f "$n" ] && _osrc_jq_set "$n" '.reviews=((.reviews // 0) + 1)'
    _osrc_unlock "$lk"
    echo "sent $id to $s. Verdict file: $vf"
    return 0
  fi
  _osrc_unlock "$lk"
  echo "send to $s failed; $id stays queued" >&2
  return 1
}

_osrc_review_requeue() { # <item> [--force]
  local i p force="" s scr now sent grace="${OSRC_REVIEW_SEND_GRACE_SECS:-45}"
  [ "${2:-}" != "--force" ] || force=1
  i="$(_osrc_review_resolve "${1:-}")" || die "review requeue <item> [--force]"
  p="$(_osrc_rv_item "$i")"; now="$(_osrc_now)"
  if [ "$(jq -r .state "$p")" = inflight ] && [ -z "$force" ]; then
    # requeueing an item the reviewer may still be working on would type the same request twice
    s="$(_osrc_review_reviewer)"; sent="$(jq -r .sent_ts "$p")"
    scr=unknown; [ -n "$s" ] && tmux has-session -t "=$s" 2>/dev/null && scr="$(_osrc_review_screen "$s")"
    if [ "$scr" != idle ] || [ $(( now - sent )) -lt "$grace" ]; then
      echo "$i is in flight and the reviewer is $scr (sent $(( now - sent ))s ago): not requeueing, it would be sent twice. Use --force if you are sure." >&2
      return 1
    fi
  fi
  _osrc_jq_set "$p" '.state="queued" | .sent_ts=0 | .bad_verdicts=0 | .invalid_first_line="" | .invalid_why=""' && echo "requeued $i"
}

_osrc_review_show() {
  local i p; i="$(_osrc_review_resolve "${1:-}")" || die "review show <item>"
  p="$(_osrc_rv_item "$i")"; _osrc_review_ingest
  jq . "$p"
  local vf; vf="$(_osrc_review_verdict_path "$i")" || return 1
  [ -f "$vf" ] && { echo "--- verdict file ---"; cat "$vf"; }
  [ "$(jq -r .stale "$p")" != true ] || echo "NOTE: STALE. The lane moved to $(jq -r .stale_by "$p"); this verdict is for $(jq -r .head "$p") only."
  return 0
}

_osrc_review_sendback() {
  local i p out v lane sha7 vf
  i="$(_osrc_review_resolve "${1:-}")" || die "review sendback <item>"
  p="$(_osrc_rv_item "$i")"; v="$(jq -r .verdict "$p")"; [ -n "$v" ] || die "$i has no verdict yet"
  lane="$(jq -r .lane "$p")"; sha7="$(jq -r '.head[0:7]' "$p")"; out="$OSRC_HOME/review/REVIEW-$i.md"
  { printf '# Review of %s @ %s: %s\n\n' "$lane" "$sha7" "$v"
    [ "$(jq -r .stale "$p")" != true ] || printf 'NOTE: the lane has pushed %s since; findings apply to %s.\n\n' "$(jq -r '.stale_by[0:7]' "$p")" "$sha7"
    vf="$(jq -r .findings "$p")"
    # The findings text goes out as the reviewer wrote it, cut by the brief's headings; the counts on
    # the stated verdict line decided that this is a sendback, not the text.
    printf '## Must fix\n\n'; _osrc_sev_findings "$vf" must-fix; printf '\n'
    [ -z "$(_osrc_sev_findings "$vf" nit)" ] || { printf '## Nits (optional)\n\n'; _osrc_sev_findings "$vf" nit; }
    } > "$out"
  echo "wrote $out"
  echo "--- relay this to lane '$lane' (cloud session message, PR comment, or relaunch brief) ---"
  printf 'Review of your branch %s at %s: %s. Findings are below; fix them, push, and mark the new head READY.\n\n' "$(jq -r .branch "$p")" "$sha7" "$v"
  cat "$out"
  echo "--- then: $(_osrc_self) review ack $i ---"
}

_osrc_review_rotate() {
  local s why; s="$(_osrc_review_reviewer)"
  why="$( [ -n "$s" ] && _osrc_review_rotation_due "$s" )"
  echo "Reviewer rotation${why:+ ($why)}. One reviewer at a time:"
  echo "  1. start a fresh reviewer (same model as the old one), e.g. OSRC_LEAN_LAUNCH=1 OUTSOURCERER_TMUX=${s:-reviewer}-r$(( $(jq -r '.reviews // 0' "$OSRC_HOME/review/reviewer.json" 2>/dev/null || echo 0) + 1 )) $(_osrc_self) session start --provider cc -m <model>"
  echo "  2. stop the old one: OUTSOURCERER_TMUX=${s:-<old>} $(_osrc_self) session stop   (only after any in-flight verdict is in)"
  echo "  3. $(_osrc_self) review reviewer <new-session>   (counters reset; queued items carry over)"
}
