# lib/live-models.sh: newest-model picks read from the cached catalogs, for the names that must not
# be pinned to a version. Sourced by outsourcerer.sh. Nothing here starts network work by itself;
# _devin_default_free_model (lib/spend.sh) refreshes the Devin catalog when it is stale.

# _live_glm_newest <models.json> -> the newest plain GLM release in that catalog (z-ai/glm-5.4), else the
# written fallback. Plain releases only: never glm-5v-turbo, -flash, -air, :free or :batch. Older than
# the fallback means an old or partial catalog, never a newer model, so the fallback stays.
_live_glm_newest() {
  local new=""
  [ -f "${1:-}" ] && new="$(LC_ALL=C grep -oE '"id": *"z-ai/glm-[0-9]+([.][0-9]+)?"' "$1" 2>/dev/null \
    | sed -E 's/.*glm-([0-9.]+)"$/\1/' | LC_ALL=C sort -t. -k1,1n -k2,2n | tail -n 1)"
  awk -v v="$new" 'BEGIN { split(v, a, "."); exit !(a[1] > 5 || (a[1] == 5 && a[2] + 0 > 2)) }' || new=5.2
  printf 'z-ai/glm-%s' "$new"
}

# _live_glm_load -> point `glm` at the newest plain GLM release in the cached OpenRouter catalog
# ($OSRC_HOME/models.json): the built-in table row, a row for the exact id, and the head of the
# default OpenRouter chain. No catalog, or nothing newer: the written fallback stays. A models.local
# `glm` row still wins, because user rows sit above the built-in one and only the last copy of the
# built-in row is replaced. Called after the table is built; a second call changes nothing.
_LIVE_GLM_ROW="glm|z-ai/glm-5.2|or|capable"
_live_glm_load() {
  local new; new="$(_live_glm_newest "${OSRC_MODELS_JSON:-}")"
  [ "$new" != z-ai/glm-5.2 ] || return 0
  case "$OSRC_MODEL_TABLE" in *"$_LIVE_GLM_ROW"*) ;; *) return 0 ;; esac
  OSRC_MODEL_TABLE="${OSRC_MODEL_TABLE%"$_LIVE_GLM_ROW"*}glm|$new|or|capable
$new|$new|or|capable${OSRC_MODEL_TABLE##*"$_LIVE_GLM_ROW"}"
  OR_CHAIN_DEFAULT="$new,${OR_CHAIN_DEFAULT#*,}"
}

# _live_devin_glm -> the newest plain GLM family in the saved Devin catalog (glm-5-3), rc1 when there
# is none. A family with a Free variant is preferred, the rule _devin_resolve_dynamic uses for a bare
# alias, so both name the same model. Reads the file only: the launch path validates the id live.
_live_devin_glm() {
  local rawf id
  rawf="$(_devin_catalog_rawf 2>/dev/null)" && [ -f "$rawf" ] && have jq || return 1
  id="$(jq -r '
    def free: [.variants[]? | select(((.cost_tier | strings) // "" | ascii_downcase) == "free")] | length > 0;
    [ .families[]? | select((.family_uid | strings // "") | test("^glm-[0-9]+([.-][0-9]+)?$")) ]
    | (map(select(free)) | if length > 0 then . else null end) // .
    | sort_by(.family_uid | [scan("[0-9]+") | tonumber]) | last | .family_uid // empty' "$rawf" 2>/dev/null)"
  [ -n "$id" ] && printf '%s' "$id"
}

# _live_free_names -> up to three ids (a variant, or a family whose variants are all Free) the live Devin catalog marks Free, for messages, or a
# plain statement that none is proven. Never a remembered name.
_live_free_names() {
  local ids="" id n=0 out=""
  if _devin_free_ids_get; then
    ids="$(_devin_default_free_model 2>/dev/null) $_OSRC_DV_FREE_IDS"
    for id in $ids; do
      case ", $out, " in *", $id, "*) continue ;; esac
      _osrc_devin_free_for_spend "$id" || continue
      out="${out:+$out, }$id"; n=$((n + 1)); [ "$n" -lt 3 ] || break
    done
  fi
  printf '%s' "${out:-none proven now, see: devin models list}"
}

# _live_escalate_tail <1 when -m already names the first rung> -> the default `loop escalate` rungs:
# haiku, the lane's Free default (live catalog), fable. OSRC_ESCALATE_LADDER replaces all of it.
_live_escalate_tail() {
  [ -n "${OSRC_ESCALATE_LADDER:-}" ] && { printf '%s' "$OSRC_ESCALATE_LADDER"; return 0; }
  printf '%s%s,fable' "$([ "${1:-0}" = 1 ] || printf 'haiku,')" "$(_devin_default_free_model)"
}
