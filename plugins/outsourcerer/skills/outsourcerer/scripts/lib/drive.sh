# shellcheck shell=bash
_OSRC_DRIVE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/drive.py"

_osrc_drive_hint() {
  case "${3:-}" in *'Product map available. Use outsourcerer drive --list,'*) return 0 ;; esac
  git -C "${1:-$PWD}" cat-file -e "${2:-HEAD}:.outsourcerer/product-map.json" 2>/dev/null || return 0
  printf '%s\n' 'Product map available. Use outsourcerer drive --list, then outsourcerer drive ENTRY for the job you touch.'
}

cmd_drive() {
  local lane pin="" dir
  if _osrc_proof_in_lane; then
    lane="${OUTSOURCERER_TMUX:-${OSRC_LANE:-}}"
    [ -n "$lane" ] || lane="$(tmux display-message -p '#S' 2>/dev/null)" || lane=""
    dir="$(_osrc_proof_top "$PWD")"
    if _osrc_proof_id_ok "$lane"; then
      pin="$(jq -er --arg d "$dir" --arg b "$(_osrc_proof_branch "$dir")" \
        'select(.dir == $d and .branch == $b and .ended != true) | .sha' \
        "$(_osrc_proof_dir "$lane")/base.json" 2>/dev/null)" || pin=""
    fi
    [ -n "$pin" ] || pin=missing
  fi
  OSRC_DRIVE_PIN="$pin" OSRC_HOME="$OSRC_HOME" python3 -I -B "$_OSRC_DRIVE" "$@"
}

# Add evidence only. No new proof method and no effect on stamps or counters.
_osrc_drive_proof() {
  local dir="$1" base="$2" result
  [ -n "$dir" ] && [ -n "$base" ] && git -C "$dir" cat-file -e "$base:.outsourcerer/product-map.json" 2>/dev/null || return 1
  result="$(cd "$dir" && OSRC_DRIVE_PIN="$base" OSRC_HOME="$OSRC_HOME" python3 -I -B "$_OSRC_DRIVE" --changed "$base" --json)" || :
  printf '%s\n' "$result" | jq -ce 'select(.result == "passed" or .result == "failed" or .result == "could_not_check")'
}
