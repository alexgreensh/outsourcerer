# Shared checks for manifest cleanup, gc and disk pressure.
_osrc_cleanup_guard() {
  if [ "${OSRC_PLATFORM:-}" = windows ]; then _osrc_cleanup_guard_windows "$@"; return; fi
  python3 -I "$_OSRC_FACTORY_DIR/lib/cleanup_guard.py" "$OSRC_HOME" "$@"
}

# Git Bash has no directory handles or flock for the Python checks. Nothing is removed automatically there
# except old job records: links and .DO-NOT-DELETE are still refused.
_osrc_cleanup_guard_windows() { # <action> <path> [...]
  local d held
  case "$1" in
    lock) return 0 ;;
    record) jq -cn --arg p "$2" --arg k "$3" --arg s "$4" --arg r "$5" --argjson t "$(date +%s)" \
      '{path:$p,kind:$k,session:$s,repo:$r,ts:$t}' >> "$OSRC_HOME/created.jsonl" 2>/dev/null; return ;;
    mtime) d="$(find "$2" -exec stat -c %Y {} + 2>/dev/null | sort -n | tail -n 1)"; [ -n "$d" ] && printf '%s\n' "$d"; return ;;
  esac
  d="${2%/}"; [ ! -L "$d" ] || return 1
  while [ -n "$d" ]; do
    [ ! -e "$d/.DO-NOT-DELETE" ] || { echo "protected by .DO-NOT-DELETE" >&2; return 1; }
    case "$d" in */*) d="${d%/*}" ;; *) break ;; esac
  done
  d="${2%/}"
  while [ "$d" != "$OSRC_HOME" ]; do   # a link on the way to a record could lead out of the state home
    case "$d" in "$OSRC_HOME"/*) [ ! -L "$d" ] || return 1; d="${d%/*}" ;; *) break ;; esac
  done
  case "$1" in holds|worktree|remove|gc)
    if [ -e "$2" ]; then
      held="$(find "$2" -mindepth 2 \( -iname .git -o -iname .do-not-delete \) -print 2>/dev/null)" && [ -z "$held" ] ||
        { echo "protected content inside" >&2; return 1; }
    fi
    if [ -s "$HOME/.claude/state/leftovers-keep.txt" ]; then
      while IFS= read -r held || [ -n "$held" ]; do
        held="${held%%$'\r'}"; held="${held%%$'\t'*}"; held="${held%% #*}"
        case "$held" in "~/"*) held="$HOME/${held#??}" ;; /*) ;; *) continue ;; esac
        while :; do case "$held" in *[/\ ]) held="${held%?}" ;; *) break ;; esac; done
        [ -n "$held" ] || continue
        case "${2%/}/" in "$held"/*) echo "protected by leftovers-keep.txt" >&2; return 1 ;; esac
        case "$held/" in "${2%/}"/*) echo "protected by leftovers-keep.txt" >&2; return 1 ;; esac
      done < "$HOME/.claude/state/leftovers-keep.txt"
    fi ;;
  esac
  case "$1" in
    pin) [ -e "$2" ] && printf 'windows\n' ;;
    remove|gc)
      if [ -e "$2/choice-overflow" ] || [ -L "$2/choice-overflow" ]; then
        echo "unimported worker choices" >&2; return 1
      fi
      for d in "$2/choice-inbox" "$2/choice-pending"; do
        [ -e "$d" ] || [ -L "$d" ] || continue
        [ ! -L "$d" ] && [ -d "$d" ] &&
          held="$(find "$d" -mindepth 1 -print -quit 2>/dev/null)" && [ -z "$held" ] ||
          { echo "unimported worker choices" >&2; return 1; }
      done
      case "${2%/}" in "$OSRC_HOME"/?*) rm -rf "${2%/}" 2>/dev/null; [ ! -e "${2%/}" ] ;; *) return 1 ;; esac ;;
    holds|worktree) return 0 ;;
    *) return 1 ;;
  esac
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

# "optional": a machine without lsof cannot answer. A lane the user named and a job record whose job has
# ended may still go then. Everything else needs the proof.
_osrc_files_clear() { # <path> [optional]
  local rc=0
  _osrc_lsof_busy "$1" || rc=$?
  [ "$rc" = 1 ] || { [ "${2:-}" = optional ] && [ "$rc" = 2 ] && ! have lsof; }
}

_osrc_drop_branch() {
  local root
  root="$(cd "$1" && pwd -P)" || return 1
  _osrc_cleanup_guard holds "$root/.outsourcerer/worktrees/$4" || return 1
  ! _osrc_branch_checked_out "$root" "$2" &&
    git -C "$root" update-ref -d "refs/heads/$2" "$3" >/dev/null 2>&1
}

_osrc_branch_merged() {
  local repo="$1" br="$2" tip refs=refs/remotes rows ref remote answer target name head ssh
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
      refs/remotes/*/"$br") remote="${ref#refs/remotes/}"; own=("${remote%/"$br"}"$'\t'"$br" ${own[@]+"${own[@]}"}) ;;   # its own name is asked first
      refs/remotes/*)
        ref="${ref#refs/remotes/}"; remote="${ref%%/*}"; name="${ref#*/}"
        case "$name" in main|master) return 0 ;; esac
        head="$(git -C "$repo" symbolic-ref -q "refs/remotes/$remote/HEAD" 2>/dev/null)"
        [ "$head" != "refs/remotes/$ref" ] || return 0
        own+=("$remote"$'\t'"$name") ;;
      refs/heads/*|refs/tags/*) [ "${3:-}" != --any-ref ] || return 0 ;;
    esac
  done <<<"$rows"
  # A tracking ref can outlive the branch it followed. Ask the remote what it holds now, a few at most.
  ssh="${GIT_SSH_COMMAND:-$(git -C "$repo" config core.sshCommand 2>/dev/null)}"; ssh="${ssh:-ssh} -oBatchMode=yes"
  for ref in ${own[@]+"${own[@]:0:3}"}; do
    remote="${ref%%$'\t'*}"; name="${ref#*$'\t'}"
    git -C "$repo" remote get-url -- "$remote" >/dev/null 2>&1 || continue
    answer="$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$ssh" _timeout "${OSRC_CLEANUP_GH_TIMEOUT:-15}" \
      git -C "$repo" ls-remote --exit-code --refs -- "$remote" "refs/heads/$name" </dev/null)" || continue
    [ "${answer#*$'\t'}" = "refs/heads/$name" ] || continue
    git -C "$repo" merge-base --is-ancestor "$tip" "${answer%%$'\t'*}" 2>/dev/null && return 0
  done
  if have gh 2>/dev/null; then
    answer="$(_timeout "${OSRC_CLEANUP_GH_TIMEOUT:-15}" bash -c 'cd "$1" && gh pr list --head "$2" --state merged \
      --json headRefOid --jq ".[].headRefOid" 2>/dev/null' _ "$repo" "$br")" || return 1
    grep -qxF "$tip" <<<"$answer" && return 0
  fi
  return 1
}
