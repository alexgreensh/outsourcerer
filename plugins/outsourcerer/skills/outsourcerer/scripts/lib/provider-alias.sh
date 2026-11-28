# provider-alias.sh -- one alias table for --provider values (bash 3.2 safe, no side effects).
#
# Jobs, plans and the hub name lanes by lane code (dv, gm, cx, cc, or) or by dispatch vehicle
# (devin, gmnative, cxnative, ccnative, ccor, codexor). Every verb that takes --provider passes
# the value through _osrc_provider_alias, so any of those names can be pasted back into
# `session start`, `run`, `bg`, `fanout` or `task add`.
#
# The table is the lane descriptors themselves: a token that is already a --provider value is
# kept; any other token that names a lane maps to that lane's declared provider (session_provider,
# else fallback_provider), and an OpenRouter vehicle maps through its provider=vehicle pair.
# Static extras below cover names that no descriptor carries (the agy binary, the Devin lane code).

# _osrc_provider_alias_static <token> -> canonical provider, rc 1 when the token is not listed.
_osrc_provider_alias_static() {
  case "${1:-}" in
    dv) printf 'devin' ;;
    agy|antigravity|antigravity-agy|gmnative) printf 'gemini' ;;
    *) return 1 ;;
  esac
}

# _osrc_provider_alias <token> -> the canonical --provider value; the token itself when it is
# already a provider value or names no known lane (an unknown name still fails where it is used).
_osrc_provider_alias() {
  local t="${1:-}" l pair p
  [ -n "$t" ] || return 0
  if _osrc_provider_alias_static "$t"; then return 0; fi
  type _lane_by_token >/dev/null 2>&1 || { printf '%s' "$t"; return 0; }
  if _lane_by_provider "$t" >/dev/null 2>&1; then printf '%s' "$t"; return 0; fi
  l="$(_lane_by_token "$t" 2>/dev/null)" || { printf '%s' "$t"; return 0; }
  [ "$l" = "$t" ] && [ "$(_lane_field "$l" provider_is_lane 2>/dev/null)" = yes ] && { printf '%s' "$t"; return 0; }
  for pair in $(_lane_field "$l" disp_by_provider 2>/dev/null); do
    case "$pair" in *"=$t") printf '%s' "${pair%%=*}"; return 0 ;; esac
  done
  p="$(_lane_field "$l" session_provider 2>/dev/null)"
  [ -n "$p" ] || p="$(_lane_field "$l" fallback_provider 2>/dev/null)"
  printf '%s' "${p:-$t}"
}

# _osrc_provider_alias_list -> "token=provider" for every alias the table knows (for docs/tests).
_osrc_provider_alias_list() {
  local l f t
  for t in dv agy antigravity antigravity-agy gmnative; do printf '%s=%s\n' "$t" "$(_osrc_provider_alias "$t")"; done
  type _lane_table >/dev/null 2>&1 || return 0
  _lane_table
  for l in $OSRC_LANE_REGISTRY; do
    for f in aliases disp; do
      for t in $(_lane_field "$l" "$f" 2>/dev/null) $([ "$f" = disp ] && echo "$l"); do
        case "$t" in *=*) continue ;; esac
        printf '%s=%s\n' "$t" "$(_osrc_provider_alias "$t")"
      done
    done
    for t in $(_lane_field "$l" disp_by_provider 2>/dev/null); do printf '%s=%s\n' "${t#*=}" "$(_osrc_provider_alias "${t#*=}")"; done
  done | awk '!seen[$0]++'
}
