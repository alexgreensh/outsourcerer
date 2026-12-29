# =============================================================================
# limit-park.sh — a live SESSION that hits its plan limit parks its lane and moves the work.
# Sourced by outsourcerer.sh's lib/*.sh loader; every dependency (_lane_down_mark, _failover_pick,
# _mode_read, _lane_limit_reset_secs, _sv_lanes, the screen reader) resolves at CALL time.
#
# One-shot jobs already do this (_lane_plan_limit_after_run -> _lane_plan_limit_block -> _failover_hop).
# A tmux session did not: supervise saw the engine's own limit banner (lib/screen.sh _osrc_scr_limit,
# _sv_agy_limit), logged `limit`, and the lane stayed "up", so the next dispatch and every plan task
# pinned to it walked into the same wall. Here, on the FIRST sighting of a banner:
#   1. park: _lane_down_mark <lane> until the reset the banner states (+60s slack). No stated reset ->
#      only the short self-healing window (OSRC_LANE_DOWN_TTL, 300s): never a long block on a guess.
#      The dispatch lane-down gate then routes unstarted work (task start, run, bg) around the lane.
#   2. hop: _failover_pick (ready, not parked, never a cash/metered lane without consent) picks where
#      the stopped session's work goes; the pane history is saved as a handoff file the new agent reads.
#      Driving mode auto -> supervise launches that session once (OSRC_LIMIT_HOP_AUTO=0 turns it off);
#      manual / hybrid / unset -> the event's NEXT is the exact command, nothing is launched.
# The stopped session is never killed or typed into: it keeps its work and its banner.
# =============================================================================

# _osrc_limit_lane <engine|provider> -> the plan lane a session's harness bills against, or empty.
# Session providers are harness names (`cc` here is Claude Code itself, not the OpenRouter transport).
_osrc_limit_lane() {
  case "${1:-}" in
    cc|claude|claude-code) printf cc ;;
    codex|cx)              printf cx ;;
    devin|dv)              printf dv ;;
    agy|gemini|gm)         printf gm ;;
    cursor)                printf cursor ;;
    '')                    return 0 ;;
    *) type _lane_plan_key >/dev/null 2>&1 && _lane_plan_key "$1" ;;
  esac
}

# _osrc_limit_tok <plan-lane> -> the token the lane-down marker keys on for that lane. The marker goes
# through _quota_lane_key, where a bare `cc` is the --provider value and folds to OpenRouter (`or`);
# the Claude Code lane's own token is its vehicle `ccnative` (key `cc`, what the dispatch gate checks).
_osrc_limit_tok() { case "${1:-}" in cc) printf ccnative ;; *) printf '%s' "${1:-}" ;; esac; }

# _osrc_limit_reset_secs <detail> [now] -> seconds until the reset the banner stated, or empty.
# The screen reader's detail carries "· reset: <phrase>" and, for a clock reset, "(epoch N)".
_osrc_limit_reset_secs() {
  local d="${1:-}" now="${2:-}" e p s=""
  [ -n "$now" ] || now="$(date +%s)"
  e="$(printf '%s' "$d" | LC_ALL=C grep -oE '\(epoch [0-9]{9,11}\)' | head -1 | tr -dc '0-9')"
  if [ -n "$e" ]; then s=$(( e - now ))
  else
    p="$(printf '%s' "$d" | LC_ALL=C sed -n 's/.*reset: //p' | head -1 | tr 'A-Z' 'a-z')"
    [ -n "$p" ] || p="$(printf '%s' "$d" | tr 'A-Z' 'a-z' | LC_ALL=C grep -oE '(resets?|try again|retrying|refreshes)[[:space:]]+in[[:space:]]+[0-9][0-9a-z ]*' | head -1)"
    [ -n "$p" ] || return 0
    p="$(printf '%s' "$p" | LC_ALL=C sed -E 's/^(refreshes|retrying|retry|try again|resets?)[[:space:]]+in[[:space:]]+/resets in /')"
    case "$p" in "resets in "*) ;; *) return 0 ;; esac
    s="$(_lane_limit_reset_secs "$p" 2>/dev/null)"
  fi
  case "$s" in ''|*[!0-9]*) return 0 ;; esac
  [ "$s" -gt 0 ] && [ "$s" -le $(( 8 * 86400 )) ] && printf '%s' "$s"
}

