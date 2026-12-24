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
