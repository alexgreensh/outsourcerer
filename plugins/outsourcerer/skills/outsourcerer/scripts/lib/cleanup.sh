#!/usr/bin/env bash
# lib/cleanup.sh -- manifest-scoped cleanup of Outsourcerer's own leftovers, plus
# cmd_cleanup/cmd_gc (moved here verbatim from outsourcerer.sh for the size ratchet).
# Sourced by outsourcerer.sh; defines functions only, runs nothing at load time.
#
# Manifest: every durable thing Outsourcerer creates gets one line in
# $OSRC_HOME/created.jsonl: {"path","kind","session","repo","ts"}. `cleanup` with no
# target is a DRY RUN over the manifest: each item gets its size and a verdict,
# SAFE or ASK(with reason). `cleanup --apply` deletes SAFE items only and logs each
# deletion to $OSRC_HOME/cleanup.log. `cleanup --ack` records that the user has seen
# the current ASK list, which unblocks the launch floor (never the critical floor). `cleanup <job-id|fanout-gid>
# [--force]` keeps its old meaning: remove that target's git worktree(s).
#
# SAFE requires ALL of: owning session done or gone, older than 1h, no process has a
# file open under it, path under the manifest's recorded root. Worktrees and branches
# additionally need a clean git status (a git status that fails is ASK) and their tip
# preserved: a remote-tracking ref holds it, or a MERGED PR's head is that exact tip. A
# local branch or tag does not count (it can be deleted the same way). Anything failing a
# check is ASK, shown, never deleted.

# ---- manifest recording -------------------------------------------------------

# _osrc_created_record <path> <kind> <session> <repo> -> append one manifest line.
# Best-effort: never fails a launch. kind: job|worktree|branch|autodetach|fanout|loop|
# isolated|tmp. session = the outsourcerer target id that created it (job id, tmux
# session name, fanout gid, loop id) so cleanup can ask "is the owner done or gone".
_osrc_created_record() {
  local p="$1" k="$2" s="$3" r="${4:-}"
  [ -n "$p" ] || return 0
  case "$p" in *$'\n'*|*$'\r'*) return 0 ;; esac
  _osrc_cleanup_guard record "$p" "$k" "$s" "$r" || echo "cleanup: could not record $p" >&2
  return 0
}

# ---- shared helpers -------------------------------------------------------------
_osrc_cl_root() { printf '%s/cleanup' "$OSRC_HOME"; }
_osrc_cl_state() { printf '%s/cleanup/state.json' "$OSRC_HOME"; }
_osrc_cl_ack() { printf '%s/cleanup/ask-ack' "$OSRC_HOME"; }
_osrc_cl_log() { printf '%s/cleanup.log' "$OSRC_HOME"; }

# _osrc_wt_remove <repo> <worktree> <who> [caches] [identity] [minimum age] [proven tip]
# The one way cleanup and reclaim delete a worktree. `git worktree remove` (never --force) still
# deletes IGNORED files, so the untracked and ignored list is re-read here, just before it. Any
# entry keeps the worktree. With "caches" (typed `cleanup --apply`), files inside a top-level
# node_modules/.venv/__pycache__ are allowed unless secret-shaped (.env*, keys), case-folded.
# A tracked file hidden by skip-worktree or assume-unchanged keeps it too. The removal is
# logged before it runs (no log line, no removal) and its outcome after.
# _osrc_wt_kept_files <worktree> [caches] -> prints the untracked/ignored entries removal would
# delete and the mode does not allow; rc 2 when git cannot list them (callers keep the worktree).
_osrc_wt_kept_files() {
  local st f b
  if [ "${2:-}" = caches ] && { [ -d "$1/.venv" ] || [ -d "$1/node_modules" ] || [ -d "$1/__pycache__" ]; }; then
    _osrc_path_newest_mtime "$1" >/dev/null || { printf 'protected or unreadable cache\n'; return; }
  fi
  st="$(git -C "$1" status --porcelain --ignored --untracked-files=all 2>/dev/null)" || return 2
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "${2:-}" = caches ]; then
      case "$f" in '!! node_modules/'?*|'!! .venv/'?*|'!! __pycache__/'?*)
        b="$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')"   # .ENV is .env on a case-insensitive disk
        case "$b" in .env|.env.*|*.env|.envrc|.npmrc|.netrc|.pypirc|credentials|secrets.json|*.sqlite*|*.db|id_rsa|id_dsa|id_ed25519|id_ecdsa|*.pem|*.key|*.p12|*.pfx|*.jks) ;; *) continue ;; esac ;;
      esac
    fi
    printf '%s\n' "${f#?? }"
  done <<<"$st"
}
_osrc_wt_remove() {
  local st f log token="${5:-}" age="${6:-0}"; log="$(_osrc_cl_log)"
  [ -n "$token" ] || token="$(_osrc_cleanup_guard pin "$2")" || return 2
  st="$(_osrc_wt_kept_files "$2" "${4:-}")" || return 2
  [ -z "$st" ] || return 2
  # Tracked files marked skip-worktree (S) or assume-unchanged (lowercase tag) hide their edits
  # from status. One on disk whose content differs from the index keeps the worktree (a sparse
  # checkout's absent S files do not); a name git had to quote cannot be checked, so it keeps it.
  st="$(git -C "$2" -c core.quotePath=false ls-files -v 2>/dev/null)" || return 2
  st="$(sed -n 's/^[Shmrcks] //p' <<<"$st")"
  while IFS= read -r f; do
    case "$f" in '') continue ;; '"'*) return 2 ;; esac
    [ -e "$2/$f" ] || [ -L "$2/$f" ] || continue
    [ "$(git -C "$2" hash-object -- "$f" 2>/dev/null)" = "$(git -C "$2" rev-parse -q --verify ":$f" 2>/dev/null)" ] || return 2
  done <<<"$st"
  _osrc_cleanup_guard worktree "$2" "$token" "$age" || return 2
  if [ -n "${7:-}" ]; then
    [ "$(git -C "$2" rev-parse -q --verify HEAD 2>/dev/null)" = "$7" ] || return 2
    git -C "$2" symbolic-ref -q HEAD >/dev/null 2>&1 || return 2
  fi
  [ "$3" != sweep-preview ] || return 0
  printf '%s\tremoving-worktree\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "$2" 2>/dev/null >> "$log" || return 1
  if [ ! -L "$2" ] && git -C "$1" worktree remove "$2" >/dev/null 2>&1; then
    printf '%s\tremoved-worktree\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "$2" 2>/dev/null >> "$log"; return 0
  fi
  printf '%s\tFAILED-worktree\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "$2" 2>/dev/null >> "$log"; return 1
}

# _osrc_free_kb -> available KB on the filesystem holding OSRC_HOME (df -P columns).
_osrc_free_kb() {
  df -kP "$OSRC_HOME" 2>/dev/null | awk 'NR==2 {print $4}'
}

# _osrc_owner_state <id> -> live|idle|done|gone|ask. done/gone mean the owner record
# can go. Remote lanes defer to osrc_remote_state when L2's module is loaded; session
# done-contracts defer to osrc_done_state when L6's module is loaded.
_osrc_owner_state() {
  local id="$1" st
  if [ -d "$OSRC_JOBS/$id/.resume.claim" ] || [ -f "$OSRC_JOBS/$id/worktree-owner" ]; then
    _cap_cleanup_owner "$id" >/dev/null || { printf ask; return; }
  fi
  if [ -L "$OSRC_JOBS/$id" ] || [ -L "$OSRC_JOBS/$id/worktree.json" ]; then printf ask; return; fi
  _osrc_foreground_owner "$id" && return 0
  if [ -f "$OSRC_HOME/remote/$id.json" ]; then
    if type osrc_remote_state >/dev/null 2>&1; then
      st="$(osrc_remote_state "$id" 2>/dev/null)"
      case "$st" in live|ready) printf 'live' ;; done|failed) printf 'done' ;; gone) printf 'gone' ;; *) printf 'ask' ;; esac
      return 0
    fi
    # Fallback without L2: derive the same verdict from the lane json fields.
    if [ "$(jq -r '.branch_deleted // false' "$OSRC_HOME/remote/$id.json" 2>/dev/null)" = "true" ]; then printf 'failed'; return 0; fi
    if [ "$(jq -r '.head_ready // false' "$OSRC_HOME/remote/$id.json" 2>/dev/null)" = "true" ]; then printf 'done'; return 0; fi
    printf 'live'; return 0
  fi
  if type osrc_done_state >/dev/null 2>&1; then
    st="$(osrc_done_state "$id" 2>/dev/null)"
    case "$st" in
      done*) printf 'done'; return 0 ;;
      not-done|error*) printf 'ask'; return 0 ;;
    esac
  fi
  if type _owned_live_state >/dev/null 2>&1; then
    _owned_live_state "$id" 2>/dev/null
    return 0
  fi
  printf 'ask'
}

