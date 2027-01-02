# lib/model-catalog.sh: the cached OpenRouter model catalog ($OSRC_HOME/models.json) and the current
# Claude ids read from it. Sourced by outsourcerer.sh.
#   OSRC_MODELS_TTL=<seconds>      refresh a catalog older than this (default 86400 = 1 day)
#   OSRC_MODELS_AUTO_REFRESH=0     never refresh by age (`models --refresh` still works)
# OSRC_ADVISE_NET=0 and OSRC_ADVISE_AUTO_REFRESH=0 switch the age refresh off too.

refresh_models() {
  _mkdir_private "$OSRC_HOME" || true
  have curl || { echo "curl needed to refresh the model catalog" >&2; return 1; }
  local _tmp; _tmp="$(mktemp "$OSRC_HOME/.models.XXXXXX" 2>/dev/null || mktemp)"
  if curl -fsS -m "${OSRC_CURL_TIMEOUT:-30}" "https://openrouter.ai/api/v1/models" -o "$_tmp" 2>/dev/null; then
    # An empty list is a bad answer, not a catalog: it must never replace a good cache.
    jq -e '(.data | type) == "array" and (.data | length) > 0' "$_tmp" >/dev/null 2>&1 && mv -f "$_tmp" "$OSRC_MODELS_JSON" && echo "refreshed $OSRC_MODELS_JSON" || { rm -f "$_tmp"; echo "refresh failed: invalid JSON" >&2; return 1; }
  else
    rm -f "$_tmp"; echo "model refresh failed (offline?)" >&2; return 1
  fi
}

# _models_file_mtime <path> -> epoch seconds, 0 when unreadable (GNU stat first, then BSD).
_models_file_mtime() {
  local t; t="$(stat -c %Y "$1" 2>/dev/null || stat -f%m "$1" 2>/dev/null)"
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  printf '%s' "$t"
}

# _models_cache_stale -> rc0 when models.json is missing or older than OSRC_MODELS_TTL.
_models_cache_stale() {
  [ -f "$OSRC_MODELS_JSON" ] || return 0
  local ttl="${OSRC_MODELS_TTL:-86400}"
  case "$ttl" in ''|*[!0-9]*) ttl=86400 ;; esac
  [ $(( $(date +%s) - $(_models_file_mtime "$OSRC_MODELS_JSON") )) -gt "$ttl" ]
}

# _models_refresh_if_stale [bootstrap] -> start a detached refresh when the catalog is stale. A missing
# catalog is fetched only with `bootstrap` (brief): a pick on a fresh install never starts network
# work by itself, the same rule as lib/advise-fetch.sh. Always rc0 and never
# waits: this call reads the old cache, the next one reads the new catalog. No key is needed. The lock
# folder stays after a failure, so an offline machine tries at most once every 10 minutes.
_models_refresh_if_stale() {
  [ "${OSRC_MODELS_AUTO_REFRESH:-1}" != 0 ] && [ "${OSRC_ADVISE_AUTO_REFRESH:-1}" != 0 ] \
    && [ "${OSRC_ADVISE_NET:-1}" != 0 ] && [ -d "$OSRC_HOME" ] || return 0
  [ -f "$OSRC_MODELS_JSON" ] || [ "${1:-}" = bootstrap ] || return 0
  _models_cache_stale && have curl && have jq || return 0
  local lock="$OSRC_HOME/.models-refresh.lock"
  if [ -d "$lock" ]; then
    [ $(( $(date +%s) - $(_models_file_mtime "$lock") )) -ge 600 ] || return 0
    rmdir "$lock" 2>/dev/null || return 0
  fi
  _osrc_atomic_mkdir "$lock" 2>/dev/null || return 0
  # The redirections cover the whole subshell: one inherited pipe would make `$(... advise)` wait.
  ( ! type _osrc_disk_close_fds >/dev/null 2>&1 || _osrc_disk_close_fds; refresh_models && rmdir "$lock" ) </dev/null >/dev/null 2>&1 &
  return 0
}

# _claude_ids_load -> set OSRC_CLAUDE_CURRENT_IDS and OSRC_CLAUDE_POINT_RELEASES from the cached
# catalog. The values written in outsourcerer.sh are the fallback: they stay for a family the catalog
# does not list, and an old cache never moves a family back to an older version.
# Only plain release ids count (anthropic/claude-opus-5.6), never :batch, -fast or dated ones.
# Point release: minor 1 to 4 of its major (fable 5.2 of fable 5). A .5 or later is a release of its
# own (opus 5.6 is not a point release of opus 5), as the hand-kept list always had it.
# Read once per process. No awk and no jq: this sits on the launch path of an active exclude list.
_CLAUDE_IDS_LOADED=""
_claude_ids_load() {
  [ "$_CLAUDE_IDS_LOADED" = "$OSRC_MODELS_JSON" ] && return 0
  _CLAUDE_IDS_LOADED="$OSRC_MODELS_JSON"
  [ -f "$OSRC_MODELS_JSON" ] || return 0
  local seen pair fam id v maj min best bmaj bmin ids="" prs=""
  seen="$(LC_ALL=C grep -oE '"id": *"anthropic/claude-(fable|opus|sonnet|haiku)-[0-9]{1,2}([.-][0-9]{1,2})?"' "$OSRC_MODELS_JSON" 2>/dev/null)"
  for pair in $OSRC_CLAUDE_CURRENT_IDS; do
    fam="${pair%%|*}"; best="${pair#*|}"
    v="${best#claude-$fam-}"; bmaj="${v%%-*}"; bmin=0
    case "$v" in *-*) bmin="${v#*-}" ;; esac
    while IFS= read -r id; do
      case "$id" in *"/claude-$fam-"*) ;; *) continue ;; esac
      v="${id##*/claude-$fam-}"; v="${v%\"}"; v="${v//./-}"; maj="${v%%-*}"; min=0
      case "$v" in *-*) min="${v#*-}" ;; esac
      if [ $((10#$maj)) -gt $((10#$bmaj)) ] || { [ $((10#$maj)) -eq $((10#$bmaj)) ] && [ $((10#$min)) -gt $((10#$bmin)) ]; }; then
        bmaj="$maj"; bmin="$min"; best="claude-$fam-$v"
      fi
    done <<<"$seen"
    ids="${ids:+$ids }$fam|$best"
    if [ $((10#$bmin)) -ge 1 ] && [ $((10#$bmin)) -le 4 ]; then prs="${prs:+$prs }$best:claude-$fam-$bmaj"; fi
  done
  OSRC_CLAUDE_CURRENT_IDS="$ids"; OSRC_CLAUDE_POINT_RELEASES="$prs"
}