_osrc_limit_reg() { # <session-id> <field> -> the field from the session's last start record
  _state_jsonl_read "$OSRC_SESSION_REGISTRY" 2>/dev/null \
    | jq -r --arg id "$1" --arg f "$2" 'select(.event=="start" and .session_id==$id) | .[$f] // empty' 2>/dev/null | tail -1
}

# _osrc_limit_park <session-id> <engine> <detail> -> rc0 when the lane is parked (new or already, same banner).
# Sets LP_LANE, LP_SECS (stated reset, may be empty), LP_NEW (1 = first sighting of this banner).
_osrc_limit_park() {
  local id="${1:-}" eng="${2:-}" d="${3:-}" f key ttl reason same
  LP_LANE=""; LP_SECS=""; LP_NEW=0
  LP_LANE="$(_osrc_limit_lane "$eng")"; [ -n "$LP_LANE" ] && [ -n "$id" ] || return 1
  LP_SECS="$(_osrc_limit_reset_secs "$d")"
  # One park per banner: a relative reset ("resets in 1h 5m") is static text and agy's epoch is
  # recomputed each read, so re-parsing every tick would slide the park forward forever. The key is
  # the banner without digits; it only holds while the lane is still parked (a new stop after the
  # reset parks again).
  key="$(printf '%s' "$d" | tr -d '0-9' | cksum | awk '{print $1}')"
  f="$(_sv_lanes)/state/$id.limitpark"
  same=0; [ "$(head -1 "$f" 2>/dev/null | awk '{print $1}')" = "$key" ] && same=1
  [ "$same" = 1 ] && _lane_down_active "$(_osrc_limit_tok "$LP_LANE")" && return 0
  if [ -n "$LP_SECS" ]; then ttl=$(( LP_SECS + 60 )); reason="plan limit reached (session $id banner; stated reset)"
  else ttl=""; reason=""; fi   # no stated reset: the short self-healing window, never a confirmed-length park
  _lane_down_mark "$(_osrc_limit_tok "$LP_LANE")" "$ttl" "$reason" "$d" || return 1
  mkdir -p "$(_sv_lanes)/state" 2>/dev/null && printf '%s %s\n' "$key" "$LP_LANE" > "$f"
  # Only a NEW banner is a new stop that may be moved again. The same banner re-parked after its window
  # lapsed is the same stop: its owner (a launched hop, or the watcher's continue) keeps it (torture H4).
  [ "$same" = 1 ] || _osrc_limit_unclaim "$id"
  LP_NEW=1
  return 0
}

# One owner per stop (torture H5). Two things can act on a stopped session: the hop launches a FRESH agent
# in its cwd, and the installed watcher types `continue` into the stopped agent after the reset. Both in one
# worktree means two agents editing the same files. state/<id>.limithop.d is the claim (mkdir is atomic);
# its `owner` file says who took it (hop | watcher). Checked at both entry points, before anything is sent.
# _osrc_limit_claim <session-id> <who> -> rc0 claimed now (or already held by <who> when <who> may act again:
# the watcher, once per reset); rc1 held by someone else (printed), or a fresh claim whose owner is unwritten.
_osrc_limit_claim() {
  local c o; c="$(_sv_lanes)/state/$1.limithop.d"
  mkdir -p "$(_sv_lanes)/state" 2>/dev/null
  if _osrc_atomic_mkdir "$c"; then printf '%s\n' "$2" > "$c/owner"; return 0; fi
  o="$(cat "$c/owner" 2>/dev/null)"; printf '%s' "${o:-hop}"
  [ "$2" = watcher ] && [ "$o" = watcher ]
}
_osrc_limit_unclaim() { local c; c="$(_sv_lanes)/state/$1.limithop.d"; rm -f "$c/owner" 2>/dev/null; rmdir "$c" 2>/dev/null; return 0; }