# _osrc_owner_known <id> -> 0 when ANY record of the owner exists. An owner with
# no record at all outlived (or never had) its maker: ASK, never gone.
_osrc_owner_known() {
  [ -d "$OSRC_JOBS/$1" ] || [ -d "$OSRC_HOME/loops/$1" ] \
    || [ -d "$OSRC_HOME/fanout/$1" ] || [ -d "$OSRC_HOME/isolated/$1" ] \
    || [ -f "$OSRC_HOME/remote/$1.json" ] \
    || [ -e "$OSRC_HOME/autodetach/$1.log" ] || [ -e "$OSRC_HOME/autodetach/$1.rc" ] \
    || ls -d "$OSRC_HOME/owners"/*/"$1" >/dev/null 2>&1
}

# _osrc_job_collected <id> -> 0 when nothing still points at the job's result:
# no owner record (the stop-guard reaps it only once the owner's turn ends with
# the result delivered) and no running wait/fanout wait covers it.
_osrc_job_collected() {
  ls -d "$OSRC_HOME/owners"/*/"$1" >/dev/null 2>&1 && return 1
  local w; w="$(_waited_ids 2>/dev/null)"   # captured: an early grep -q match SIGPIPEs the writer (pipefail)
  grep -qxF -- "$1" <<<"$w" && return 1
  return 0
}

# _osrc_lsof_busy <path> -> 0 busy, 1 clear, 2 cannot-verify (caller treats as ASK).
# macOS lsof returns 1 even when it lists files, so the exit code is useless: the
# listing itself is the signal (empty stdout = nothing open, any row = busy).
# Directories use `lsof +D`; plain files `lsof --` (lsof +D on a file only warns).
# -w drops the notes about unrelated mounts that lsof prints on many Linux machines. Errors block removal. "Clear" needs proof that lsof ran to the end: the
# wrapped command prints a sentinel line with lsof's rc after it, and the capture must
# end with it. _timeout's own rc cannot tell (it returns 1 when it cannot even make its
# capture file, e.g. a full or unwritable OSRC_HOME), so no sentinel = cannot verify.
_osrc_lsof_busy() {
  have lsof 2>/dev/null || return 2
  local out flag=--
  [ -d "$1" ] && flag=+D
  out="$(_timeout "${OSRC_CLEANUP_LSOF_TIMEOUT:-25}" bash -c 'lsof -w "$1" "$2" 2>&1; echo "__osrc_lsof_rc=$?"' _ "$flag" "$1")" || return 2
  case "${out##*$'\n'}" in __osrc_lsof_rc=0|__osrc_lsof_rc=1) : ;; *) return 2 ;; esac
  case "$out" in *$'\n'*) return 0 ;; esac   # any row before the sentinel = busy
  return 1
}

# _osrc_branch_checked_out <repo> <branch> -> 0 when a worktree still has it checked out.
# Captured first: under pipefail an early grep -q match SIGPIPEs git and reads as "not checked out".
# A listing git cannot produce counts as checked out (the caller then keeps the branch).
_osrc_branch_checked_out() {
  local l; l="$(git -C "$1" worktree list --porcelain 2>/dev/null)" || return 0
  grep -qxF -- "branch refs/heads/$2" <<<"$l"
}

