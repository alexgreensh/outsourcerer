# Commit a finished lane's leftover edits only inside its registered job checkout.
_osrc_harness_commit() (
  local wt job="$2" record repo dir scratch lock path rc
  wt="$(cd "$1" && pwd -P)" || return 1
  case "$job" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  # A resumed job works in the original job's checkout, so that job's record vouches for it.
  if type _cap_owner >/dev/null 2>&1; then job="$(_cap_owner "$job")" || return 1; fi
  record="${OSRC_JOBS:?}/$job/worktree.json"
  repo="${wt%/.outsourcerer/worktrees/*}"
  [ "$wt" = "$repo/.outsourcerer/worktrees/$job" ] || return 1
  local registered gitdir top common
  registered="$(jq -er --arg branch "outsourcerer/$job" 'select(.branch==$branch) | .path' "$record")" || return 1
  [ "$(cd "$registered" && pwd -P)" = "$wt" ] || return 1
  # A linked parent has a .git file, so ask git where the shared directory is (asked of the parent, never the job).
  common="$(cd "$repo" && cd "$(git rev-parse --git-common-dir)" && pwd -P)" || return 1
  dir="$common/worktrees/$job"
  gitdir="$(git -C "$wt" rev-parse --absolute-git-dir)" || return 1
  top="$(git -C "$wt" rev-parse --show-toplevel)" || return 1
  [ "$(cd "$gitdir" && pwd -P)" = "$dir" ] &&
    [ "$(cd "$top" && pwd -P)" = "$wt" ] &&
    [ "$(cat "$dir/gitdir")" = "$top/.git" ] &&
    [ "$(cd "$dir/$(cat "$dir/commondir")" && pwd -P)" = "$common" ] &&
    [ "$(git -C "$wt" symbolic-ref -q HEAD)" = "refs/heads/outsourcerer/$job" ] || return 1

  export GIT_DIR="$dir" GIT_WORK_TREE="$wt"
  scratch="$(mktemp -d "$dir/harness.XXXXXXXX")" || return 1
  trap 'rm -rf "$scratch"' EXIT
  mkdir "$scratch/hooks" || return 1
  # The scan invokes git too. Disable checkout-configured hooks throughout.
  git() { command git -c core.hooksPath="$scratch/hooks" "$@"; }
  lock="$dir/index.lock"
  (set -C; : > "$lock") 2>/dev/null || return 1
  trap 'rm -f "$lock"; rm -rf "$scratch"' EXIT
  export GIT_INDEX_FILE="$scratch/index"
  cp "$dir/index" "$GIT_INDEX_FILE" && git -C "$wt" add -A || return 1
  git -C "$wt" diff --cached --no-renames --name-only --diff-filter=ACMRT -z > "$scratch/paths" || return 1
  while IFS= read -r -d '' path; do
    case "${path##*/}" in
      *.example|*.sample|*.template|*.dist|example.env|sample.env|*.example.env) ;;
      .env|.env.*|*.env|.envrc|.npmrc|.yarnrc.yml|.netrc|_netrc|.pypirc|.git-credentials|.htpasswd) return 1 ;;
      credentials|credentials.json|token.json|secrets.json|secrets.yml|secrets.yaml|client_secret*.json|service-account*.json|kubeconfig) return 1 ;;
      id_rsa|id_ed25519|id_ecdsa|id_dsa|*.pem|*.key|*.p12|*.pfx|*.jks|*.keystore) return 1 ;;
    esac
  done < "$scratch/paths"
  git -C "$wt" diff --cached --text --no-ext-diff --no-textconv --no-color > "$scratch/diff" || return 1
  rc=0; grep -Eq "$OSRC_SECRET_ADDED_ERE" "$scratch/diff" || rc=$?
  [ "$rc" = 1 ] || return 1
  cp "$GIT_INDEX_FILE" "$lock" || return 1
  git -C "$wt" -c commit.gpgsign=false -c user.name="${OSRC_COMMIT_NAME:-outsourcerer}" -c user.email="${OSRC_COMMIT_EMAIL:-outsourcerer@localhost}" \
    commit -qm "lane $job: work left uncommitted by its sandbox" || return 1
  # Capture the edge while the checkout index is still locked. A resumed attempt
  # owns this commit even when the checkout belongs to an earlier job.
  local jd="$OSRC_JOBS/$2" receipt
  if receipt="$(mktemp "$jd/.harness-commit.XXXXXXXX")"; then
    git -C "$wt" log -1 --format='%P %H' HEAD > "$receipt" &&
      mv "$receipt" "$jd/harness-commit" || rm -f "$receipt"
  fi
  mv "$lock" "$dir/index" || return 1
  trap 'rm -rf "$scratch"' EXIT
)
