# shellcheck shell=bash
# Narrow advise's ranking in place. No benchmark downloads in a dispatch
# or in a queue hint, even on installations with an expired cache.
_swarm_ranked() (
  local OSRC_ADVISE_NET=0 OSRC_ADVISE_AUTO_REFRESH=0 OSRC_LANE_LIMIT_GATE=1
  _models_refresh_if_stale() { :; }
  _bench_cache_stale() { :; }
  refresh_benchmarks() { :; }
  _fallback_shortlist "Review this change. ${1:-}"
)

# Gates can call die. Keep them in a subshell with no forced lane, consent
# or implicit hop. A suggestion must pass the same checks as a new pin.
_swarm_lane_available() (
  local lane="$1" disp="$2" harness status
  local OSRC_FORCE_LANE=0 OSRC_LANE_LIMIT_GATE=1 OSRC_PROVIDER_ARG=0
  local _fb_user_pinned=1 OSRC_FALLBACK_PINNED=0
  harness="$(awk -F'|' -v l="$lane" '$4==l { print $1; exit }' <<<"$OSRC_HARNESS_TABLE")"
  [ -n "$harness" ] && _fallback_lane_ready "$lane" || return 1
  if [ "$harness" = devin ]; then
    # The general probe also matches "not logged in" on an exit-zero CLI.
    status="$(_timeout 5 devin auth status)" && grep -Eiq '^[^[:alpha:]]*logged in([[:space:]]|$)' <<<"$status" || return 1
  else
    _osrc_harness_detected "$harness" || return 1
  fi
  _osrc_limit_gate "$disp" nohop && _osrc_cap_gate "$lane" "$3" "$disp" nohop
)

# Returns alias|session provider, preserving the picker's order.
_swarm_outside() (
  local inputs="$1" current="$2" floor="${3:-}" provider="${4:-}" prompt="${5:-}"
  local rows alias model lane extra family tier row disp ready="" down="" bill key
  local OSRC_TIER_OVERRIDE=""
  case " $inputs " in *" unknown "*|"  ") return 1 ;; esac
  [ "${OSRC_REVIEW_OTHER_FAMILY:-1}" != 0 ] || return 1
  rows="$(_swarm_ranked "$prompt")" || return 1
  rows="${rows//$'\r'/}"
  [ -n "$rows" ] || return 1
  if [ -n "$current" ]; then
    tier="$(resolve_tier "$current")" || return 1
    if [ -z "$floor" ] || [ "$(_tier_index "$tier")" -lt "$(_tier_index "$floor")" ]; then floor="$tier"; fi
  fi
  if [ -z "$floor" ]; then
    # An unpinned reviewer would otherwise use the router. Never undercut
    # the first recommendation, even if it shares an input family.
    floor="$(resolve_tier "${rows%%|*}")" || return 1
  fi
  case "$floor" in frontier|capable|mid|budget) ;; *) return 1 ;; esac
  while IFS='|' read -r alias model lane extra; do
    case "$alias" in ''|-*|*[!a-zA-Z0-9_.-]*) continue ;; esac
    case "$lane" in ''|*[!a-zA-Z0-9_-]*) continue ;; esac
    [ -z "$extra" ] || continue
    row="$(resolve_model_row "$alias")" || continue
    tier="${row##*|}"
    [ "$row" = "$model|$lane|$tier" ] || continue
    case "$tier" in frontier|capable|mid|budget) ;; *) continue ;; esac
    [ "$(_tier_index "$tier")" -le "$(_tier_index "$floor")" ] || continue
    family="$(_swarm_known_family "$model")" || continue
    case " $inputs " in *" $family "*) continue ;; esac
    case " $down " in *" $lane "*) continue ;; esac
    if [ "$lane" = dv ]; then disp=devin; key=devin
    else
      disp="$(_lane_field "$lane" disp)" || continue
      key="$(_lane_field "$lane" session_provider)" || continue
    fi
    [ -n "$disp" ] && [ -n "$key" ] || continue
    case "$key" in -*|*[!a-zA-Z0-9_-]*) continue ;; esac
    case "$provider" in ''|devin|"$key") ;; *) continue ;; esac
    _model_denied "$alias" && continue
    _model_denied "$model" && continue
    _quota_gate "$disp" "$model" || continue
    case " $ready " in *" $lane "*) ;; *)
      if ! _swarm_lane_available "$lane" "$disp" "$model" >/dev/null 2>&1; then down="$down $lane"; continue; fi
      ready="$ready $lane" ;;
    esac
    # Devin may translate an alias to a separately priced variant.
    if [ "$lane" = dv ]; then [ "$(_devin_resolve_model "$alias")" = "$model" ] || continue; fi
    # Unlike a general fallback, never accept spend consent as proof.
    bill="$(
      if [ "$lane" = cc ]; then _osrc_account_select >/dev/null || exit 1; fi
      osrc_lane_billing "$lane" "$model" "$disp"
    )" || bill=unknown
    case "$bill" in subscription|free) printf '%s|%s' "$alias" "$key"; return 0 ;; esac
    [ "$lane" = dv ] || down="$down $lane"
  done <<<"$rows"
  return 1
)