# _osrc_cleanup_verdict <manifest-json> -> prints "VERDICT<TAB>reason"
# VERDICT in SAFE|ASK|GONE.
_osrc_cleanup_verdict() {
  local item="$1" path kind sess repo ts rp root pp newest now st why home
  path="$(jq -r '.path // ""' <<<"$item")"
  kind="$(jq -r '.kind // ""' <<<"$item")"
  sess="$(jq -r '.session // ""' <<<"$item")"
  repo="$(jq -r '.repo // ""' <<<"$item")"
  [ -n "$path" ] && [ -n "$kind" ] || { printf 'ASK\tmalformed manifest line\n'; return 0; }

  if [ "$kind" = "branch" ]; then
    [ -n "$repo" ] && git -C "$repo" rev-parse --verify "refs/heads/$path" >/dev/null 2>&1 \
      || { printf 'GONE\tbranch absent\n'; return 0; }
  else
    [ -e "$path" ] || [ -L "$path" ] || { printf 'GONE\tpath absent\n'; return 0; }
    [ ! -L "$path" ] || { printf 'ASK\tlinked target\n'; return 0; }
  fi

  # A manifest line must LOOK like what its kind makes before anything else is
  # trusted (review finding 5): per-kind shape, and '..' never in a real record.
  case "$path" in *..*) printf 'ASK\tpath contains ..\n'; return 0 ;; esac
  # Root containment: worktrees/branches are repo-scoped; every other kind lives under
  # $OSRC_HOME (jobs, fanout, loops, autodetach, isolated, tmp), so that is their root.
  # Every comparison below is between resolved paths: an OSRC_HOME under a symlink (/tmp, /var on
  # macOS, a linked /home) must match the realpath of the items it holds.
  home="$(_osrc_realpath "$OSRC_HOME" 2>/dev/null)" || { printf 'ASK\tOSRC_HOME not resolvable\n'; return 0; }
  case "$kind" in worktree|branch) root="$repo" ;; *) root="$home" ;; esac
  [ -n "$root" ] || { printf 'ASK\tno recorded root\n'; return 0; }
  rp="$(_osrc_realpath "$root" 2>/dev/null)" || { printf 'ASK\trecorded root not resolvable\n'; return 0; }

  if [ "$kind" = "branch" ]; then
    case "$path" in ''|.*|*..*|*[!A-Za-z0-9._/-]*|-*|*//*) printf 'ASK\tbad branch name\n'; return 0 ;; esac
  else
    pp="$(_osrc_realpath "$path" 2>/dev/null)" || { printf 'ASK\tpath not resolvable\n'; return 0; }
    case "$pp" in "$rp"/*) : ;; *) printf 'ASK\tpath outside recorded root\n'; return 0 ;; esac
    case "$pp" in
      "$rp"|"$home"|"$HOME"|"$(_osrc_realpath "$HOME" 2>/dev/null)"|"/") printf 'ASK\trefusing protected root\n'; return 0 ;;
    esac
    case "${pp##*/}" in
      node_modules|.venv|venv|store|state|.env|.git|.outsourcerer) printf 'ASK\tload-bearing path\n'; return 0 ;;
    esac
    case "$kind" in
      job)        case "$pp" in "$home"/jobs/"$sess") : ;; *) printf 'ASK\tnot the shape of a job dir\n'; return 0 ;; esac ;;
      loop)       case "$pp" in "$home"/loops/"$sess") : ;; *) printf 'ASK\tnot the shape of a loop dir\n'; return 0 ;; esac ;;
      fanout)     case "$pp" in "$home"/fanout/"$sess") : ;; *) printf 'ASK\tnot the shape of a fanout dir\n'; return 0 ;; esac ;;
      isolated)   case "$pp" in "$home"/isolated/"$sess") : ;; *) printf 'ASK\tnot the shape of an isolated dir\n'; return 0 ;; esac ;;
      autodetach) case "$pp" in "$home"/autodetach/"$sess".log|"$home"/autodetach/"$sess".rc) : ;; *) printf 'ASK\tnot the shape of an autodetach file\n'; return 0 ;; esac ;;
      worktree)   case "$pp" in "$rp"/.outsourcerer/worktrees/"$sess") : ;; *) printf 'ASK\tnot the shape of a worktree\n'; return 0 ;; esac ;;
      tmp)        case "$pp" in "$home"/tmp/?*) : ;; *) printf 'ASK\tnot the shape of a tmp path\n'; return 0 ;; esac ;;
      *)          printf 'ASK\tunknown kind %s\n' "$kind"; return 0 ;;
    esac
  fi

  # Owning session done or gone; 'gone' still needs a record to have existed.
  st="$(_osrc_owner_state "$sess")"
  case "$st" in
    done) : ;;
    gone) _osrc_owner_known "$sess" \
        || { printf 'ASK\towner %s has no record at all\n' "$sess"; return 0; } ;;
    ask) printf 'ASK\towner state undecidable\n'; return 0 ;;
    *) printf 'ASK\towner %s still %s\n' "$sess" "$st"; return 0 ;;
  esac

  if [ "$kind" != "branch" ]; then
    newest="$(_osrc_path_newest_mtime "$pp")"
    now="$(date +%s)"
    case "$newest" in ''|*[!0-9]*|0) printf 'ASK\tcannot read modification time\n'; return 0 ;; esac
    [ $(( now - newest )) -ge "${OSRC_CLEANUP_MIN_AGE:-3600}" ] \
      || { printf 'ASK\tyounger than 1h\n'; return 0; }
    _osrc_lsof_busy "$pp"; local lrc=$?
    case "$lrc" in
      1) : ;;
      0) printf 'ASK\tfiles open under it\n'; return 0 ;;
      *) printf 'ASK\topen-file check could not verify\n'; return 0 ;;
    esac
  fi

  # A job/loop/isolated dir holds its worktree's receipt (worktree.json): deleting it first would
  # leave that worktree ASK forever ("no record") and `cleanup <id>` blind. Kept until it is gone.
  case "$kind" in job|loop|isolated)
    if [ -e "$pp/worktree.json" ]; then
      local rw; rw="$(jq -r '.path // ""' "$pp/worktree.json" 2>/dev/null)" || { printf 'ASK\tworktree receipt unreadable\n'; return 0; }
      [ -n "$rw" ] && { [ -e "$rw" ] || [ -L "$rw" ]; } && { printf 'ASK\tits worktree %s is still there (this dir holds its receipt)\n' "$rw"; return 0; }
    fi ;;
  esac
  case "$kind" in
    job)
      # A job dir is the lane's evidence. SAFE only when it finished clean AND its
      # result was collected, or it is past the same 3-day TTL gc uses; a blocked
      # or failed dir keeps its evidence until then (review finding 4).
      local jstat; ! _osrc_strays_hold "$pp" || { printf 'ASK\tsomething it started may still be running (cancel %s --strays)\n' "$sess"; return 0; }
      jstat="$(_reconcile_status "$sess" 2>/dev/null || printf '?')"
      case "$jstat" in
        # 'done?' means finished-but-unverified: it keeps evidence like any
        # other non-clean status until the TTL, never cleans up early (B4).
        done)
          _osrc_job_collected "$sess" \
            || { printf 'ASK\tjob done but result not collected\n'; return 0; } ;;
        *) [ $(( now - newest )) -ge "${OSRC_CLEANUP_JOB_TTL:-259200}" ] \
             || { printf 'ASK\tjob status %s — evidence kept for 3d\n' "${jstat:-?}"; return 0; } ;;
      esac
      ;;
    worktree)
      [ -d "$pp" ] || { printf 'ASK\tworktree path is not a directory\n'; return 0; }
      # --untracked-files=all beats a repo's status.showUntrackedFiles=no:
      # hidden untracked files must still read as uncommitted changes (review B1).
      local gst
      gst="$(git -C "$pp" status --porcelain --untracked-files=all 2>/dev/null)" \
        || { printf 'ASK\tgit status failed in the worktree\n'; return 0; }
      [ -z "$gst" ] || { printf 'ASK\tworktree has uncommitted changes\n'; return 0; }
      # Ignored files are invisible to the check above: a .env or a gitignored
      # deliverable would die with a "clean" worktree. Disposable caches only;
      # .env* and anything else is ASK, named (review finding 1). This call uses
      # --untracked-files=normal, not =all: it still overrides a user's
      # showUntrackedFiles=no but keeps ignored dirs collapsed to '!! dir/', so
      # an allowlisted cache like node_modules/ matches whole (finding 1, r3).
      local ig ifile igbad=""
      ig="$(git -C "$pp" status --porcelain --ignored --untracked-files=normal 2>/dev/null)" \
        || { printf 'ASK\tgit status failed in the worktree\n'; return 0; }
      ig="$(printf '%s\n' "$ig" | sed -n 's/^!! //p')"
      if [ -n "$ig" ]; then
        while IFS= read -r ifile; do
          [ -n "$ifile" ] || continue
          case "${ifile%/}" in
            # Only pure dependency caches are disposable. dist/build/target
            # can hold the lane's actual deliverable (review B3).
            node_modules|.venv|__pycache__) : ;;
            *) local lbl="${ifile%/}"
               # A collapsed '!! dir/' entry names the folder but not what is
               # in it; expand a few contents so the ASK reason shows what
               # would be lost (r4 smaller).
               case "$ifile" in
                 */) local ex
                     ex="$(git -C "$pp" status --porcelain --ignored --untracked-files=all 2>/dev/null \
                       | awk -v d="!! $ifile" 'index($0,d)==1 { sub(d,""); print }' \
                       | head -3 | paste -sd', ' -)"
                     [ -n "$ex" ] && lbl="$lbl ($ex)" ;;
               esac
               igbad="${igbad:+$igbad, }$lbl" ;;
          esac
        done <<<"$ig"
        [ -z "$igbad" ] || { printf 'ASK\tignored files in worktree: %s\n' "$igbad"; return 0; }
      fi
      local wj br
      wj="$OSRC_JOBS/$sess/worktree.json"; [ -f "$wj" ] || wj="$OSRC_HOME/loops/$sess/worktree.json"
      br="$(jq -r '.branch // ""' "$wj" 2>/dev/null)"
      [ -n "$br" ] || br="$(git -C "$pp" rev-parse --abbrev-ref HEAD 2>/dev/null)"
      [ -n "$br" ] && [ "$br" != "HEAD" ] || { printf 'ASK\tcannot determine worktree branch\n'; return 0; }
      [ "$(git -C "$pp" symbolic-ref -q HEAD 2>/dev/null)" = "refs/heads/$br" ] \
        || { printf 'ASK\tworktree HEAD is not on branch %s (detached commits would be lost)\n' "$br"; return 0; }
      _osrc_branch_merged "$repo" "$br" "" "${2:-}" \
        || { printf 'ASK\tbranch %s: no remote holds its commits and no merged PR has its tip\n' "$br"; return 0; }
      ;;
    branch)
      _osrc_branch_checked_out "$repo" "$path" \
        && { printf 'ASK\tbranch still checked out in a worktree\n'; return 0; }
      _osrc_branch_merged "$repo" "$path" "" "${2:-}" \
        || { printf 'ASK\tno remote holds its commits and no merged PR has its tip\n'; return 0; }
      ;;
    loop)
      [ "$(cat "$pp/state" 2>/dev/null)" = success ] && _osrc_job_collected "$sess" \
        || { printf 'ASK\tloop still resumable or result not collected\n'; return 0; } ;;
    autodetach)
      # Same evidence rule as jobs (review B2). The .rc marker holds the pane's
      # exit code; only a 0 exit is a clean finish. A missing marker means the
      # run never finished reporting — that log is evidence, not trash.
      local arc
      [ -f "$OSRC_HOME/autodetach/$sess.rc" ] \
        && arc="$(tr -dc '0-9' < "$OSRC_HOME/autodetach/$sess.rc")" || arc=""
      case "$arc" in
        0)
          _osrc_job_collected "$sess" \
            || { printf 'ASK\tautodetach exited 0 but result not collected\n'; return 0; } ;;
        *) [ $(( now - newest )) -ge "${OSRC_CLEANUP_JOB_TTL:-259200}" ] \
             || { printf 'ASK\tautodetach exit %s — evidence kept for 3d\n' "${arc:-none}"; return 0; } ;;
      esac
      ;;
  esac
  if [ "$kind" = branch ]; then pp="$rp/.outsourcerer/worktrees/$sess"; fi
  local hold
  hold="$(_osrc_cleanup_guard holds "$pp" 2>&1)" || { printf 'ASK\t%s\n' "${hold:-cannot verify holds}"; return 0; }
  printf 'SAFE\t\n'
}

# ---- scan ---------------------------------------------------------------------

# _osrc_cleanup_items -> one JSON object per manifest line (deduped, last record wins,
# with verdict+why). Args: [--no-size] skips du.
_osrc_cleanup_items() {
  have jq 2>/dev/null || return 1
  local mf="$OSRC_HOME/created.jsonl" nosize=0 line item verdict why ksize rc=0 grouped out pp du_out parsed bad="" n=0
  [ "${1:-}" = "--no-size" ] && nosize=1
  [ -f "$mf" ] || return 0
  # Read in this shell (no pipeline subshell) so a failure on any item reaches the caller:
  # a partial list must never look like a complete one. When the fast parse does not yield one
  # object per non-blank line (a malformed line; some jq builds stop there), parse line by line
  # without try/catch: the bad lines become one ASK item that names them, never a silent skip.
  parsed="$(jq -cR 'fromjson? | objects' "$mf" 2>/dev/null)" || parsed=""
  if [ "$(printf '%s' "$parsed" | grep -c .)" != "$(grep -c '[^[:space:]]' "$mf" 2>/dev/null)" ]; then
    parsed=""
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n+1)); case "$line" in *[![:space:]]*) : ;; *) continue ;; esac
      if item="$(jq -ce 'objects' <<<"$line" 2>/dev/null)"; then parsed="$parsed$item"$'\n'; else bad="${bad:+$bad,}$n"; fi
    done < "$mf"
  fi
  grouped="$(printf '%s' "$parsed" | jq -cs 'group_by((.path|tostring) + "" + (.kind|tostring)) | map(last) | .[]' 2>/dev/null)" || return 1
  [ -z "$bad" ] || jq -cn --arg p "$mf (line $bad)" '{path:$p, kind:"manifest", session:"", repo:"", verdict:"ASK",
    why:"malformed manifest line: not read, so nothing it records is deleted; fix or remove the line", size_kb:null}' || rc=1
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    verdict="$(_osrc_cleanup_verdict "$item")" || { rc=1; continue; }
    why="${verdict#*$'\t'}"; verdict="${verdict%%$'\t'*}"
    ksize=""
    if [ "$nosize" = 0 ] && [ "$verdict" != "GONE" ]; then
      pp="$(jq -r '.path' <<<"$item")"
      if [ -d "$pp" ]; then
        du_out="$(_timeout "${OSRC_CLEANUP_DU_TIMEOUT:-30}" du -sk "$pp" 2>/dev/null | awk '{print $1}')"
        case "$du_out" in ''|*[!0-9]*) du_out="" ;; esac
        ksize="$du_out"
      fi
    fi
    out="$(jq -cn --argjson m "$item" --arg v "$verdict" --arg w "$why" --arg k "$ksize" \
      '$m + {verdict:$v, why:$w, size_kb:(if $k=="" then null else ($k|tonumber) end)}')" || { rc=1; continue; }
    printf '%s\n' "$out"
  done <<<"$grouped"
  return "$rc"
}

