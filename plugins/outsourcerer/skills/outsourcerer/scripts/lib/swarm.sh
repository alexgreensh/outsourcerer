# shellcheck shell=bash
# lib/swarm.sh — swarm hygiene for parallel lanes. Sourced by outsourcerer.sh through the lib/*.sh
# loader; defines functions only. Bash 3.2 safe.
#
# Three rules, each from measured multi-agent work (Goyal's idea-basins swarm runs, 2026-12; the
# Agent Management Science post, 2026-12):
#   1. Discoveries go to everyone. `lane msg "<text>"` with no recipient broadcasts to `all`;
#      private DMs drained discoveries out of the shared channel in those runs. A lane can still
#      name one recipient for an interface handshake.
#   2. Independent candidates stay independent. A flow stage marked "independent": true
#      (best-of-n candidates, council advisors) cannot message its sibling copies, and its brief
#      says not to read their branches or worktrees, until a stage that depends on them starts
#      (the judge). Peer reading every turn raised same-wrong-answer pairs in the AMS data.
#   3. Judges come from another family. A reviewer stage ("verdict": true) or a stage marked
#      "judge": true is moved, at dispatch, to the first allowed candidate whose model family
#      none of its inputs used. When no candidate qualifies it keeps its pick and says so.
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

# _swarm_is_judge <task-json> -> 0 for a reviewer (require_verdict) or a stage marked judge.
_swarm_is_judge() {
  printf '%s' "$1" | jq -e '(.require_verdict == true) or (.judge == true)' >/dev/null 2>&1
}

# _swarm_judge_apply <plan> <tid> <task-json> <picked-model> -> prints the model to dispatch with.
# For a judge task, prefers a family none of its finished inputs used (their recorded .model) and
# stores the switch on the task. Non-judges and judges with no known input models pass through.
_swarm_judge_apply() {
  local plan="$1" tid="$2" t="$3" cur="$4" all fams cands pick
  _swarm_is_judge "$t" || { printf '%s' "$cur"; return 0; }
  all="$(_task_list "$plan" 2>/dev/null)" || { printf '%s' "$cur"; return 0; }
  fams=""
  for m in $(printf '%s' "$all" | jq -r --argjson t "$t" \
      '.[] | select(.id as $i | ($t.deps // []) | index($i) != null) | .model // "" | select(. != "")' 2>/dev/null); do
    fams="$fams $(_swarm_family "$m")"
  done
  fams="$(printf '%s\n' $fams | sort -u | tr '\n' ' ' | sed 's/ $//')"
  [ -n "$fams" ] || { printf '%s' "$cur"; return 0; }
  cands="$(printf '%s' "$t" | jq -r '(.fallback // [])[] | select(type == "string" and . != "")' 2>/dev/null)"
  # shellcheck disable=SC2086
  if pick="$(set -f; _swarm_judge_pick "$cur" "$fams" $cands)"; then
    if [ "$pick" != "$cur" ]; then
      _task_update "$plan" "$tid" 'if .state != "todo" then error("moved") else . end | .model = $m | .judge_family_note = $n' \
        --arg m "$pick" --arg n "inputs used $fams; judge moved from ${cur:-the router} to $pick" >/dev/null 2>&1 \
        && printf '  %s: judge on %s instead of %s (its inputs ran on %s)\n' "$tid" "$pick" "${cur:-the router}" "$fams" >&2 \
        || pick="$cur"
    fi
  else
    printf '  %s: no allowed judge outside %s; keeping %s (same family as its inputs)\n' "$tid" "$fams" "${cur:-the router}" >&2
  fi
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