# _osrc_limit_handoff <session-id> <capture> -> path of a private file holding the stopped pane's history.
_osrc_limit_handoff() {
  local id="$1" d f h
  d="$(_sv_lanes)/handoff"; mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null || return 1
  f="$d/$id.txt"
  h="$(tmux capture-pane -p -J -S -3000 -t "$id" 2>/dev/null)"; [ -n "$h" ] || h="${2:-}"
  ( umask 077; printf '%s\n' "$h" | _managed_strip_ansi > "$f" ) 2>/dev/null || return 1
  printf '%s' "$f"
}

# _osrc_limit_hop <session-id> <lane> <capture> [owner] -> sets LP_ACT (launched|offered|none),
# LP_DETAIL (one human line), LP_NEXT (the command). Paid lanes never get the work without consent:
# _failover_pick skips cash lanes unless OSRC_FAILOVER_CASH_OK=1 and metered ones without --spend-ok.
_osrc_limit_hop() {
  local id="$1" lane="$2" cap="${3:-}" owner="${4:-}" model cwd pick to tm why prov hf note cmd mode skipped back lg owner_of
  LP_ACT=none; LP_DETAIL=""; LP_NEXT=""
  model="$(_osrc_limit_reg "$id" model)"; cwd="$(_osrc_limit_reg "$id" cwd)"
  pick="$(_failover_pick "$(_osrc_limit_tok "$lane")" "$model" edit 2>/dev/null)"
  skipped="$(_failover_cash_skipped 2>/dev/null) $(_failover_spend_skipped 2>/dev/null)"; skipped="$(printf '%s' "$skipped" | tr -s ' ' | sed -E 's/^ //; s/ $//')"
  _failover_skip_clear 2>/dev/null
  back="$(_lane_down_remaining "$(_osrc_limit_tok "$lane")" 2>/dev/null)"
  if [ -z "$pick" ]; then
    LP_DETAIL="no other ready lane has headroom${skipped:+ ($skipped would take it but need spend consent: --spend-ok, plus OSRC_FAILOVER_CASH_OK=1 for cash lanes)}; $lane is parked ${back:+for $back}"
    LP_NEXT="$SCRIPT_PATH fleet ls  # wait for the reset, or move the work to another lane once one has headroom (or add a lane)"
    return 0
  fi
  to="${pick%%|*}"; why="${pick##*|}"; tm="${pick#*|}"; tm="${tm%|*}"
  prov="$(_fallback_provider_for_lane "$to" 2>/dev/null)" || prov="$to"
  hf="$(_osrc_limit_handoff "$id" "$cap")" || hf=""
  note="[handoff] This work was running in session $id on $(_lane_plan_display "$lane" 2>/dev/null || printf '%s' "$lane") (${model:-its default model}) and stopped at that harness's plan limit.${hf:+ Its screen history (the brief and the progress so far) is saved at $hf: read it first.} Continue from the CURRENT repo state: inspect git status and git diff, keep everything already done, finish only what remains. Do not redo completed steps and do not revert existing changes."
  cmd="$(printf '%q ' "$SCRIPT_PATH" --provider "$prov" session start)"
  [ -n "$tm" ] && cmd="$cmd$(printf -- '-m %q ' "$tm")"
  cmd="$cmd$(printf '%q' "$note")"
  [ -n "$cwd" ] && cmd="cd $(printf '%q' "$cwd") && $cmd"
  LP_NEXT="$cmd"
  mode="$(_mode_read 2>/dev/null)"
  if [ "$mode" = auto ] && [ "${OSRC_LIMIT_HOP_AUTO:-1}" != 0 ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then
    # once per stopped session: the atomic claim means two supervise ticks never launch twice, and a stop
    # the watcher already continued is never given a second agent in the same worktree
    if owner_of="$(_osrc_limit_claim "$id" hop)"; then
      lg="$(_sv_lanes)/handoff/$id.hop.log"
      ( set -m; cd "$cwd" && CLAUDE_CODE_SESSION_ID="${owner:-${CLAUDE_CODE_SESSION_ID:-}}" nohup bash -c "$cmd" > "$lg" 2>&1 < /dev/null & ) 2>/dev/null
      LP_ACT=launched
      LP_DETAIL="moved to $to (${tm:-its default model}, ${why}): auto mode launched a fresh session that resumes from the repo state and the saved screen (log: $lg)"
      LP_NEXT="$SCRIPT_PATH fleet ls"
      return 0
    fi
    LP_ACT=none; LP_NEXT="$SCRIPT_PATH fleet ls"
    if [ "$owner_of" = watcher ]; then LP_DETAIL="not moved: the watcher already continued this session after its reset, and one worktree gets one agent"
    else LP_DETAIL="already moved to $to once for this stop"; fi
    return 0
  fi
  LP_ACT=offered
  LP_DETAIL="ready to move to $to (${tm:-its default model}, ${why}) from the repo state and the saved screen; driving mode ${mode:-unset}, so run NEXT to move it, or wait ${back:-for the reset}"
  return 0
}

# _osrc_limit_session <session-id> <engine> <capture> [owner] -> the supervise hook for a `limit` screen.
# Parks only on a banner the strict screen reader proves (_osrc_scr_limit, or agy's own quota/backoff
# screen): supervise's loose history grep also says `limit` for a pane SHOWING source code that quotes a
# refusal, and that must never take a lane out of service. Sets SV_D/SV_NX on the first sighting; later
# ticks keep the stored NEXT so reminders still carry the move command.
_osrc_limit_session() {
  local id="$1" eng="$2" cap="${3:-}" owner="${4:-}" d="" when="" f min
  [ -n "$cap" ] || return 0
  _osrc_screen_analyze_text "$eng" <<<"$cap"
  # agy first: its own reading is the plain-English "<Model> quota reached, resets HH:MM (epoch N)"
  # supervise reports (0.17.5), and the exact epoch is what the park's reset is read from.
  if [ "${OSRC_SCR_ENGINE:-$eng}" = agy ] && d="$(_sv_agy_limit)"; then :
  elif [ "${OSRC_SCR_STATE:-}" = limit ]; then d="$OSRC_SCR_LIMIT_DETAIL"
  else return 0; fi
  [ -n "$eng" ] || eng="${OSRC_SCR_ENGINE:-}"
  _osrc_limit_park "$id" "$eng" "$d" || return 0
  f="$(_sv_lanes)/state/$id.limitpark"
  if [ "$LP_NEW" != 1 ]; then
    d="$(sed -n 2p "$f" 2>/dev/null)"; [ -n "$d" ] && SV_NX="$d"
    return 0
  fi
  [ -n "$LP_SECS" ] && when="until its stated reset ($(_fmt_secs_human "$LP_SECS"))" || when="for the short window (no reset stated)"
  min="$(_sv_num "${OSRC_LIMIT_HOP_MIN:-}" 600)"
  if [ -n "$LP_SECS" ] && [ "$LP_SECS" -lt "$min" ]; then
    LP_ACT=none; LP_NEXT=""; LP_DETAIL="back in $(_fmt_secs_human "$LP_SECS"), sooner than a move (OSRC_LIMIT_HOP_MIN=${min}s): waiting"
  else
    _osrc_limit_hop "$id" "$LP_LANE" "$cap" "$owner"
  fi
  SV_D="plan limit hit: $d; $LP_LANE parked $when; $LP_DETAIL"
  if [ -n "$LP_NEXT" ]; then SV_NX="$LP_NEXT"; printf '%s\n' "$LP_NEXT" >> "$f"; fi
  return 0
}