# _osrc_cleanup_ask_hash <items-json-lines> -> cksum of the sorted ASK path+kind
# list. THE single definition: the state file, --ack, the tick and the disk gate
# must agree on what "the current ASK list" hashes to, or an ack can silently
# stop matching the live list (issue #86).
_osrc_cleanup_ask_hash() {
  printf '%s' "$1" | jq -s '[.[]|select(.verdict=="ASK")|.path+""+.kind]|sort|join("\n")' 2>/dev/null | cksum | awk '{print $1}'
}

# _osrc_cleanup_state_write <items-json-lines> -> state.json for the disk gate.
_osrc_cleanup_state_write() {
  local items="$1" free_kb free_gb ask_hash n_safe n_ask
  have jq 2>/dev/null || return 1
  free_kb="$(_osrc_free_kb)"; case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
  free_gb=$(( free_kb / 1048576 ))
  n_safe="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="SAFE")]|length' 2>/dev/null)"; n_safe="${n_safe:-0}"
  n_ask="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)"; n_ask="${n_ask:-0}"
  ask_hash="$(_osrc_cleanup_ask_hash "$items")"
  mkdir -p "$(_osrc_cl_root)" 2>/dev/null || return 1
  jq -cn --argjson ts "$(date +%s)" --argjson fg "$free_gb" --argjson t "$n_safe" --argjson a "$n_ask" --arg h "$ask_hash" \
    '{ts:$ts, free_gb:$fg, safe:$t, ask:$a, ask_hash:$h}' > "$(_osrc_cl_state).tmp.$$" 2>/dev/null \
    && mv -f "$(_osrc_cl_state).tmp.$$" "$(_osrc_cl_state)" || { rm -f "$(_osrc_cl_state).tmp.$$"; return 1; }
}

# ---- user-facing commands -------------------------------------------------------

# Remote lane branches: never deleted here (the remote is the user's); offered with the exact command,
# and only for a finished lane whose work is merged or rejected (BLOCK): a live lane's branches are never offered.
# A cloud session may push only to its own claude/<id>-<suffix> branch: the followed .poll_branch is offered.
_osrc_cleanup_remote_branches() {
  local f id url br names head
  for f in "$OSRC_HOME"/remote/*.json; do
    [ -f "$f" ] || continue
    id="$(basename "$f" .json)"; br="$(jq -r '.branch // ""' "$f" 2>/dev/null)"; [ -n "$br" ] || continue
    case "$(osrc_remote_state "$id" 2>/dev/null)" in done|failed) ;; *) continue ;; esac
    [ "$(jq -r '.branch_deleted' "$f")" != true ] || continue; head="$(jq -r '.head // ""' "$f")"   # gone: nothing to delete
    [ "$(_osrc_review_verdict_for "$id" "$head" 2>/dev/null)" = BLOCK ] || _osrc_review_item_closed_merged "$id" "$head" 2>/dev/null || continue
    names="$(jq -r '.poll_branch // .branch' "$f")"   # the branch the lane actually pushed: a missing target fails the whole push
    url="$(jq -r 'if .transport=="gh" then "https://github.com/" + .url + ".git" else .url end' "$f" 2>/dev/null)"
    echo "  OFFER  remote branches of lane $id (yours to delete): git push $(_osrc_q "$url") --delete $(_osrc_q "$names")"
  done
}

# _osrc_cleanup_verify_clones [--apply]: a cloud lane's done check clones its branch into
# $OSRC_HOME/cloud/<id>.verify.git (about 70 MB) and rebuilds it on every check, so a clone whose lane
# is no longer tracked ($OSRC_HOME/remote/<id>.json gone) is scratch nobody will read. Lists those
# clones; --apply removes them. Nothing else under $OSRC_HOME/cloud is touched.
_osrc_cleanup_verify_clones() {
  local d id n=0 token
  for d in "$OSRC_HOME"/cloud/*.verify.git; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    id="${d##*/}"; id="${id%.verify.git}"
    [ -n "$id" ] && [ ! -e "$OSRC_HOME/remote/$id.json" ] || continue
    n=$((n + 1))
    if [ "${1:-}" = --apply ]; then
      token="$(_osrc_cleanup_guard pin "$d")" || continue
      _osrc_files_clear "$d" && _osrc_cleanup_guard remove "$d" "$token" || continue
      [ -e "$d" ] || printf '%s\tremoved-verify-clone\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$d" >> "$(_osrc_cl_log)"
    else
      echo "  SAFE  verify clone of removed lane $id  $d"
    fi
  done
  [ "$n" = 0 ] || [ "${1:-}" = --apply ] || echo "[outsourcerer] $n unused verify clone(s) delete with: $0 cleanup --apply"
  return 0
}

_osrc_cleanup_dryrun() {
  have jq 2>/dev/null || die "cleanup needs jq"
  local mf="$OSRC_HOME/created.jsonl" items n_safe n_ask n_gone
  _osrc_cleanup_verify_clones; _osrc_strays_all
  if [ ! -f "$mf" ]; then
    echo "[outsourcerer] cleanup: no manifest yet ($mf). Nothing Outsourcerer-created is recorded."
    _osrc_cleanup_remote_branches
    return 0
  fi
  local scan=0; items="$(_osrc_cleanup_items)" || scan=1
  _osrc_cleanup_state_write "$items" || true
  n_safe="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="SAFE")]|length' 2>/dev/null)"; n_safe="${n_safe:-0}"
  n_ask="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)"; n_ask="${n_ask:-0}"
  n_gone="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="GONE")]|length' 2>/dev/null)"; n_gone="${n_gone:-0}"
  echo "[outsourcerer] cleanup (dry run) — free disk $(_osrc_disk_fmt_kb "$(_osrc_free_kb)"); $n_safe SAFE, $n_ask ASK, $n_gone already gone."
  printf '%s\n' "$items" | jq -r 'select(.verdict != "GONE")
    | "  " + .verdict + "  " + ((.size_kb // 0) | tostring) + "KB  " + (.kind // "?") + "  " + (.path // "?")
      + (if .why != "" then "  — " + .why else "" end)' 2>/dev/null
  [ "$n_gone" -gt 0 ] && echo "  ($n_gone manifest entries already gone; left in the log.)"
  echo "[outsourcerer] SAFE items delete with: $0 cleanup --apply"
  _osrc_cleanup_remote_branches
  [ "$n_ask" -gt 0 ] && echo "[outsourcerer] ASK items need your call; after reviewing: $0 cleanup --ack"
  [ "$scan" = 0 ] && return 0
  echo "[outsourcerer] cleanup: the scan did not finish (manifest $mf or one of its items could not be read), so this list may be incomplete; nothing was deleted." >&2
  return 1
}

_osrc_cleanup_apply() {
  _osrc_cleanup_locked _osrc_cleanup_apply_locked
}

_osrc_cleanup_apply_locked() {
  have jq 2>/dev/null || die "cleanup --apply needs jq"
  local mf="$OSRC_HOME/created.jsonl"
  _osrc_cleanup_verify_clones --apply
  [ -f "$mf" ] || { echo "[outsourcerer] cleanup: no manifest yet."; return 0; }
  local items item path kind repo sess deleted=0 failed=0
  # Order matters: a branch is only SAFE once its worktree is gone (checked-out check),
  # so worktrees delete before branches regardless of manifest order.
  items="$(have jq 2>/dev/null && _osrc_cleanup_items --no-size | jq -sc \
    'sort_by(if .kind=="worktree" then 0 elif .kind=="branch" then 2 else 1 end, .path) | .[]' 2>/dev/null)"
  [ -n "$items" ] || items="$(_osrc_cleanup_items --no-size)"
  _osrc_cleanup_state_write "$items" || true
  local log; log="$(_osrc_cl_log)"
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    # Re-verify EVERY item at delete time, not just scan-SAFE ones: the scan snapshot
    # may be seconds old (an owner can come back live, a file can open), and an ASK
    # can become SAFE mid-apply (a branch's worktree is removed earlier in this loop).
    # Doubt at delete = skip; only a fresh SAFE verdict deletes.
    local re_verdict token="" tip=""
    path="$(jq -r '.path' <<<"$item")"; kind="$(jq -r '.kind' <<<"$item")"
    repo="$(jq -r '.repo // ""' <<<"$item")"; sess="$(jq -r '.session // ""' <<<"$item")"
    if [ "$kind" = branch ]; then
      tip="$(git -C "$repo" rev-parse -q --verify "refs/heads/$path^{commit}" 2>/dev/null)" || continue
    else
      token="$(_osrc_cleanup_guard pin "$path" 2>/dev/null)" || continue
      if [ "$kind" = worktree ]; then
        tip="$(git -C "$path" rev-parse -q --verify HEAD 2>/dev/null)" || continue
      fi
    fi
    re_verdict="$(_osrc_cleanup_verdict "$(jq -c 'del(.verdict,.why,.size_kb)' <<<"$item")" "$tip")"
    [ "${re_verdict%%$'\t'*}" = "SAFE" ] || continue
    case "$kind" in
      worktree)
        if _osrc_wt_remove "$repo" "$path" cleanup caches "$token" "${OSRC_CLEANUP_MIN_AGE:-3600}" "$tip"; then
          deleted=$((deleted+1))
        else
          failed=$((failed+1))
        fi ;;
      branch)
        if _osrc_drop_branch "$repo" "$path" "$tip" "$sess"; then
          printf '%s\tremoved-branch\t%s (%s)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$path" "$repo" >> "$log"
          deleted=$((deleted+1))
        else
          printf '%s\tFAILED-branch\t%s (%s)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$path" "$repo" >> "$log"
          failed=$((failed+1))
        fi ;;
      *)
        if _osrc_cleanup_guard remove "$path" "$token" "${OSRC_CLEANUP_MIN_AGE:-3600}"; then
          printf '%s\tremoved\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$path" >> "$log"
          deleted=$((deleted+1))
        else
          printf '%s\tFAILED\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$path" >> "$log"
          failed=$((failed+1))
        fi ;;
    esac
  done <<<"$items"
  # Refresh state after deletion so the gate sees the new ASK/SAFE split.
  items="$(_osrc_cleanup_items --no-size)"; _osrc_cleanup_state_write "$items" || true
  echo "[outsourcerer] cleanup --apply: removed $deleted item(s), $failed failed; log: $log"
}

