# Shared by fanout and independent factory stages. Never evaluate card text.
unset _dc_plan_card _dc_body _dc_group
_DIFFERENCE_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/difference_cards.py"
_difference_tool() { python3 -I -X utf8 "$_DIFFERENCE_PY" "$@"; }

# Input rows are label<TAB>family. Scan the complete original text before clipping or quoting.
_difference_cards() {
  local kind="$1" seed="$2" text="" repo origin
  local OSRC_SECRET_ALLOW_VALUE=0 OSRC_SECRET_HIT_COUNT=0
  shift 2
  if [ -n "$seed" ]; then
    text="$(_difference_tool seed "$seed")" || return 1
  elif [ "$kind" = bugs ] || [ "$kind" = review ]; then
    repo="$(git rev-parse --show-toplevel 2>/dev/null)" || repo="$PWD"
    origin="$(_osrc_url_clean "$(git config --get remote.origin.url 2>/dev/null)")"
    text="$(_rules card-findings "$repo" "$origin")" || return 1
  fi
  if [ -n "$text" ]; then
    _secret_scan_text "$text" || return 1
    [ "$OSRC_SECRET_HIT_COUNT" = 0 ] || { echo "difference cards: possible secret in seed or known text" >&2; return 1; }
  fi
  printf '%s' "$text" | _difference_tool prepare "$kind" "$@"
}

# Only use exact, free variants on the already selected Devin lane. No refresh, probe,
# alias or provider switch. Spend, cap, exclusions and cloud preflight still run as usual.
_difference_free_models() {
  local raw
  [ "${OSRC_FREE_CATALOG_CHECK:-1}" = 1 ] && [ "${OSRC_CATALOG_VALIDATE:-1}" = 1 ] &&
    [ "${OSRC_DEVIN_DYNAMIC_RESOLVE:-1}" = 1 ] && _catalog_fresh dv || return 0
  raw="$(_devin_catalog_rawf)" || return 0
  [ -s "$raw" ] || return 0
  _osrc_jq_text -r '[.families[]?.variants[]? | select(.model_uid | type=="string")]
    | group_by(.model_uid | ascii_downcase | gsub("\\."; "-"))[]
    | select(length == 1) | .[0] | select((.cost_tier // "" | ascii_downcase) == "free")
    | .model_uid | select(test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))' "$raw" 2>/dev/null
}

_difference_models() {
  local models m fam seen=" " index=0
  [ "${PROVIDER_EXPLICIT:-0}" = 1 ] || return 0
  [ -z "$g_model$route_spec$g_tier" ] && [ "${OSRC_SPEND_OK:-0}" != 1 ] || return 0
  case "${g_prov:-$PROVIDER}" in devin|dv) ;; *) return 0 ;; esac
  models="$(_difference_free_models)" || return 0
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    _model_excluded "$m" && continue
    _devin_plan_pro_only "$m" && continue
    fam="$(_swarm_family "$m")"
    case "$seen" in *" $fam "*) continue ;; esac
    seen="$seen$fam "
    a_model[$index]="$m"
    index=$((index+1))
    [ "$index" -lt "${#labels[@]}" ] || break
  done <<<"$models"
}

# Work on cmd_fanout's arrays before any route checks or group creation.
_difference_inline() {
  local item first="${inline[0]-}" count="${#inline[@]}" i=0
  case "$copies" in ""|[1-8]) ;; *) die "fanout --n needs 1 to 8" ;; esac
  if [ -n "$agentsdir$tasksfile" ]; then
    [ -z "$differ$copies$seed" ] || die "fanout --differ needs one inline question"
    return 0
  fi
  if [ "$count" -eq 0 ] && [ -n "$differ" ] && [ "$preview" = 1 ]; then
    inline=(""); count=1
  fi
  if [ "$count" -gt 1 ]; then
    for item in "${inline[@]}"; do
      if [ "$item" != "$first" ]; then
        [ -z "$differ$copies$seed" ] || die "fanout --differ needs one question; remove it for different tasks"
        return 0
      fi
    done
    [ -z "$copies" ] || die "fanout --n needs one inline question"
    if [ "$same" = 1 ] && [ -z "$seed" ]; then differ=""; return 0; fi
    differ="${differ:-auto}"
    copies="$count"
  fi
  if [ -n "$differ$copies" ]; then
    [ "$count" -gt 0 ] && { [ "$preview" = 1 ] || [ -n "${first//[[:space:]]/}" ]; } || die "fanout needs a question after --"
    copies="${copies:-4}"
    [ "$copies" -le 8 ] || die "fanout --differ allows at most 8 copies"
    differ="${differ:-auto}"
    inline=()
    while [ "$i" -lt "$copies" ]; do inline+=("$first"); i=$((i+1)); done
  fi
  [ "$same" = 0 ] || differ=""
  [ -z "$seed" ] || [ -n "$differ" ] || die "--seed-file requires difference cards"
}

