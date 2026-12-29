# Only argv and records written by the launcher can select a card.
unset _KEYCARD WITH_SPEC _KEYCARD_PY _KEYCARD_CONFIG
_KEYCARD=""
_KEYCARD_PY="$(cd "${BASH_SOURCE[0]%/*}" && pwd -P)/keycard.py"
# Bind the user's settings before Devin or agy stages a different HOME.
_KEYCARD_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/outsourcerer/keycards.json"

_keycard_names() {
  local re='^[a-zA-Z_][a-zA-Z_0-9]*(,[a-zA-Z_][a-zA-Z_0-9]*)*$' LC_ALL=C
  [[ "$1" =~ $re ]] || die "keycard: expected --with env=NAME[,NAME] (names only)"
}

_keycard_add() {
  case "${1:-}" in
    env=*) _keycard_names "${1#env=}"
      [ "$_KEYCARD" != unfiltered-environment=yes ] || die "keycard: choose names or unfiltered environment"
      _KEYCARD="${_KEYCARD:+$_KEYCARD,}${1#env=}" ;;
    *) die "keycard: expected --with env=NAME[,NAME]" ;;
  esac
}

_keycard_with() {
  _validate_with_token "$1"
  case "$1" in
    env=*) _keycard_add "$1" ;;
    unfiltered-environment=yes)
      [ -z "$_KEYCARD" ] || die "keycard: choose names or unfiltered environment"
      _KEYCARD="$1" ;;
  esac
  WITH_SPEC="${WITH_SPEC:-} $1"
}

_keycard_vector() {
  [ -r "$_KEYCARD_PY" ] && command -v python3 >/dev/null 2>&1 ||
    { echo "keycard: missing filter or python3, refusing launch" >&2; return 1; }
  KEYCARD_CMD=(python3 -I "$_KEYCARD_PY" "$1" "${2:-}" "$_KEYCARD" "$_KEYCARD_CONFIG")
}

_keycard_exec() {
  local lane="$1" KEYCARD_CMD=() drops=() data name opts=()
  shift
  _keycard_vector "$lane" "${MODEL:-}" || return 1
  # Git Bash must resolve npm shims itself. Function delegates must keep caller side effects.
  if [ "${OSRC_PLATFORM:-}" = windows ] || declare -F "$1" >/dev/null; then
    data="$("${KEYCARD_CMD[@]}" --drop-names)" || return 1
    read -r -a drops <<< "${data%$'\r'}"
    [ "${drops[0]:-}" = ok ] || { echo "keycard: invalid filter result" >&2; return 1; }
    for name in "${drops[@]:1}"; do opts+=(-u "$name"); done
    _osrc_envrun ${opts[@]+"${opts[@]}"} _keycard_checked "$data" "$@"
  else
    "${KEYCARD_CMD[@]}" "$@"
  fi
}

_keycard_checked() {
  local names=() name
  read -r -a names <<< "${1%$'\r'}"; shift
  for name in "${names[@]:1}"; do
    if [ "${!name+x}" = x ]; then echo "keycard: cannot remove a protected variable" >&2; return 1; fi
  done
  "$@"
}

_keycard_pane() {
  local KEYCARD_CMD=() prefix
  _keycard_vector "$1" "$2" || return 1
  prefix="$(_session_shell_command "${KEYCARD_CMD[@]}")" && [ -n "$prefix" ] || return 1
  printf '%s %s' "$prefix" "$3"
}

_keycard_restore_session() {
  local saved
  saved="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" | jq -rs --arg id "$1" '
    [.[] | select(.session_id==$id and .event=="start")] | last | .env_grant // ""')" || return 1
  _KEYCARD=""
  case "$saved" in ""|unfiltered-environment=yes) ;; *) _keycard_add "env=$saved" ;; esac
}

_keycard_second() {
  local flags=()
  case "$_KEYCARD" in
    "") ;;
    unfiltered-environment=yes) flags=(--with "$_KEYCARD") ;;
    *) flags=(--with "env=$_KEYCARD") ;;
  esac
  route_delegate auto run -m "$1" ${flags[@]+"${flags[@]}"} -- "$2"
}

# These endpoints are displayed in banners or passed to clients on argv.
_keycard_endpoints() {
  local setting
  case "$1" in status|logs|result|cancel|wait|watch|stop-guard|gc|help|--version) return 0 ;; esac
  for setting in OSRC_TOKENROUTER_URL OSRC_LOCAL_URL OSRC_LOCAL_ANTHROPIC_URL OLLAMA_HOST OSRC_CLAUDEX_URL GROKBOT_WEBHOOK_URL; do
    case "${!setting:-}" in *://*:*@*) die "keycard: remove credentials from $setting and use a separate login variable" ;; esac
  done
}

_keycard_loop_restore() {
  local saved
  saved="$(_loop_meta_get "$ldir" env_grant)" || die "keycard: cannot restore loop grant"
  [ -z "$saved" ] || _keycard_add "env=$saved"
}

_keycard_task_args() {
  local _KEYCARD="" saved
  saved="$(printf '%s' "$1" | _ft_jq -r '.env_grant // ""')" || return 1
  if [ -n "$saved" ]; then
    _keycard_add "env=$saved"
    args+=(--with "env=$_KEYCARD")
  fi
}