_osrc_cleanup_ack() {
  have jq 2>/dev/null || die "cleanup --ack needs jq"
  local items ah n_ask ack tmp
  items="$(_osrc_cleanup_items --no-size)"
  n_ask="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)"; n_ask="${n_ask:-0}"
  [ "${n_ask:-0}" -gt 0 ] || { echo "[outsourcerer] cleanup: no ASK items — nothing to acknowledge."; return 0; }
  ah="$(_osrc_cleanup_ask_hash "$items")"
  mkdir -p "$(_osrc_cl_root)" 2>/dev/null || die "cannot create $(_osrc_cl_root)"
  ack="$(_osrc_cl_ack)"
  [ -n "$ah" ] && [ ! -d "$ack" ] && [ ! -L "$ack" ] || die "cleanup: cannot save acknowledgment at $ack"
  tmp="$(mktemp "$ack.XXXXXX")" || die "cleanup: cannot create acknowledgment"
  printf '%s\n' "$ah" > "$tmp" && mv -f "$tmp" "$ack" || die "cleanup: cannot save acknowledgment at $ack"
  echo "[outsourcerer] cleanup: ASK list acknowledged. New leftovers will re-block launches below the disk launch floor until reviewed."
}

# Detached so lsof and du never stall the heartbeat.
_osrc_cleanup_tick_run() {
  have jq 2>/dev/null || { _quiet_result="skipped: no jq"; return 0; }
  local free_kb items n_ask n_safe ah last_alerted alert_dir
  free_kb="$(_osrc_free_kb)"; case "$free_kb" in ''|*[!0-9]*) _quiet_result=failed; return 0 ;; esac
  items="$(_osrc_cleanup_items --no-size)" || _quiet_result=failed
  _osrc_cleanup_state_write "$items" || _quiet_result=failed
  n_ask="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)"; n_ask="${n_ask:-0}"
  n_safe="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="SAFE")]|length' 2>/dev/null)"; n_safe="${n_safe:-0}"
  [ "${_quiet_result:-}" = failed ] || [ "$((n_ask+n_safe))" = 0 ] || _quiet_result="found $((n_ask+n_safe))"
  # The heartbeat only scans and wakes. Applying cleanup requires an explicit command.
  if [ "$n_ask" -gt 0 ] && type _wake_append >/dev/null 2>&1; then
    ah="$(_osrc_cleanup_ask_hash "$items")"
    alert_dir="$(_osrc_cl_root)"; mkdir -p "$alert_dir" 2>/dev/null || return 0
    last_alerted="$(cat "$alert_dir/.alerted" 2>/dev/null)"
    if [ "$ah" != "$last_alerted" ]; then
      printf '%s\n' "$ah" > "$alert_dir/.alerted" 2>/dev/null || true
      _wake_append "$(jq -cn --arg h "$ah" --argjson n "$n_ask" --arg fg "$(_osrc_disk_fmt_kb "$free_kb")" \
        '{event_id:("cleanup.ask." + $h),kind:"cleanup-ask",state:"ask",task_summary:("outsourcerer cleanup: " + ($n|tostring) + " leftover item(s) need your decision; free disk " + $fg + ". Dry run: outsourcerer cleanup; apply SAFE: cleanup --apply; acknowledge ASK: cleanup --ack")}')" >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

# _osrc_cleanup_tick -> hourly gate called from _heartbeat_tick. Cheap stat check per
# tick; the real scan runs detached in _osrc_cleanup_tick_run.
_osrc_cleanup_tick() {
  local stamp now age
  type _osrc_disk_heartbeat >/dev/null 2>&1 && _osrc_disk_heartbeat
  stamp="$(_osrc_cl_root)/.tick"
  now="$(date +%s)"
  if [ -f "$stamp" ]; then
    age=$(( now - $(cat "$stamp" 2>/dev/null || echo 0) ))
    case "$age" in ''|*[!0-9]*) age=999999 ;; esac
    [ "$age" -lt "${OSRC_CLEANUP_TICK_SECS:-3600}" ] && return 0
  fi
  mkdir -p "$(_osrc_cl_root)" 2>/dev/null || return 0
  local lock="$(_osrc_cl_root)/.lock" lage token corpse current
  _osrc_guarded_mutex_acquire "$lock" || return 0
  if ! _osrc_atomic_mkdir "$lock"; then
    lage=$(( now - $(stat -c %Y "$lock" 2>/dev/null || stat -f%m "$lock" 2>/dev/null || echo 0) ))
    corpse="$lock.stale.${BASHPID:-$$}.$RANDOM"
    if ! { [ "$lage" -gt 600 ] && mv "$lock" "$corpse" 2>/dev/null \
      && rm -rf "$corpse" 2>/dev/null && _osrc_atomic_mkdir "$lock"; }; then
      _osrc_guarded_mutex_release "$lock" || true
      return 0
    fi
  fi
  token="${BASHPID:-$$}.$RANDOM.$RANDOM"
  if ! printf '%s\n' "$token" > "$lock/owner" 2>/dev/null; then
    rm -f "$lock/owner" 2>/dev/null
    rmdir "$lock" 2>/dev/null || true
    _osrc_guarded_mutex_release "$lock" || true
    return 0
  fi
  date +%s > "$stamp" 2>/dev/null || true
  _osrc_guarded_mutex_release "$lock" || return 0
  ( ! type _osrc_disk_close_fds >/dev/null 2>&1 || _osrc_disk_close_fds; _quiet_timeout="$(( ${cadence:-300} + $(_quiet_scan_limit) ))" _quiet_run cleanup "${OSRC_CLEANUP_TICK_SECS:-3600}" _osrc_cleanup_tick_run
    if _osrc_guarded_mutex_acquire "$lock"; then
      current="$(cat "$lock/owner" 2>/dev/null)"
      if [ "$current" = "$token" ]; then rm -f "$lock/owner"; rmdir "$lock" 2>/dev/null || true; fi
      _osrc_guarded_mutex_release "$lock" || true
    fi ) >/dev/null 2>&1 &
  return 0
}

# _osrc_disk_refuse <message> — every disk-gate refusal goes through here: one fixed marker line
# (disk-gate-refused), then the message, then exit 1. Callers that captured the output tell a disk
# refusal from any other launch failure by the marker (_osrc_disk_refused_in), never by the wording.
_osrc_disk_refuse() { printf '[outsourcerer] disk-gate-refused: the disk policy refused this launch\n' >&2; die "$1"; }
_osrc_disk_refused_in() { grep -q 'disk-gate-refused' "$1" 2>/dev/null; }   # <file>

