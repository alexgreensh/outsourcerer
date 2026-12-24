# lib/codex-names.sh: what a bare codename (sol, terra, luna, astra, neon) means today, and what
# happens to a bare name nobody knows. Sourced by outsourcerer.sh.
#
# The Codex CLI keeps its own model list in ~/.codex/models_cache.json and names the successor of a
# model it retires in that model's `upgrade` field. The codename rows of OSRC_MODEL_TABLE follow it.
# The ids written in the table are the offline fallback.
#   OSRC_CODEX_MODELS_CACHE=<file>   read this list instead (a missing file = use the table)

OSRC_CODEX_NAMES="sol terra luna astra"

_codex_models_cache() { printf '%s' "${OSRC_CODEX_MODELS_CACHE:-${CODEX_HOME:-$HOME/.codex}/models_cache.json}"; }

# _codex_names_apply -> point the codename rows of OSRC_MODEL_TABLE at the ids Codex runs today, and
# set OSRC_CODEX_SOL_ID / OSRC_CODEX_LUNA_ID. Called when the table is written, or after a
# late lib load. The built-in rows are the last ones, so only the LAST row of a name is read and
# changed: a models.local row before it is left alone and still wins.
# Per name: start at the table id and follow `upgrade`. When the list no longer has the table id, take
# the newest listed gpt-<version>-<name>. No answer, no list, no jq or a broken list: the table stays.
# The row of a replaced id goes too, so advise and failover never offer a retired model. Naming that id
# with -m still works: lane_from_name knows the family.
_codex_names_apply() {
  local f n id row nl=$'\n' base="" now
  for n in $OSRC_CODEX_NAMES; do
    case "$OSRC_MODEL_TABLE" in *"$nl$n|"*) ;; *) continue ;; esac
    row="${OSRC_MODEL_TABLE##*"$nl$n|"}"; base="${base:+$base }$n=${row%%|*}"
  done
  f="$(_codex_models_cache)"
  [ -f "$f" ] && command -v jq >/dev/null 2>&1 || return 0
  now="$(jq -r --arg base "$base" '
    def okid: type == "string" and test("^[a-z0-9][a-z0-9._-]*$");
    [ .models[]? | select(type == "object" and (.slug | okid)) ] as $m
    | def up($s): [ $m[] | select(.slug == $s) | .upgrade | if type == "object" then .model else . end
                    | select(okid) ][0];
      def follow($s; $n): up($s) as $u | if $n > 0 and $u != null and $u != $s then follow($u; $n - 1) else $s end;
      def newest($name): [ $m[] | select(.visibility == "list") | .slug
                           | select(test("^gpt-[0-9]+([.][0-9]+)*-" + $name + "$")) ]
                         | sort_by([ scan("[0-9]+") | tonumber ]) | last;
      $base | split(" ")[] | split("=") as [$name, $id]
      | (if any($m[]; .slug == $id) then $id else newest($name) end) as $start
      | select($start != null) | "\($name)|\(follow($start; 8))"' "$f" 2>/dev/null)" || return 0
  while IFS='|' read -r n id; do
    [ -n "$n" ] && [ -n "$id" ] || continue
    case "$n" in sol) OSRC_CODEX_SOL_ID="$id" ;; luna) OSRC_CODEX_LUNA_ID="$id" ;; esac
    row="${OSRC_MODEL_TABLE##*"$nl$n|"}"; base="${row%%|*}"
    [ "$id" = "$base" ] && continue
    _codex_row_swap "$n|$base|" "$n|$id|"; _codex_row_swap "$base|$base|" "$id|$id|"
  done <<<"$now"
  return 0
}

# _codex_row_swap <old start> <new start> -> change the start of the last table row that begins with <old start>.
_codex_row_swap() {
  local nl=$'\n'
  case "$OSRC_MODEL_TABLE" in *"$nl$1"*) ;; *) return 0 ;; esac
  OSRC_MODEL_TABLE="${OSRC_MODEL_TABLE%"$nl$1"*}$nl$2${OSRC_MODEL_TABLE##*"$nl$1"}"
}

# _codex_effort_unlisted <id> <effort> -> rc0 when the Codex list has this model, names its effort
# levels, and this level is not one of them.
_codex_effort_unlisted() {
  local f; f="$(_codex_models_cache)"
  [ -f "$f" ] && command -v jq >/dev/null 2>&1 || return 1
  jq -e --arg id "$1" --arg e "$2" '[ .models[]? | select(.slug == $id) | .supported_reasoning_levels[]?.effort ]
    | length > 0 and (index($e) == null)' "$f" >/dev/null 2>&1
}

