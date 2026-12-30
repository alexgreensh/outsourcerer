# shellcheck shell=bash
# Keep observations out of proof.json and rounds.json. Either file opts a lane into enforcement.
_OSRC_OBSERVER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/proof_observe.py"

_osrc_proof_report() {
  if [ "$1" = mark ] && _osrc_proof_in_lane; then
    echo "proof mark: review flags outside the lane" >&2; return 2
  fi
  python3 -I "$_OSRC_OBSERVER" "$OSRC_HOME" "$@"
}

# stage, subject, checkout or bare cache, exact head, pinned base, check result, optional job
osrc_proof_observe() {
  python3 -I "$_OSRC_OBSERVER" "$OSRC_HOME" record "$@" </dev/null >/dev/null \
    || printf 'proof: observation unavailable for %s %s\n' "$1" "$2" >&2
  return 0
}

# A forced completion or a worker lost before verification never reaches the ship gate.
osrc_proof_observe_transition() {
  local stage=aborted result=interrupted wt head="" base job
  case "$3:$4" in
    *:done) [ "${_OSRC_FORCED_DONE:-}" = 1 ] || return 0; stage=ship; result=forced ;;
    *:canceled) result=cancelled ;;
    verifying:failed) return 0 ;; # already observed by the ship gate
    *:failed|running:held|running:todo) ;;
    *) return 0 ;;
  esac
  jq -e '.shape=="ship"' <<<"$2" >/dev/null || return 0
  wt="$(jq -r '.worktree // ""' <<<"$2")"
  base="$(jq -r '.base_sha // ""' <<<"$2")"
  job="$(jq -r '.job // ""' <<<"$2")"
  if [ -n "$wt" ]; then head="$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null)" || head=""; fi
  osrc_proof_observe "$stage" "$1" "$wt" "$head" "$base" "$result" "$job"
}

osrc_proof_observe_ship() {
  local result="${_FG_CHECK_RC:-missing}" pc fc src head="${_FG_HEAD:-}"
  if [ -z "$head" ] && [ -n "${_FG_WORKTREE:-}" ]; then
    head="$(git -C "$_FG_WORKTREE" rev-parse --verify HEAD 2>/dev/null)" || head=""
  fi
  if [ "$_FDC_RC" != 0 ] && { [ "$result" = missing ] || [ "$result" = 0 ]; }; then
    result=contract
  elif [ "$result" = 0 ] && [ -f "${_FG_OUT:-}" ]; then
    read -r pc fc src <<<"$(_osrc_proof_counts "$_FG_OUT")"
    if [ "$src" = summary ] && [ "$fc" -gt 0 ] 2>/dev/null; then result=summary; fi
  fi
  osrc_proof_observe ship "$1" "${_FG_WORKTREE:-}" "$head" "$_FG_BASE" "$result" "$_FDC_JOB"
}

_osrc_proof_clean_head() {
  local edits
  edits="$(git -C "$1" status --porcelain 2>/dev/null)" && [ -z "$edits" ] &&
    git -C "$1" rev-parse --verify HEAD 2>/dev/null
}

osrc_proof_observe_contract() {
  local id="$1" dir="$2" before="$3" rc="$4" head base stage=probe
  head="$(git -C "$dir" rev-parse --verify HEAD 2>/dev/null)" || return 0
  base="$(jq -r '.sha // ""' "$OSRC_HOME/proof/$id/base.json" 2>/dev/null)" || base=""
  if [ "$rc" = 0 ]; then
    stage=contract
    if [ "$head" != "$before" ] || [ "$head" != "$(_osrc_proof_clean_head "$dir")" ]; then rc=dirty; fi
  fi
  osrc_proof_observe "$stage" "$id" "$dir" "$head" "$base" "$rc"
}

_osrc_proof_result() {
  jq -r --arg h "$1" '
    if .head != $h then "stale"
    elif .dirty then "dirty"
    elif .ok != true then ([.commands[]? | select(.exit != 0) | .exit][0] // "failed")
    elif .method == "none" or .method == "review" or (.commands | length) == 0 then "missing"
    elif (.guards | type) == "object" and (.guards.failed | length) > 0 then "guards"
    else "0" end'
}

osrc_proof_observe_run() {
  local id="$1" dir="$2" head="$3" base="$4" rec="$5" result
  result="$(_osrc_proof_result "$head" <<<"$rec")" || result=failed
  if [ "$result" = 0 ] && [ "$head" != "$(_osrc_proof_clean_head "$dir")" ]; then result=dirty; fi
  [ -n "$dir" ] || dir="$OSRC_HOME/remote/$id.git"
  osrc_proof_observe "${_PR_OBSERVE_STAGE:-run}" "$id" "$dir" "$head" "$base" "$result"
}

osrc_proof_observe_ready() {
  local f="$OSRC_HOME/proof/$1/proof.json" result base
  result="$(_osrc_proof_result "$2" < "$f")" || result=failed
  base="$(jq -r '.base_sha // ""' "$f")" || base=""
  osrc_proof_observe ready "$1" "$OSRC_HOME/remote/$1.git" "$2" "$base" "$result"
}

osrc_proof_observe_session() {
  local spec="" head=""
  if [ -f "$OSRC_HOME/done/$1.json" ]; then
    spec="$(jq -r '.spec // ""' "$OSRC_HOME/done/$1.json")"
  fi
  case "$spec" in
    check:*) return 0 ;; # the background probe records the head it actually checked
    branch:*) head="$2" ;;
    '') case "$2" in commit:*) head="${2#commit:}" ;; esac ;;
  esac
  osrc_proof_observe_handin "$1" "$head"
}

osrc_proof_observe_handin() {
  local id="$1" f pin dir="" head="${2:-}" base="" result=missing d hit=""
  _osrc_proof_id_ok "$id" || return 0
  if [ ! -d "$OSRC_HOME/proof/$id" ]; then
    for d in "$OSRC_HOME"/proof/*-"$id"; do
      [ -f "$d/base.json" ] || continue
      [ -z "$hit" ] || { hit=""; break; }
      hit="${d##*/}"
    done
    [ -z "$hit" ] || id="$hit"
  fi
  pin="$OSRC_HOME/proof/$id/base.json"; f="$OSRC_HOME/proof/$id/proof.json"
  if [ -f "$pin" ]; then
    dir="$(jq -r '.dir // ""' "$pin")"; base="$(jq -r '.sha // ""' "$pin")"
  fi
  if [ -z "$dir" ] && [ -f "$OSRC_HOME/done/$id.json" ]; then dir="$(jq -r .cwd "$OSRC_HOME/done/$id.json")"; fi
  if [ -z "$dir" ] && [ -f "$f" ]; then dir="$(jq -r '.dir // ""' "$f")"; fi
  if [ -z "$head" ] && [ -n "$dir" ]; then head="$(git -C "$dir" rev-parse --verify HEAD 2>/dev/null)" || head=""; fi
  if [ -f "$f" ]; then
    result="$(_osrc_proof_result "$head" < "$f")" || result=failed
    _osrc_proof_same_repo "$id" "$(jq -r .dir "$f")" || result=stale
    [ "$(jq -r '.base_sha // ""' "$f")" = "$base" ] || result=stale
  fi
  if [ -n "$dir" ] && [ -n "$head" ] && [ "$head" != "$(_osrc_proof_clean_head "$dir")" ]; then result=dirty; fi
  osrc_proof_observe handin "$id" "$dir" "$head" "$base" "$result"
}