# _osrc_disk_gate <fg|job|tmux|tmux-respawn|probe> -> refuse new lane launches under the
# disk-policy floors (lib/disk_policy.sh). The kind says what is launching: fg (route_delegate),
# job (_bg_launch), tmux (session start / model switch), tmux-respawn (relaunch / effort: the
# pane gets a new pid), probe (the factory asks "would a launch pass?": no registration, no
# override taken or offered, so a factory pass never invalidates a code a user was shown), check
# (`task start` before it claims: refuses and offers a code like a launch, takes and registers nothing).
# Below the critical floor nothing passes: not --ack, not OSRC_DISK_OK. A free-space reading
# that cannot be read refuses too (its own message), but takes the one-use override so a
# machine whose df never parses is not wedged. Between critical and launch an acknowledged ASK
# list passes (re-checked against a fresh reading after the slow scan), as does OSRC_DISK_OK
# holding the one-use code a refusal printed. Under pressure it rescans live (#86). A
# disk-policy lib that did not fully load refuses: a missing gate must never read as "pass".
# The launch registers with the monitor only once admitted, so a refused launch leaves no record and
# the gate's own scan is never part of a lane the monitor pauses. No kind: gate only, no registration.
_osrc_disk_gate() {
  local _OSRC_DISK_KIND="${1:-}" free_kb free_h launch_kb pause_kb crit_kb launch_h crit_h ah ch an ns items top lsrc
  # A bg route preflight is a dry dispatch check, not a launch: _bg_launch gates right after it,
  # and a preflight child must not consume the one-use override code or register itself.
  [ "${OSRC_PREFLIGHT:-0}" = 1 ] && return 0
  # The last function of each lib: proves the files parsed to the end.
  declare -F cmd_gc _osrc_disk_cmd _osrc_disk_rec_taken _osrc_disk_paused_secs >/dev/null 2>&1 \
    || _osrc_disk_refuse "outsourcerer: the disk policy library did not load (lib/cleanup.sh, lib/disk_policy.sh, lib/disk_claims.sh, lib/disk_bank.sh); refusing new lane launches. Reinstall or update Outsourcerer."
  read -r launch_kb pause_kb crit_kb <<<"$(_osrc_disk_floors_kb 2>/dev/null)"
  # A broken policy must never wedge a session, nor drop the critical floor: flat 10GB / 1GB.
  case "$launch_kb:$pause_kb:$crit_kb" in *[!0-9:]*|:*|*::*|*:) launch_kb=10485760; crit_kb=1048576 ;; esac
  launch_h="$(_osrc_disk_fmt_kb "$launch_kb")"; crit_h="$(_osrc_disk_fmt_kb "$crit_kb")"   # ONE formatter: disk status prints the same numbers
  lsrc="$(_osrc_disk_floor_src launch 2>/dev/null)"; lsrc="${lsrc:-default}"
  case "$_OSRC_DISK_KIND" in probe|check) ;; *) _osrc_disk_monitor_ensure || true ;; esac
  free_kb="$(_osrc_free_kb)"
  case "$free_kb" in ''|*[!0-9]*)
    _osrc_disk_consent "?" "$launch_kb" && { _osrc_disk_admit; return 0; }
    _osrc_disk_refuse "outsourcerer: cannot read free disk for $OSRC_HOME ('df -kP' failed or printed no number); refusing new lane launches. Check: df -kP \"$OSRC_HOME\"$(_osrc_disk_override_offer 2>/dev/null)" ;;
  esac
  free_h="$(_osrc_disk_fmt_kb "$free_kb")"
  if [ "$crit_kb" -gt 0 ] && [ "$free_kb" -lt "$crit_kb" ]; then
    _osrc_disk_refuse "outsourcerer: free disk is ${free_h} — under the critical floor (${crit_h}); refusing new lane launches, not even with --ack or OSRC_DISK_OK. Free space first: '$0 cleanup --apply', then '$0 cleanup' for what remains. $(_osrc_disk_report_oneline 2>/dev/null)"
  fi
  [ "$free_kb" -lt "$launch_kb" ] || { _osrc_disk_env_audit "$free_kb" "$launch_kb"; [ "$_OSRC_DISK_KIND" = check ] || unset OSRC_DISK_OK _OSRC_DISK_ADMIT; _osrc_disk_admit; return 0; }
  _osrc_disk_consent "$free_kb" "$launch_kb" && { _osrc_disk_admit; return 0; }
  items="$(_osrc_cleanup_items --no-size 2>/dev/null)" || _osrc_disk_refuse "outsourcerer: free disk is ${free_h} (< ${launch_h} launch floor, ${lsrc}) and the cleanup scan did not finish, so the leftover list is unknown — refusing new lane launches. Run '$0 cleanup' to see what can go, then '$0 cleanup --apply' and/or '$0 cleanup --ack'.$(_osrc_disk_override_offer 2>/dev/null)"
  # Issue #86: the gate decides from THIS live scan, never the persisted file, so a failed write
  # (full disk, exactly when the gate runs) cannot let an old ack admit a changed list. Best effort.
  _osrc_cleanup_state_write "$items" || true
  an="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="ASK")]|length' 2>/dev/null)"; an="${an:-0}"
  ns="$(printf '%s' "$items" | jq -s '[.[]|select(.verdict=="SAFE")]|length' 2>/dev/null)"; ns="${ns:-0}"
  if [ "$an" -gt 0 ]; then
    ah="$(_osrc_cleanup_ask_hash "$items")"
    ch="$(cat "$(_osrc_cl_ack)" 2>/dev/null)"
    if [ -n "$ah" ] && [ "$ah" = "$ch" ]; then
      # The scan can take minutes; another build may have drained the disk meanwhile.
      free_kb="$(_osrc_free_kb)"; case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
      [ "$crit_kb" -gt 0 ] && [ "$free_kb" -lt "$crit_kb" ] \
        && _osrc_disk_refuse "outsourcerer: free disk fell to $(_osrc_disk_fmt_kb "$free_kb") during the cleanup scan — under the critical floor (${crit_h}); refusing new lane launches even with --ack. $(_osrc_disk_report_oneline 2>/dev/null)"
      _osrc_disk_admit; return 0
    fi
    _osrc_disk_refuse "outsourcerer: free disk is ${free_h} (< ${launch_h} launch floor, ${lsrc}); ${an} leftover item(s) need your decision — refusing new lane launches. Run '$0 cleanup' (dry run), then '$0 cleanup --apply' and/or '$0 cleanup --ack'.$(_osrc_disk_override_offer 2>/dev/null)"
  fi
  top="$(_timeout 20 du -sk "$OSRC_HOME"/* 2>/dev/null | sort -rn | head -3 | awk '{printf "%s(%sK) ", $2, $1}')"
  if [ "${ns:-0}" -gt 0 ]; then
    _osrc_disk_refuse "outsourcerer: free disk is ${free_h} (< ${launch_h} launch floor, ${lsrc}); ${ns} recorded item(s) are SAFE to delete — run '$0 cleanup --apply' (no ASK items need acknowledging). Biggest under OSRC_HOME: ${top:-unknown}$(_osrc_disk_override_offer 2>/dev/null)"
  fi
  _osrc_disk_refuse "outsourcerer: free disk is ${free_h} (< ${launch_h} launch floor, ${lsrc}) and nothing Outsourcerer-created is pending cleanup — the space is held elsewhere. Biggest under OSRC_HOME: ${top:-unknown} Free space outside Outsourcerer, or lower the floor for one command (OSRC_DISK_MIN_GB=<n> <command>) or for all in $OSRC_HOME/disk-policy/settings (OSRC_DISK_MIN_GB=<n>).$(_osrc_disk_override_offer 2>/dev/null)"
}

_osrc_disk_admit() { case "${_OSRC_DISK_KIND:-probe}" in probe|check) ;; *) _osrc_disk_register_caller "$_OSRC_DISK_KIND" || true ;; esac; }