_difference_fanout() {
  local idx m fam card
  local -a rows=()
  have jq || die "difference cards need jq"
  case "$label_prefix" in ''|*[!a-zA-Z0-9._-]*) die "use letters, digits, dots, dashes or underscores for the card label prefix" ;; esac
  if [ "$differ" = auto ]; then
    differ="$(printf '%s' "${inline[0]}" | _difference_tool choose)" || return 1
  fi
  printf 'fanout: difference cards for %s\n' "$differ" >&2
  _difference_models
  for idx in "${!labels[@]}"; do
    m="$g_model"
    if [ -z "$m" ] && [ -n "$route_spec" ]; then m="$(_route_match "${labels[$idx]}" "$route_spec")" || m=""; fi
    fam="$(_swarm_family "${m:-${a_model[$idx]}}")"
    rows+=("${labels[$idx]}"$'\t'"$fam")
  done
  batch="$(_difference_cards "$differ" "$seed" "${rows[@]}")" || return 1
  for idx in "${!labels[@]}"; do
    card="$(printf '%s' "$batch" | _osrc_jq_text -er --argjson i "$idx" '.cards[$i].body')" || return 1
    cards+=("$card")
    prompts[$idx]="${prompts[$idx]}"$'\n\n'"$card"
  done
}

_difference_save_job() {
  local jd="$1" from="${OSRC_CASHCAP_RESUME_FROM:-}"
  if [ -n "${_dc_body:-}" ]; then
    printf '%s\n' "$_dc_body" > "$jd/difference.md" || return 1
    [ -z "${_dc_group:-}" ] || printf '%s\n' "$_dc_group" > "$jd/difference-group"
  else
    case "$from" in ''|.|..|*[!A-Za-z0-9._-]*) return 0 ;; esac
    [ -s "$OSRC_JOBS/$from/difference.md" ] || return 0
    cp "$OSRC_JOBS/$from/difference.md" "$jd/" || return 1
    [ ! -s "$OSRC_JOBS/$from/difference-group" ] || cp "$OSRC_JOBS/$from/difference-group" "$jd/"
  fi
}

_difference_summary() {
  local gd="$1" out="$2" summary
  shift 2
  summary="$(_difference_tool collect "$gd" "$@")" || return 1
  { head -n 1 "$out" && printf '\n%s\n' "$summary" && tail -n +2 "$out"; } > "$out.summary.$$" &&
    mv -f "$out.summary.$$" "$out"
}

# Only explicitly marked independent peers share a deck. The task stores the complete
# assignment so a later retry does not consult the current deck or the rules store.
_difference_flow_apply() {
  local kinds kind
  kinds="$(printf '%s' "$stages" | _ff_jq -r '[.[] | select(.independent and .difference) | .difference] | unique[]')" || return 1
  while IFS= read -r kind; do
    [ -n "$kind" ] || continue
    stages="$(_difference_flow "$kind" "$stages")" || return 1
  done <<<"$kinds"
}

_difference_flow() {
  local kind="$1" stages="$2" id model batch peers
  local -a rows=()
  peers="$(printf '%s' "$stages" | _ff_jq -r --arg kind "$kind" '
    .[] | select(.independent and .difference == $kind and .land == "") | .sid + "|" + .model')" || return 1
  while IFS='|' read -r id model; do
    [ -n "$id" ] || continue
    rows+=("$id"$'\t'"$(_swarm_family "$model")")
  done <<<"$peers"
  if [ "${#rows[@]}" -lt 2 ]; then printf '%s\n' "$stages"; return 0; fi
  batch="$(_difference_cards "$kind" "" "${rows[@]}")" || return 1
  _ff_jq_with "$stages" "$batch" '
    input as $stages | input | (.cards | map({key:.label,value:.}) | from_entries) as $by_id
    | $stages | map(if $by_id[.sid] then .difference_card = $by_id[.sid] else . end)'
}

# A plan's keys can themselves describe different work. Require explicit opt-in
# and reject ownership, dependencies, holds or different instructions.
_difference_plan() {
  local kind="$1" key prompt after files extra hold question="" model opt value us=$'\037'
  local -a peers=()
  while IFS=$'\036' read -r key prompt after files extra hold; do
    [ -n "$question" ] || question="$prompt"
    [ "$question" = "$prompt" ] && [ -z "$after$files$hold" ] ||
      die "plan start --differ needs independent copies of one question"
    model=""
    while [ -n "$extra" ]; do
      opt="${extra%%"$us"*}"; extra="${extra#*"$us"}"
      value="${extra%%"$us"*}"; extra="${extra#*"$us"}"
      case "$opt" in
        --model) model="$value" ;; --provider) ;; --shape) [ "$value" = scout ] || die "use best-of-n for alternative builds" ;;
        *) die "plan start --differ takes plain scout questions with optional model and provider" ;;
      esac
    done
    peers+=("$key"$'\t'"$(_swarm_family "$model")")
  done <<<"$rows"
  [ "${#peers[@]}" -ge 2 ] && [ "${#peers[@]}" -le 8 ] || die "plan start --differ needs 2 to 8 copies"
  if [ "$kind" = auto ]; then kind="$(printf '%s' "$question" | _difference_tool choose)" || return 1; fi
  echo "plan start: difference cards for $kind" >&2
  _difference_cards "$kind" "" "${peers[@]}"
}