# _floor_effort_for_model -> raise effort none|minimal to low when the target model has neither: Codex
# stops with an error on them. Judged on the id the name RUNS (sol -> gpt-6.2-sol), first by family
# (gpt-6 and later, astra), then by the levels the Codex list gives. Claude is never touched
# (MAX_THINKING_TOKENS handles minimal=0). Changes the global EFFORT once in the parser, so every later
# `-c model_reasoning_effort=` gets the safe value.
_floor_effort_for_model() {
  case "${EFFORT:-}" in none|minimal) ;; *) return 0 ;; esac
  [ -n "${MODEL:-}" ] || return 0
  local row id; row="$(resolve_model_row "$MODEL")"; id="${row%%|*}"; [ -n "$id" ] || id="$MODEL"
  case "$id" in
    *astra*|*gpt-[6-9]*|*gpt-[1-9][0-9]*) ;;
    *) _codex_effort_unlisted "$id" "$EFFORT" || return 0 ;;
  esac
  printf '>>> [effort] %s unsupported on %s; floored to low\n' "$EFFORT" "$id" >&2
  EFFORT=low
}

# _refuse_unknown_bare_name <model> -> die when -m is a bare name (no vendor prefix) that no lane knows
# and the user named no --provider. The default provider is Devin, which can bill, so a guess there
# would spend money on the wrong plan. Known = an open-weight family Devin serves, or a name in Devin's
# own catalog. Callers have already tried the model table and lane_from_name.
_refuse_unknown_bare_name() {
  local m="${1:-}" lm
  [ "${PROVIDER_EXPLICIT:-0}" = 1 ] && return 0
  [ "${PROVIDER:-devin}" = devin ] || return 0
  case "$m" in ''|*/*) return 0 ;; esac
  lm="$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')"
  case "$lm" in
    swe|swe-*|glm|glm-*|deepseek|deepseek-*|kimi|kimi-*|qwen*|minimax*|hy[0-9]*|hunyuan*|llama-*|mistral-*) return 0 ;;
  esac
  [ -z "$(_devin_model_for "$m")" ] && [ -z "$(_devin_resolve_dynamic "$m" 2>/dev/null)" ] || return 0
  die "-m $m: no lane knows this model name, so nothing was started (an unknown name is never sent to Devin, which can bill you). List the names with: $0 models. Or name the lane yourself with --provider <name>, or add a row to $OSRC_HOME/models.local."
}

# _session_infer_provider -> set PROVIDER to the named model's NATIVE lane when --provider was not given,
# the same "the alias picks the lane" rule `run` follows. Only unambiguously native families move
# (Claude -> cc, ChatGPT -> codex, Gemini -> gemini); open-weight ids that several lanes serve
# (glm/deepseek/kimi...) stay on the provider default, so `-m glm session start` still rides Devin.
# The table lane decides; lane_from_name covers a native id the table does not have.
_session_infer_provider() {
  [ "${PROVIDER_EXPLICIT:-0}" = "1" ] && return 0        # an explicit --provider always wins
  [ "${MODEL_EXPLICIT:-0}" = "1" ] || return 0           # only meaningful when a model was named
  local row rest lane="" newp="" l
  row="$(resolve_model_row "$MODEL" 2>/dev/null)"; rest="${row#*|}"
  [ -n "$row" ] && [ "$row" != "$rest" ] && lane="${rest%%|*}"
  [ -n "$lane" ] || lane="$(lane_from_name "$MODEL" 2>/dev/null)" || lane=""
  [ -n "$lane" ] || _lane_by_model_glob "$MODEL" >/dev/null 2>&1 || _refuse_unknown_bare_name "$MODEL"
  l="$(_lane_by_token "$lane" 2>/dev/null)" && newp="$(_lane_field "$l" session_provider 2>/dev/null)"
  [ -n "$newp" ] || return 0     # lanes without session_provider -> keep the provider default
  if [ "$newp" != "$PROVIDER" ]; then
    printf '>>> [route] -m %s is a native %s-lane model; starting the %s session (the alias picks the lane). Override with --provider.\n' "$MODEL" "$lane" "$newp" >&2
    PROVIDER="$newp"
  fi
}