# _osrc_cleanup_target_refuses -> 1 (with the reason on stderr) when `cleanup <id>` must keep the
# worktree. Reads the caller's target/force/path/branch/base/wj/maindir; LIVE git state, so it runs
# before the job is stopped (a refusal never kills a lane) and again after (the lane may have written).
_osrc_cleanup_target_refuses() {
  local dirty ahead livehead
  # Re-read LIVE git state, not the job-completion snapshot: anything edited after the job (user, hook,
  # another process) must be seen, or --force could destroy it. Fall back to the json only if the worktree
  # is already gone.
  if git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    # --untracked-files=all beats status.showUntrackedFiles=no (hidden untracked files are dirty).
    [ -n "$(git -C "$path" status --porcelain --untracked-files=all 2>/dev/null)" ] && dirty=true || dirty=false
    ahead="$(git -C "$path" rev-list --count "${base:-HEAD}..HEAD" 2>/dev/null)"; ahead="${ahead:-0}"
  else
    dirty="$(jq -r '.dirty' "$wj")"; ahead="$(jq -r '.ahead // 0' "$wj")"
  fi
  # A branch with no commits past its recorded base can still hold the LAST ref to that base
  # (cut from a local-only branch that was later deleted): deleting it would orphan those commits.
  # A worktree whose live HEAD is not the recorded branch (detached at a local-only base, the
  # branch deleted or moved) holds commits no recorded ref covers: refuse rather than orphan them.
  if [ "$force" != 1 ] && [ "$dirty" != "true" ] && [ "${ahead:-0}" -eq 0 ] \
     && git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    livehead="$(git -C "$path" symbolic-ref -q HEAD 2>/dev/null)"
    if [ "$livehead" != "refs/heads/$branch" ]; then
      echo "[outsourcerer] REFUSING to remove $target: its HEAD (${livehead:-detached}) is not the recorded branch '$branch', so its commits may have no other ref." >&2
      echo "  inspect: git -C \"$path\" log --oneline -3; branch or push it first, or force-remove: outsourcerer cleanup $target --force" >&2
      return 1
    fi
  fi
  if [ "$force" != 1 ] && [ "$dirty" != "true" ] && [ "${ahead:-0}" -eq 0 ] && [ -n "$maindir" ] \
     && git -C "$maindir" rev-parse --verify -q "refs/heads/$branch" >/dev/null 2>&1 \
     && ! _osrc_branch_merged "$maindir" "$branch" --any-ref "$tip"; then
    echo "[outsourcerer] REFUSING to remove $target: branch '$branch' may be the only ref to its commits (no other branch, remote or tag holds it, and no merged PR)." >&2
    echo "  inspect: git -C \"$path\" log --oneline -3; push or branch it first, or force-remove: outsourcerer cleanup $target --force" >&2
    return 1
  fi
  if [ "$force" != 1 ] && { [ "$dirty" = "true" ] || [ "${ahead:-0}" -gt 0 ]; }; then
    echo "[outsourcerer] REFUSING to remove $target: branch '$branch' has unmerged work (dirty=$dirty ahead=$ahead)." >&2
    echo "  inspect: git -C \"$path\" log --oneline; git -C \"$path\" status" >&2
    echo "  integrate e.g.: git cherry-pick $branch   OR force-remove: outsourcerer cleanup $target --force" >&2
    return 1
  fi
  if [ "$force" != 1 ] && [ -z "$maindir" ]; then
    echo "[outsourcerer] REFUSING to remove $target: its repository is gone, so what $path holds cannot be checked." >&2
    echo "  inspect: ls -la \"$path\"; force-remove: outsourcerer cleanup $target --force" >&2
    return 1
  fi
  if [ "$force" != 1 ]; then
    local kept n; kept="$(_osrc_wt_kept_files "$path" caches)" || kept="(git could not list its files)"
    if [ -n "$kept" ]; then n="$(printf '%s\n' "$kept" | wc -l | tr -d ' ')"
      echo "[outsourcerer] REFUSING to remove $target: it holds $n untracked or ignored file(s) that removal would delete (rebuildable node_modules/.venv/__pycache__ caches are fine):" >&2
      printf '%s\n' "$kept" | head -5 | sed 's/^/    /' >&2; [ "$n" -le 5 ] || echo "    ... and $((n - 5)) more" >&2
      echo "  move or commit them, then rerun; or force-remove (skips every check): outsourcerer cleanup $target --force" >&2
      return 1
    fi
  fi
  return 0
}

# =============================================================================
# cmd_cleanup <job-id|fanout-gid> [--force] -> remove a job's (or a whole fanout's) git
# worktree(s). CONSERVATIVE: refuses to delete a worktree with uncommitted (dirty) or
# unmerged (ahead>0) work unless --force. Isolation is automatic; destruction is
# deliberate. With NO target this is the manifest dry run (see header); --apply deletes
# SAFE items only; --ack acknowledges the ASK list.
# =============================================================================
_cmd_cleanup_target() {
  case "$1" in ''|.|..|*/*) return 1 ;; esac
  if [ -f "$OSRC_JOBS/$1/worktree-owner" ] || [ -d "$OSRC_JOBS/$1/.resume.claim" ] ||
     { [ -f "$OSRC_JOBS/$1/worktree.json" ] && { [ -f "$OSRC_JOBS/$1/tokencap.json" ] || [ -f "$OSRC_JOBS/$1/cashcap.json" ]; }; }; then
    (
      local owner guard
      owner="$(_cap_owner "$1")" || exit 1
      guard="$OSRC_JOBS/$owner/.cap-cleaning"
      _osrc_guarded_mutex_acquire "$guard" || exit 1
      trap '_osrc_guarded_mutex_release "$guard"' EXIT
      _cap_cleanup_owner "$1" >/dev/null ||
        { echo "cleanup: $owner has an active or unverified continuation" >&2; exit 1; }
      _cleanup_target_remove "$owner" "$2"
    )
    return $?
  fi
  _cleanup_target_remove "$@"
}

_cleanup_target_remove() {
  local force="$2" target="$1" token tip=""
  case "$target" in ''|.|..|*/*) return 1 ;; esac
  [ ! -L "$OSRC_JOBS/$target" ] && [ ! -L "$OSRC_HOME/loops/$target" ] &&
    [ ! -L "$OSRC_HOME/isolated/$target" ] && [ ! -L "$OSRC_HOME/fanout/$target" ] || return 1
  local gd; gd="$(_fanout_dir "$target")"
  # A fanout is checked member by member below, so one unfinished member does not hold the others.
  if [ "$force" != 1 ] && [ ! -f "$gd/members.tsv" ] && [ "$(_osrc_foreground_owner "$target")" = live ]; then
    echo "cleanup: $target still active or resumable" >&2; return 1
  fi
  if [ -f "$gd/members.tsv" ]; then       # a fanout gid -> clean each member
    # Each member in its own subshell: one member's die must not skip the rest or the summary.
    local jid label n=0 kept=""; while IFS="$(printf '\t')" read -r jid label; do
      [ -n "$jid" ] || continue; n=$((n+1))
      if [ "$force" = 1 ]; then ( cmd_cleanup "$jid" --force ) </dev/null; else ( cmd_cleanup "$jid" ) </dev/null; fi \
        || kept="${kept:+$kept }$jid"
    done < "$gd/members.tsv"
    [ -z "$kept" ] && { echo "[outsourcerer] cleaned fanout $target ($n member(s))"; return 0; }
    echo "[outsourcerer] fanout $target: NOT cleaned: $kept (reasons above); the other member(s) were." >&2; return 1
  fi
  local wj="$OSRC_JOBS/$target/worktree.json"
  [ -f "$wj" ] || wj="$OSRC_HOME/loops/$target/worktree.json"
  [ -f "$wj" ] || wj="$OSRC_HOME/isolated/$target/worktree.json"   # foreground auto-isolated run
  [ -f "$wj" ] || { echo "[outsourcerer] $target has no worktree to clean."; return 0; }
  have jq || die "cleanup needs jq"
  [ ! -L "$wj" ] || return 1
  local path branch base rp
  path="$(jq -r '.path' "$wj")"; branch="$(jq -r '.branch' "$wj")"; base="$(jq -r '.base_sha // ""' "$wj")"
  # Never trust the serialized path: a lexical glob can be bypassed with
  # worktrees/../../..., so canonicalize and require strict containment first.
  # Worktrees live at <repo>/.outsourcerer/worktrees/<id> (see _worktree_setup), NOT
  # under $OSRC_HOME — anchor on the canonical path's own shape, with the trailing
  # component bound to the id being cleaned so one job's receipt cannot point at
  # another job's worktree.
  case "$path" in *'..'*) die "refusing to remove path containing '..': $path" ;; esac
  [ ! -L "$path" ] && [ "${path%/}" = "$path" ] || return 1
  rp="$(cd "$path" 2>/dev/null && pwd -P)" || die "refusing to remove non-canonical worktree path: $path"
  case "$rp" in */.outsourcerer/worktrees/"$target") path="$rp" ;; *) die "refusing to remove path outside worktree root: $path" ;; esac
  # The parent may itself be a linked worktree (its .git is a FILE): ask git, not `-d .git`.
  local maindir="${path%/.outsourcerer/worktrees/*}"
  git -C "$maindir" rev-parse --git-dir >/dev/null 2>&1 || maindir=""
  if [ -n "$maindir" ]; then
    tip="$(git -C "$maindir" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null)" || tip=""
  fi
  if [ "$force" != 1 ]; then
    token="$(_osrc_cleanup_guard pin "$path")" || return 1
    _osrc_files_clear "$path" optional || { echo "cleanup: open files or check failed for $path" >&2; return 1; }
  fi
  _osrc_cleanup_target_refuses || return 1
  [ "$force" = 1 ] || [ -n "$tip" ] || return 1
  # Cleanup can race a live supervisor (or recover after one was killed). Stop the delegate's
  # complete tree before removing its worktree so grandchildren cannot survive as poisoned orphans.
  local live_pid; live_pid="$(cat "$OSRC_JOBS/$target/pid" 2>/dev/null)"
  if [ -n "$live_pid" ] && kill -0 "$live_pid" 2>/dev/null; then
    _kill_job "$OSRC_JOBS/$target" "$live_pid"
    _osrc_cleanup_target_refuses || return 1
  fi
  _osrc_disk_resume_rec "$OSRC_JOBS/$target/disk-paused" 2>/dev/null   # a disk-paused job: let its supervisor run and reap
  if [ -n "$maindir" ]; then
    # Keep the receipt when git cannot remove the worktree or branch: a silent rm -rf would
    # leave the registration and branch behind with nothing left to find them by. Without
    # --force the removal goes through _osrc_wt_remove: ignored or hidden files keep it.
    local wrc=0
    if [ "$force" = 1 ]; then git -C "$maindir" worktree remove --force "$path" 2>/dev/null || wrc=1
    else _osrc_wt_remove "$maindir" "$path" "cleanup $target" caches "$token" 0 "$tip"; wrc=$?
    fi
    if [ "$wrc" = 2 ]; then
      echo "[outsourcerer] REFUSING to remove $target: it holds untracked, ignored or hidden files that removal would delete." >&2
      echo "  inspect: git -C \"$path\" status --ignored --untracked-files=all; force-remove: outsourcerer cleanup $target --force" >&2
      return 1
    fi
    if [ "$wrc" != 0 ]; then
      echo "[outsourcerer] could not remove worktree $path via git; receipt kept so cleanup can be retried." >&2
      return 1
    fi
    if [ -n "$tip" ] && ! _osrc_branch_checked_out "$maindir" "$branch"; then
      git -C "$maindir" update-ref -d "refs/heads/$branch" "$tip" >/dev/null 2>&1 || true
    fi
    if git -C "$maindir" rev-parse --verify -q "refs/heads/$branch" >/dev/null 2>&1; then
      echo "[outsourcerer] worktree removed but branch '$branch' could not be deleted; receipt kept." >&2
      return 1
    fi
  else
    rm -rf "$path"
  fi
  rm -f "$wj"
  echo "[outsourcerer] removed worktree for $target (branch $branch)"
}

