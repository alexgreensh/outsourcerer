# Shared checks for manifest cleanup, gc and disk pressure.
_osrc_cleanup_guard() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/cleanup_guard.py" "$OSRC_HOME" "$@"
}

_osrc_cleanup_locked() (
  local root="$OSRC_HOME/disk-claims" log="$OSRC_HOME/cleanup.log"
  umask 077
  mkdir -p "$root" || return 1
  [ ! -L "$root" ] || return 1
  local file
  for file in "$root/sweep.lock" "$log"; do
    [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 1
  done
  exec 7>>"$root/sweep.lock" 8>>"$log" || return 1
  _osrc_cleanup_guard lock || return 1
  "$@"
)

_osrc_path_newest_mtime() { _osrc_cleanup_guard mtime "$1" 2>/dev/null; }

_osrc_files_clear() {
  local rc=0
  _osrc_lsof_busy "$1" || rc=$?
  [ "$rc" = 1 ]
}

_osrc_drop_branch() {
  local root
  root="$(cd "$1" && pwd -P)" || return 1
  _osrc_cleanup_guard holds "$root/.outsourcerer/worktrees/$4" || return 1
  ! _osrc_branch_checked_out "$root" "$2" &&
    git -C "$root" update-ref -d "refs/heads/$2" "$3" >/dev/null 2>&1
}

_osrc_branch_merged() {
  local repo="$1" br="$2" tip refs=refs/remotes rows ref remote answer target
  local -a own=()
  tip="$(git -C "$repo" rev-parse --verify -q "refs/heads/$br^{commit}" 2>/dev/null)" || return 1
  [ -n "$tip" ] && [ "$tip" = "${4:-$tip}" ] || return 1
  [ "${3:-}" = --any-ref ] && refs="refs/heads refs/remotes refs/tags"
  # Fold symbolic aliases (including origin/HEAD) into their actual ref.
  # shellcheck disable=SC2086
  rows="$(git -C "$repo" for-each-ref --contains "$tip" --format='%(refname) %(symref)' $refs 2>/dev/null)" || return 1
  while read -r ref target; do
    ref="${target:-$ref}"
    case "$ref" in
      ""|"refs/heads/$br") continue ;;
      refs/remotes/*/"$br") remote="${ref#refs/remotes/}"; own+=("${remote%/"$br"}") ;;
      refs/remotes/*) return 0 ;;
      refs/heads/*|refs/tags/*) [ "${3:-}" != --any-ref ] || return 0 ;;
    esac
  done <<<"$rows"
  # A same-name tracking ref may outlive the push. Require an exact live tip.
  for remote in ${own[@]+"${own[@]}"}; do
    git -C "$repo" remote get-url -- "$remote" >/dev/null 2>&1 || continue
    answer="$(GIT_TERMINAL_PROMPT=0 _timeout "${OSRC_CLEANUP_GH_TIMEOUT:-15}" \
      git -C "$repo" ls-remote --exit-code --refs -- "$remote" "refs/heads/$br" </dev/null)" || continue
    [ "$answer" = "$tip"$'\t'"refs/heads/$br" ] && return 0
  done
  if have gh 2>/dev/null; then
    answer="$(_timeout "${OSRC_CLEANUP_GH_TIMEOUT:-15}" bash -c 'cd "$1" && gh pr list --head "$2" --state merged \
      --json headRefOid --jq ".[].headRefOid" 2>/dev/null' _ "$repo" "$br")" || return 1
    grep -qxF "$tip" <<<"$answer" && return 0
  fi
  return 1
}
