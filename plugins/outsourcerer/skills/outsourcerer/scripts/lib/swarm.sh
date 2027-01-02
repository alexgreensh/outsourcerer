# shellcheck shell=bash
# lib/swarm.sh — swarm hygiene for parallel lanes. Sourced by outsourcerer.sh through the lib/*.sh
# loader; defines functions only. Bash 3.2 safe.
#
# Three rules, each from measured multi-agent work:
#   1. Discoveries go to everyone. `lane msg "<text>"` with no recipient broadcasts to `all`;
#      private DMs drain discoveries out of the shared channel. A lane can still
#      name one recipient for an interface handshake.
#   2. Independent candidates stay independent. A flow stage marked "independent": true
#      (best-of-n candidates, council advisors) cannot message its sibling copies, and its brief
#      says not to read their branches or worktrees, until a stage that depends on them starts
#      (the judge). Reading peers every turn makes candidates repeat one wrong answer.
#   3. Judges prefer another family. Respect pins and explicit flow lists.
#      Otherwise filter the existing advise ranking at dispatch.
#
# Honest ceiling: every lane runs as the same OS user, so rule 2 gates the message channel and
# tells the lane; it cannot stop a determined lane from reading another worktree off disk.

# ---- model family ---------------------------------------------------------------------------
# _swarm_family <model-id-or-alias> -> the vendor family (anthropic, openai, google, zhipu, ...).
# A vendor prefix ("z-ai/glm-5.2") is dropped first. Unknown names map to "other:<first token>",
# so two unrelated unknown models never count as the same family.
_swarm_family() {
  local m; m="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
  [ -n "$m" ] || return 0
  m="${m##*/}"
  case "$m" in
    *claude*|opus|opus-*|sonnet|sonnet-*|haiku|haiku-*|fable|fable-*) printf anthropic ;;
    gpt*|chatgpt*|*codex*|o[1-9]|o[1-9]-*|sol|sol-*|terra|terra-*|luna|luna-*|astra|astra-*) printf openai ;;
    gemini*|gemma*|nano-banana*|neon|neon-*) printf google ;;
    glm*) printf zhipu ;;
    kimi*) printf moonshot ;;
    deepseek*) printf deepseek ;;
    swe|swe-*) printf cognition ;;
    grok*) printf xai ;;
    qwen*) printf alibaba ;;
    hy[0-9]*|hunyuan*) printf tencent ;;
    llama*) printf meta ;;
    mistral*|devstral*|codestral*|magistral*) printf mistral ;;
    minimax*) printf minimax ;;
    *) printf 'other:%s' "${m%%[-.:_]*}" ;;
  esac
}

# An unrecognized alias is no evidence that two engines are independent.
_swarm_known_family() {
  local family
  if [[ "${1:-}" = mixed:* ]]; then
    local ids=() id common=""
    read -r -a ids <<<"${1#mixed:}"
    [ "${#ids[@]}" -ge 2 ] || return 1
    for id in "${ids[@]}"; do
      [[ "$id" != mixed:* ]] || return 1
      family="$(_swarm_known_family "$id")" || return 1
      [ -z "$common" ] || [ "$common" = "$family" ] || return 1
      common="$family"
    done
    printf '%s' "$common"
    return
  fi
  case "${1:-}" in ''|*' default'|*-default|*[[:space:]]*) return 1 ;; esac
  family="$(_swarm_family "${1:-}")" || return 1
  case "$family" in ''|other:*) return 1 ;; esac
  printf '%s' "$family"
}

# A known overlap settles the question even when another input is missing.
_swarm_review_fact() {
  local inputs="${1:-}" reviewer="${2:-}"
  if [ -z "$inputs" ] || [ -z "$reviewer" ] || [ "$reviewer" = unknown ]; then
    printf unknown
  else
    case " $inputs " in
      *" $reviewer "*) printf 'same family' ;;
      *" unknown "*) printf unknown ;;
      *) printf independent ;;
    esac
  fi
}

