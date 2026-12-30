# lib/jq-text.sh: the one jq call behind the plan, flow and land commands. Sourced by outsourcerer.sh.

# _osrc_jq_text <jq args...> -> jq with carriage returns removed from its output, and jq's own exit
# status. A Windows jq ends lines with CRLF, so there every call goes through `tr`. Elsewhere only raw
# output (-r, -j) can hold a carriage return, because JSON text always writes one as an escape; any
# other call runs jq alone, which gives the same bytes with one process less. A scheduler tick makes
# over a hundred of these calls. A `jq` that is a shell function counts as unknown and is filtered.
_osrc_jq_text() {
  local a plain=1
  case "${OSTYPE:-}" in msys*|cygwin*|win32*) plain=0 ;; esac
  if [ "$plain" = 1 ]; then ! declare -F jq >/dev/null || plain=0; fi
  if [ "$plain" = 1 ]; then
    for a in "$@"; do
      case "$a" in --raw-output*|--join-output) plain=0; break ;; --*) ;; -*[rj]*) plain=0; break ;; esac
    done
  fi
  if [ "$plain" = 1 ]; then jq "$@"; return; fi
  jq "$@" | tr -d '\r'
  return "${PIPESTATUS[0]}"
}

# _osrc_jq_windows: on Git Bash, make every plain `jq` in this shell write LF line ends. A Windows jq ends lines
# with CRLF, so the last field of a row kept a carriage return: an empty value read as "set". jq 1.6 and later
# take -b for this; an older one goes through tr. The answer is exported, so nested commands do not ask again.
_osrc_jq_windows() {
  case "${OSTYPE:-}" in msys*|cygwin*|win32*) ;; *) return 0 ;; esac
  type -P jq >/dev/null 2>&1 || return 0
  case "${_OSRC_JQ_LF:-}" in
    flag|filter) ;;
    *) if [ "$(command jq -bn 1 2>/dev/null)" = 1 ]; then _OSRC_JQ_LF=flag; else _OSRC_JQ_LF=filter; fi; export _OSRC_JQ_LF ;;
  esac
  if [ "$_OSRC_JQ_LF" = flag ]; then jq() { command jq -b "$@"; }
  else jq() { command jq "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }; fi
}
_osrc_jq_windows