cmd_cleanup() {
  local force=0 apply=0 ack=0 target="" a
  for a in "$@"; do
    case "$a" in
      --force) force=1 ;;
      --apply) apply=1 ;;
      --ack) ack=1 ;;
      --dry-run) : ;;   # explicit form of the default
      *) target="$a" ;;
    esac
  done
  if [ -n "$target" ]; then
    [ "$apply$ack" = "00" ] || die "cleanup: --apply/--ack take no job id (manifest mode)"
    _cmd_cleanup_target "$target" "$force"; return $?
  fi
  [ "$force" = 0 ] || die "cleanup --force needs a job id or fanout group id"
  if [ "$ack" = 1 ]; then _osrc_cleanup_ack; return; fi
  if [ "$apply" = 1 ]; then _osrc_cleanup_apply; return; fi
  _osrc_cleanup_dryrun
}

# _osrc_wt_receipt_live <dir> -> rc 0 when <dir>/worktree.json names a worktree that still exists, or
# cannot be read. That file is what `cleanup <id>` finds the worktree by, so its dir has to stay.
_osrc_wt_receipt_live() {
  local doc wt re='"path"[[:space:]]*:[[:space:]]*"([^"\\]*)"'
  [ -e "$1/worktree.json" ] || return 1
  doc="$(cat "$1/worktree.json" 2>/dev/null)" || return 0
  if [[ "$doc" =~ $re ]]; then wt="${BASH_REMATCH[1]}"
  else wt="$(jq -er '.path | strings' "$1/worktree.json" 2>/dev/null)" || return 0; fi
  [ -n "$wt" ] && { [ -e "$wt" ] || [ -L "$wt" ]; }
}

# gc [--older-than DAYS]. Keep jobs until their terminal status is old enough.
# Only terminal states (done/done?/failed/blocked/timeout/wedged/canceled/permission-blocked)
# are removed; running/interrupted jobs are left alone.
cmd_gc() {
  local days="${OSRC_JOB_TTL_DAYS:-3}" auto=0 cap=0
  if [ "${1:-}" = "--auto" ]; then
    auto=1
    cap="${OSRC_AUTO_GC_MAX:-20}"
  elif [ "${1:-}" = "--older-than" ]; then
    [ -n "${2:-}" ] || die "gc --older-than needs a positive integer number of days"
    days="$2"
  elif [ -n "${1:-}" ]; then
    die "gc: usage: gc [--older-than DAYS]"
  fi
  case "$days" in ''|*[!0-9]*|'0'* ) die "gc --older-than needs a positive integer, got '$days'" ;; esac
  case "$cap" in 0) ;; *[!0-9]*|'') cap=20 ;; esac
  type _osrc_tmp_sweep >/dev/null 2>&1 && _osrc_tmp_sweep   # lib/tmp_sweep.sh
  [ -d "$OSRC_JOBS" ] || { echo "[outsourcerer] no jobs to gc."; return 0; }
  local removed=0 skipped=0 checked=0 kept=0 d st mtime now cutoff skip_trim= warning
  now=$(date +%s)
  cutoff=$(( now - days * 86400 ))
  local token
  [ ! -L "$OSRC_JOBS" ] || return 1
  for d in "$OSRC_JOBS"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    # Auto-GC examines only a small oldest-first sample.  Manual gc remains a
    # complete maintenance operation; launch-time housekeeping never becomes a
    # proportional shell walk as history grows.
    if [ "$auto" = 1 ] && [ "$checked" -ge "$cap" ]; then break; fi
    # Kept jobs stay the oldest, so they do not use up the sample (they get their own bound).
    if _osrc_wt_receipt_live "$d" || _osrc_strays_hold "$d" || { [ -d "$d/.resume.claim" ] && _cap_claim_active "$d"; }; then
      kept=$((kept+1)); skipped=$((skipped+1))
      if [ "$auto" = 1 ] && [ "$kept" -ge $((cap * 10)) ]; then break; fi
      continue
    fi
    checked=$((checked+1))
    st="$(cat "$d/status" 2>/dev/null || echo running)"
    # Auto-heal a stale non-terminal job through the SHARED reconciler instead of an ad-hoc pid check.
    # The old inline check looked at the delegate pid only (never the supervisor) and wrote `interrupted`
    # without re-reading — so a job whose supervisor wrote `done` in the same instant got its success
    # clobbered to a bogus `interrupted` (a lost update that misreported a good job as failed). The
    # reconciler checks both pids and re-reads before flipping, so it can only reap a truly-dead job.
    case "$st" in
      running|stalled\?|exploring\?|no-progress-writes|launching) st="$(_reconcile_status "$(basename "$d")" 2>/dev/null || echo "$st")" ;;
    esac
    _osrc_job_ended "$st" || { skipped=$((skipped+1)); continue; }
    mtime="$(_mtime "$d/status")"
    if [ -z "$mtime" ] || ! printf '%s\n' "$mtime" | grep -q '^[0-9][0-9]*$'; then
      skipped=$((skipped+1)); continue
    fi
    if [ "$mtime" -lt "$cutoff" ]; then
      local owner="${d##*/}"
      if ! token="$(_osrc_cleanup_guard pin "$d")" || ! _osrc_job_collected "$owner" ||
         ! _osrc_files_clear "$d" optional || _osrc_wt_receipt_live "$d"; then
        skipped=$((skipped+1)); continue
      fi
      if ! warning="$(_osrc_folder preserve-job "$owner" ${skip_trim:+--skip-trim} 2>&1)"; then
        [ -z "$warning" ] || printf '%s\n' "$warning" >&2
        skipped=$((skipped+1)); continue
      fi
      if [ -n "$warning" ]; then printf '%s\n' "$warning" >&2; skip_trim=1; fi
      if [ "$(cat "$d/status" 2>/dev/null)" != "$st" ] || ! _osrc_job_collected "$owner" || _osrc_strays_hold "$d"; then skipped=$((skipped+1)); continue; fi
      if [ -f "$d/cashcap.json" ] || [ -f "$d/tokencap.json" ] || [ -d "$d/.resume.claim" ]; then
        _cap_gc_remove "$d" "$token"
      else _osrc_cleanup_guard gc "$d" "$token"; fi || { skipped=$((skipped+1)); continue; }
      removed=$((removed+1))
    else
      skipped=$((skipped+1))
    fi
  done
  if [ "$auto" = 1 ]; then
    echo "[outsourcerer] auto-gc: removed $removed job dirs older than $days days; checked $checked (cap $cap)"
  else
    echo "[outsourcerer] gc: removed $removed job dirs older than $days days; skipped $skipped (non-terminal or younger$([ "$kept" = 0 ] || printf ', %s with a worktree, a resume or a process still there: run cleanup to see them' "$kept"))"
  fi
}