# _swarm_judge_pick <current> <input-families> <candidates...> -> the model the judge should run.
# <input-families> is a space-separated list. Keeps <current> when its family is not among the
# inputs; otherwise the first candidate that is not excluded and not an input family; otherwise
# <current> unchanged (rc 1, so the caller can say the judge shares a family with its inputs).
_swarm_judge_pick() {
  local cur="$1" fams=" $2 " m f; shift 2
  f="$(_swarm_family "$cur")"
  if [ -n "$cur" ]; then case "$fams" in *" $f "*) ;; *) printf '%s' "$cur"; return 0 ;; esac; fi
  for m in "$@"; do
    [ -n "$m" ] || continue
    declare -F _ff_excluded >/dev/null 2>&1 && _ff_excluded "$m" && continue
    f="$(_swarm_family "$m")"
    case "$fams" in *" $f "*) continue ;; esac
    printf '%s' "$m"; return 0
  done
  printf '%s' "$cur"
  [ -z "$cur" ] && [ "$fams" = "  " ]
}

# Plain plan rows have a key (title), no verdict protocol. Match exact
# review roles only, never infer a role from arbitrary prompt text.
_swarm_is_judge() {
  jq -e '.require_verdict == true or .judge == true or
    (.judge == null and (.flow.name // "") == "" and (.shape // "scout") == "scout"
     and (.deps | length)>0 and (.title | IN("review","reviewer","judge")))' <<<"$1" >/dev/null 2>&1
}

# A flow stores its primary in fallback too. A singleton is still a pin.
_swarm_pinned() {
  jq -e '(.model // "") != "" and (.model_pinned == true or
    (((.fallback // []) | length) <= 1 and .model != .judge_auto_model and .model_pinned != false))' <<<"$1" >/dev/null
}

_swarm_judge_apply() {
  local plan="$1" tid="$2" t="$3" cur="$4" result
  _swarm_is_judge "$t" || { printf '%s' "$cur"; return 0; }
  if result="$(_swarm_judge_decide "$plan" "$tid" "$t" "$cur")"; then
    printf '%s' "$result"
  else
    printf '  %s: review family unknown, could not check. Keeping %s\n' "$tid" "${cur:-the router}" >&2
    printf '%s' "$cur"
  fi
}

_swarm_judge_decide() {
  local plan="$1" tid="$2" t="$3" cur="$4" inputs order pick="$4" why auto="" cands row
  inputs="$(_swarm_inputs "$plan" "$t" 2>/dev/null)" || return 1
  if _swarm_pinned "$t"; then
    why="pinned $(_osrc_jq_text -r .model <<<"$t")"
    # Dispatch has already replaced a model that was excluded after it was pinned.
    [ "$why" = "pinned $cur" ] || why="$why is excluded now, using ${cur:-the router}"
  elif jq -e '(.fallback | length)>0' <<<"$t" >/dev/null; then
    order="$inputs"
    case " $inputs " in *" unknown "*) order="$(_swarm_inputs "$plan" "$t" legacy 2>/dev/null)" || return 1 ;; esac
    cands="$(_osrc_jq_text -r '.fallback[] | strings | select(length>0 and (test("\\s")|not))' <<<"$t")" || return 1
    # shellcheck disable=SC2086
    if [ "$order" != unknown ] && row="$(set -f; _swarm_judge_pick "$cur" "$order" $cands)"; then
      pick="$row"; why="flow selection $pick"
    else why="no listed alternative, keeping ${cur:-the router}"; fi
  else
    auto="$(_osrc_jq_text -r '.judge_auto_model // empty' <<<"$t")"
    case " $inputs " in
      *" unknown "*) why="input family unknown, keeping ${cur:-the router}" ;;
      *)
        if [ "${OSRC_REVIEW_OTHER_FAMILY:-1}" = 0 ]; then
          why="automatic choice off, keeping ${cur:-the router}"
        elif row="$(_swarm_outside "$inputs" "$cur" "$(_osrc_jq_text -r '.tier // empty' <<<"$t")" \
          "$(_osrc_jq_text -r --arg p "${PROVIDER:-devin}" 'if (.provider // "")=="" then $p else .provider end' <<<"$t")" \
          "$(_osrc_jq_text -r '.prompt // empty' <<<"$t")" 2>/dev/null)" && [ -n "$row" ]; then
          pick="${row%%|*}"; auto="$pick"; why="selected $pick"
        else why="no ready other family at this tier or stronger, keeping ${cur:-the router}"; fi ;;
    esac
  fi
  # The flow can still choose on what was planned when the model that really ran is not on record.
  [ -z "${order:-}" ] || [ "$order" = "$inputs" ] || why="planned $order, $why"
  why="inputs $inputs, $why"
  _task_update "$plan" "$tid" '
    if .state != $t.state or (.attempt_token // "") != ($t.attempt_token // "") or
      (.state != "todo" and (.state != "running" or (.job // "") != "")) then error("moved") else . end
    | .model=$m | .judge_family_note=$n | .builder_family=$b
    | if $a!="" then .judge_auto_model=$a else del(.judge_auto_model) end' \
    --argjson t "$t" --arg m "$pick" --arg n "$why" --arg b "$inputs" --arg a "$auto" >/dev/null 2>&1 || return 1
  printf '  %s: review family, %s\n' "$tid" "$why" >&2
  printf '%s' "$pick"
}

# ---- independent stages ---------------------------------------------------------------------
# _swarm_indep_map -> lines "<lane-id> <plan>/<group>" for every lane whose task is independent
# and whose group's judging has not started. Group = the flow expansion that created the tasks.
# Judging starts when any task depending on a group member leaves todo/held. Only plans that
# mention "independent" are read, so the common case costs one grep.
_swarm_indep_map() {
  local root f pd
  root="$OSRC_HOME/plans"
  [ -d "$root" ] || return 0
  for f in $(grep -l '"independent":[[:space:]]*true' "$root"/*/tasks/t*.json 2>/dev/null | sed 's#/tasks/t[^/]*\.json$##' | sort -u); do
    pd="$f"
    jq -rs --arg p "${pd##*/}" '
      map(select(type == "object")) as $all
      | [ $all[] | select(.independent == true) ] as $ind
      | ($ind | map(.flow_expansion // "") | unique) as $groups
      | $groups[] as $g
      | ($ind | map(select((.flow_expansion // "") == $g)) ) as $mem
      | ($mem | map(.id)) as $ids
      | select([ $all[] | select(((.deps // []) - ((.deps // []) - $ids)) | length > 0)
                 | select(.state != "todo" and .state != "held") ] | length == 0)
      | $mem[] | ((.jobs // []) + [.job // ""]) | unique | .[] | select(. != "")
      | "\(.) \($p)/\($g)"' "$pd"/tasks/t*.json 2>/dev/null
  done
}

# _swarm_group_of <lane-id> [map] -> the active independence group of a lane, or nothing.
_swarm_group_of() {
  local map="${2-}"
  case "$1" in ''|*[!A-Za-z0-9._-]*) ;; *)
    if [ -s "$OSRC_JOBS/$1/difference-group" ]; then cat "$OSRC_JOBS/$1/difference-group"; return; fi ;;
  esac
  [ "$#" -ge 2 ] || map="$(_swarm_indep_map)"
  printf '%s\n' "$map" | awk -v l="$1" '$1 == l { print $2; exit }'
}

# _swarm_msg_filter <from> <recipients> -> the recipients minus the sender's independent siblings,
# one per line. Prints a one-line note on stderr for each sibling held back. rc 0 always.
_swarm_msg_filter() {
  local from="$1" rcpts="$2" map g r rg
  map="$(_swarm_indep_map)"
  g="$(_swarm_group_of "$from" "$map")"
  printf '%s\n' "$rcpts" | while IFS= read -r r; do
    [ -n "$r" ] || continue
    rg="$(_swarm_group_of "$r" "$map")"
    if [ -n "$g" ] && [ "$rg" = "$g" ]; then
      printf 'lane msg: %s is an independent sibling of %s; held back until the judge starts\n' "$r" "$from" >&2
      continue
    fi
    printf '%s\n' "$r"
  done
}

# _swarm_brief_note <plan> <task-json> -> a brief section for an independent task (nothing else).
_swarm_brief_note() {
  printf '%s' "$2" | jq -e '.independent == true' >/dev/null 2>&1 || return 0
  printf '## Work independently\n\n'
  printf 'You are one of several candidates working on this in parallel, on purpose without contact. '
  printf 'Do not read the other candidates'"'"' branches, worktrees or reports, and do not message them: '
  printf 'outsourcerer holds back lane messages between you until the judge starts. Messages to `orchestrator` still go through.\n\n'
  printf '%s' "$2" | _osrc_jq_text -r 'select(.difference_card) | .difference_card.body + "\n"'
}
