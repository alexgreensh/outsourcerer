#!/usr/bin/env bash
# lib/remote.sh -- remote lanes (Claude cloud sessions, Devin cloud, any CI/worker that pushes a
# branch). Sourced by outsourcerer.sh; defines functions only, runs nothing at load time.
#
#   lane add <id> --branch B [--repo owner/name|path|url] [--ready MARKER] [--base BR]
#                 [--brief FILE] [--done-when check:"CMD"]
#   lane ls | show <id> | poll [id] | rm <id> | events
#
# State: $OSRC_HOME/remote/<id>.json (one file per lane, written atomically). A lane is READY when
# the branch tip's commit SUBJECT carries the marker word (default READY) at its start or end, or the
# tip commit ADDED/CHANGED a root file <MARKER> / <id>.<MARKER> (a file committed earlier does not
# count, so later WIP pushes are not READY). Polls normally read one ref or commit. GitHub polls
# share a cached allowance across lanes. Per-lane rate limit OSRC_REMOTE_POLL_SECS (default 60).
# Registered in the shared owner registry via _owner_record.
#
# Contract (CONTRACT.md): osrc_remote_state <id> -> live|ready|done|failed|gone (cache only, no
# network); osrc_remote_events -> EVENT/NEXT line pairs, never blocks. Review queue: lib/review.sh.
# Minutes are scaled by OSRC_TIME_UNIT (default 60 seconds per minute) so tests can run in seconds;
# OSRC_NOW overrides the clock for the same reason.

# Helpers this file cannot work without, for a caller that loads it alone.
declare -F _osrc_atomic_mkdir >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/atomic-claim.sh"
declare -F _osrc_guarded_mutex_acquire >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/devin-lock.sh"
declare -F _osrc_checks_safe >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lane-files.sh"
_osrc_gh_budget="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/github_budget.py"

_osrc_now() { if [ -n "${OSRC_NOW:-}" ]; then printf '%s' "$OSRC_NOW"; else date +%s; fi; }
_osrc_mins() { # <minutes> -> seconds
  case "${1:-}" in ''|*[!0-9]*) set -- 0 ;; esac
  printf '%s' $(( $1 * ${OSRC_TIME_UNIT:-60} ))
}
_osrc_self() { if [ -n "${OSRC_SELF:-}" ]; then printf '%s' "$OSRC_SELF"; else _osrc_q "${SCRIPT_PATH:-outsourcerer}"; fi; }
_osrc_rdir() { printf '%s/remote' "$OSRC_HOME"; }
_osrc_lane_json() { printf '%s/remote/%s.json' "$OSRC_HOME" "$1"; }

_osrc_id_ok() { # lane ids are path components and ref names: keep them boring
  case "${1:-}" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

# _osrc_jq_set <file> <jq-args...>: apply a jq filter in place, atomically (tmp + mv).
_osrc_jq_set() {
  local f="$1" tmp; shift
  tmp="$f.tmp.$$.$RANDOM"
  if jq "$@" "$f" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then mv -f "$tmp" "$f"; else rm -f "$tmp"; return 1; fi
}

# Tiny mkdir lock with stale breaking (a crashed poller must not wedge a lane forever).
_osrc_lock() { # <dir> -> 0 acquired
  local d="$1" age rc=1
  _osrc_guarded_mutex_acquire "$d" lane || return 1
  if _osrc_atomic_mkdir "$d"; then rc=0
  else
    age=$(( $(date +%s) - $(stat -c %Y "$d" 2>/dev/null || stat -f%m "$d" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "${OSRC_LOCK_STALE_SECS:-300}" ]; then
      rmdir "$d" 2>/dev/null && _osrc_atomic_mkdir "$d" && rc=0
    fi
  fi
  if [ "$rc" != 0 ]; then _osrc_guarded_mutex_release "$d" || return 1; fi
  return "$rc"
}
_osrc_unlock() {
  local owner
  _osrc_mutex_self_pid "$1.mx.candidates" || return 1
  owner="$(cat "$1.mx/pid" 2>/dev/null)"
  [ "$owner" = "$_OSRC_MUTEX_SELF" ] || return 1
  rmdir "$1" 2>/dev/null || true
  _osrc_guarded_mutex_release "$1"
}

# Event dedupe: one file per key under remote/.ev/<scope>/ holding the last emit time (interval 0 =
# once). The scope is the lane id (or .reviewer), so `lane rm` can clear exactly that lane's stamps
# and a lane re-added under the same id is announced afresh.
_osrc_ev_due() { # <scope> <key> <interval-secs>
  local d="$OSRC_HOME/remote/.ev/$1" k f last now
  k="$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-120)"; f="$d/$k"
  now="$(_osrc_now)"; mkdir -p "$d" 2>/dev/null
  if [ -f "$f" ]; then
    [ "${3:-0}" -gt 0 ] 2>/dev/null || return 1
    last="$(cat "$f" 2>/dev/null)"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $(( now - last )) -ge "$3" ] || return 1
  fi
  printf '%s' "$now" > "$f"
  return 0
}

# _osrc_emit <kind> <target> <detail> <next-command>: the two-line contract.
_osrc_emit() {
  local detail; detail="$(printf '%s' "$3" | tr '\n\r' '  ' | cut -c1-300)"
  printf 'EVENT %s %s %s %s\n' "$1" "$2" "${5:-$(_osrc_now)}" "$detail"
  printf 'NEXT %s\n' "$4"
}

_osrc_run_timeout() { # <secs> <dir> <shell-command>  -> rc (124 on timeout), runs in its own process group
  python3 -I - "$1" "$2" "$3" <<'PY'
import os, signal, subprocess, sys, time
secs, cwd, cmd = float(sys.argv[1]), sys.argv[2], sys.argv[3]
lane = os.environ.pop("_OSRC_CHECK_LANE", "")   # the lane's record; the check ends with it
def folder():
    if lane and not os.path.exists(lane): return None
    try:
        s = os.stat(cwd); return s.st_dev, s.st_ino
    except OSError:
        return None
began, end = folder(), time.monotonic() + secs
if began is None: sys.exit(125)   # removed before the command started
p = subprocess.Popen(["/bin/bash", "-c", cmd], cwd=cwd, start_new_session=True)
rc = 124
while True:
    left = end - time.monotonic()
    try:
        sys.exit(p.wait(timeout=max(0, min(2, left))))
    except subprocess.TimeoutExpired:
        if left > 0 and folder() == began: continue
        if left > 0: rc = 125   # its lane or folder was removed (lane rm): nobody waits for this result
    os.killpg(p.pid, signal.SIGKILL); p.wait(); sys.exit(rc)
PY
}

# Git network calls (ls-remote, fetch) go through this: argv run directly in their own
# process group, killed after OSRC_NET_TIMEOUT seconds (default 20), rc 124 + "timed out" on stderr.
# A hung connection must not hold the lane lock or block osrc_remote_events.
_osrc_net() { # <command> [args...]
  python3 -I - "${OSRC_NET_TIMEOUT:-20}" "$@" <<'PY'
import os, signal, subprocess, sys
secs, argv = float(sys.argv[1]), sys.argv[2:]
try:
    p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, start_new_session=True)
except OSError as e:
    sys.stderr.write("%s\n" % e); sys.exit(127)
try:
    sys.exit(p.wait(timeout=secs))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL); p.wait()
    sys.stderr.write("timed out after %ds\n" % secs); sys.exit(124)
PY
}

# A git or gh call made from a directory that was deleted (a removed worktree the watcher was
# started in) dies with "Unable to read current working directory": every poll fails and the lane
# record freezes. Poll, events, review and hub entry points move to $OSRC_HOME (else /) whenever
# the inherited cwd is gone or replaced; a working cwd is left alone (CLI repo resolution uses it).
# `force` moves there even from a working cwd (supervise, a long-lived poller). A relative OSRC_HOME
# is left alone: moving would break every "$OSRC_HOME/..." path.
_osrc_cwd_safe() { # [force]
  case "${OSRC_HOME:-}" in /*|[A-Za-z]:[/\\]*) ;; *) return 0 ;; esac
  [ "${1:-}" != force ] && [ -d "$PWD" ] && [ "$PWD" -ef . ] 2>/dev/null && return 0
  mkdir -p "$OSRC_HOME" 2>/dev/null; cd "$OSRC_HOME" 2>/dev/null || cd /
}

# ---- repo resolution --------------------------------------------------------------------------
# Prints "<transport>\t<url-or-owner/name>". transport git = local path or any git URL, gh = GitHub
# owner/name polled through `gh api` (git fetches then use https://github.com/<o>/<n>.git).
_osrc_repo_resolve() { # <repo-arg-or-empty>
  local r="${1:-}" top url
  if [ -z "$r" ]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
    r="$top"
  fi
  if [ -d "$r" ]; then
    if [ "$(git -C "$r" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
      printf 'git\t%s' "$(cd "$r" && pwd)"; return 0
    fi
    url="$(git -C "$r" remote get-url origin 2>/dev/null)" || return 1
    printf 'git\t%s' "$url"; return 0
  fi
  case "$r" in
    *://*|git@*) printf 'git\t%s' "$r"; return 0 ;;
    */*/*|*[!A-Za-z0-9_./-]*) return 1 ;;
    */*) printf 'gh\t%s' "$r"; return 0 ;;
  esac
  return 1
}

_osrc_lane_fetch_url() { # <lane-json> [source] -> URL git can fetch
  local t u source="${2-}"
  t="$(jq -r '.transport' "$1")"; u="$(jq -r '.url' "$1")"
  [ "$#" -ge 2 ] || source="$(jq -r '.head_src // ""' "$1")"
  # the head was read from the lane's local clone (not pushed yet): fetch it from there
  if [ "$source" = local ] && type _osrc_lane_local_repo >/dev/null 2>&1 && u="$(_osrc_lane_local_repo "$1")"; then printf '%s' "$u"; return 0; fi
  if [ "$t" = gh ]; then printf 'https://github.com/%s.git' "$u"; else printf '%s' "$u"; fi
}

# Fetch the lane branch into a per-lane bare cache; prints the cache dir. rc!=0 on failure.
_osrc_lane_cache() { # <id> <lane-json> [pending-branch source]
  local c="$OSRC_HOME/remote/$1.git" url b
  if [ "$#" -eq 4 ]; then url="$(_osrc_lane_fetch_url "$2" "$4")"; b="$3"
  else url="$(_osrc_lane_fetch_url "$2")"; b="$(jq -r '.poll_branch // .branch' "$2")"; fi
  [ -d "$c" ] || git init -q --bare "$c" 2>/dev/null || return 1
  _osrc_net git --git-dir="$c" fetch -q --no-tags "$url" "+refs/heads/$b:refs/heads/lane" 2>>"$OSRC_HOME/remote/$1.fetch.err" || return 1
  printf '%s' "$c"
}

# ---- gh error classes --------------------------------------------------------------------------
_osrc_gh_err_kind() { # <stderr-text> -> auth|rate|missing|net
  case "$1" in
    *"rate limit"*|*"API rate"*|*"secondary rate"*|*"abuse detection"*|*"HTTP 429"*) printf rate ;;
    *"HTTP 401"*|*"Bad credentials"*|*"gh auth login"*|*"authentication"*|*"not logged"*|*"HTTP 403"*) printf auth ;;
    *"HTTP 404"*|*"Not Found"*|*"HTTP 422"*|*"No commit found"*) printf missing ;;   # gh answers 422 for a branch that does not exist yet
    *) printf net ;;
  esac
}

# ---- poll --------------------------------------------------------------------------------------
_osrc_gh_read() { # <lane> <mode> <now> <gh api args...>, 75 leaves the poll pending
  local id="$1" mode="$2" now="$3"; shift 3
  python3 -I "$_osrc_gh_budget" "$OSRC_HOME" "$id" "$mode" "$now" "${OSRC_REMOTE_POLL_SECS:-60}" "${OSRC_NET_TIMEOUT:-20}" "$@"
}

# _osrc_lane_poll <id> [force]: collect finished checks even when the network read must wait.
_osrc_lane_poll() {
  local id="$1" force="${2:-}" f now poll last lk rc=0
  _osrc_cwd_safe
  f="$(_osrc_lane_json "$id")"; [ -f "$f" ] || return 1
  lk="$OSRC_HOME/remote/$id.lock"
  _osrc_lock "$lk" || return 0
  [ -f "$f" ] || { _osrc_unlock "$lk"; return 1; }
  now="$(_osrc_now)"; poll="${OSRC_REMOTE_POLL_SECS:-60}"
  _osrc_lane_check_collect "$id" "$f" "$now"
  last="$(jq -r '.last_poll_ts // 0' "$f")"
  if [ -n "$force" ] || [ $(( now - last )) -ge "$poll" ]; then
    _osrc_lane_poll_locked "$id" "$f" "$now" "${force:-background}" || rc=$?
  fi
  _osrc_unlock "$lk"
  # Only the event loop needs to distinguish deferral from a successful poll.
  if [ "$rc" = 75 ] && [ "${3:-}" = events ]; then return 75; fi
  return 0
}

_osrc_lane_poll_ok() { # <lane> <json> <now> <head> <branch> <source>
  local id="$1" f="$2" now="$3" head="$4" branch="$5"
  [ "$(jq -r '.head_src // ""' "$f")" = "$6" ] || _osrc_jq_set "$f" --arg s "$6" '.head_src=$s'
  _osrc_jq_set "$f" --argjson now "$now" '.last_poll_ts=$now | .last_ok_ts=$now | .err_count=0 | .err_kind="" | .err_msg=""'
  rm -f "$OSRC_HOME/remote/.ev/$id"/pollfail* 2>/dev/null
  if [ -n "$head" ]; then
    _osrc_jq_set "$f" --arg pb "$branch" '.branch_deleted=false | .seen_branch=true | .poll_branch=$pb'
  elif [ "$(jq -r '.seen_branch' "$f")" = true ]; then
    _osrc_jq_set "$f" '.branch_deleted=true'
  fi
}

# Keep the old head until every lookup for the new tip has succeeded.
_osrc_lane_evidence_error() {
  local kind=net
  [ "$1" != 75 ] || return 75
  if [ "$transport" = gh ]; then
    kind="$(_osrc_gh_err_kind "$2")"
    [ "$kind" != missing ] || kind=net
  fi
  _osrc_lane_poll_err "$id" "$f" "$now" "$kind" "$2"
}

_osrc_lane_poll_locked() { # <id> <json> <now> [background|force]
  local id="$1" f="$2" now="$3" transport branch url prev head="" msg="" err="" out rc=0 kind="" ready=false
  local marker names cache sha7
  local mode=interactive
  [ "${4:-}" != background ] || mode=turn
  transport="$(jq -r '.transport' "$f")"; branch="$(jq -r '.branch' "$f")"; url="$(jq -r '.url' "$f")"
  prev="$(jq -r '.head // ""' "$f")"; marker="$(jq -r '.ready_marker' "$f")"
  names=""
  local prim="$branch" pass=1 lsout=""
  while :; do
  head=""; msg=""; names=""; rc=0
  if [ "$transport" = gh ]; then
    have gh || { _osrc_lane_poll_err "$id" "$f" "$now" auth "gh CLI not installed or not on PATH"; return 0; }
    out="$(_osrc_gh_read "$id" "$mode" "$now" "repos/$url/commits/$branch" 2>"$f.err")" || rc=$?
    err="$(cat "$f.err" 2>/dev/null)"; rm -f "$f.err"
    [ "$rc" != 75 ] || return 75
    [ "$mode" != turn ] || mode=follow
    if [ "$rc" -ne 0 ]; then
      kind="$(_osrc_gh_err_kind "$err")"
      if [ "$kind" = missing ]; then head=""; rc=0; else _osrc_lane_poll_err "$id" "$f" "$now" "$kind" "$err"; return 0; fi
    else
      head="$(printf '%s' "$out" | jq -r '.sha // ""')"
      msg="$(printf '%s' "$out" | jq -r '.commit.message // ""')"
      names="$(printf '%s' "$out" | jq -r '.files[]?.filename' 2>/dev/null)"
    fi
  else
    # one call covers the lane branch and the session's own claude/<id>-* branch
    if [ "$pass" = 1 ]; then
      lsout="$(_osrc_net git ls-remote "$url" "refs/heads/$branch" "refs/heads/claude/$id-*" 2>"$f.err")" || rc=$?
      err="$(cat "$f.err" 2>/dev/null)"; rm -f "$f.err"
      if [ "$rc" -ne 0 ]; then _osrc_lane_poll_err "$id" "$f" "$now" net "$err"; return 0; fi
    fi
    head="$(printf '%s\n' "$lsout" | awk -v r="refs/heads/$branch" '$2==r{print $1; exit}')"
  fi
  # Claude cloud sessions sometimes push only to their own claude/<id>-<suffix> branch: when the
  # lane branch is absent, look for that one and follow it (a READY marker there counts).
  if [ -z "$head" ] && [ "$pass" = 1 ]; then
    pass=2; branch="$(_osrc_lane_alt_branch "$id" "$f" "$transport" "$url" "$lsout" "$mode" "$now")" || return 75
    # a lane branch seen before and now gone is "deleted", not a cue to adopt another branch
    [ "$(jq -r '.seen_branch' "$f")" != true ] || [ "$branch" = "$(jq -r '.poll_branch // ""' "$f")" ] || branch=""
    [ -n "$branch" ] && [ "$branch" != "$prim" ] && continue
    branch="$prim"
  fi
  break
  done
  # A lane added with a local clone may have committed READY there without pushing (lib/handin_local.sh).
  local ltip=""
  if type _osrc_lane_local_tip >/dev/null 2>&1 && ltip="$(_osrc_lane_local_tip "$f" "$prim" "$head")"; then
    head="$ltip"; branch="$prim"; transport=git
  fi
  if [ -z "$head" ] || [ "$head" = "$prev" ]; then
    _osrc_lane_poll_ok "$id" "$f" "$now" "$head" "$branch" "${ltip:+local}"
    return 0
  fi

  # head moved: find the commit message and READY evidence for the NEW tip
  if [ "$transport" != gh ]; then
    cache="$(_osrc_lane_cache "$id" "$f" "$branch" "${ltip:+local}")" || { _osrc_lane_poll_err "$id" "$f" "$now" net "fetch of $branch failed: $(tail -1 "$OSRC_HOME/remote/$id.fetch.err" 2>/dev/null)"; return 0; }
    msg="$(git --git-dir="$cache" log -1 --format=%B "$head" 2>/dev/null)" || { _osrc_lane_evidence_error 1 "cannot read commit"; return; }
    # files the TIP COMMIT added or changed (not the whole tree): a READY file committed once must not
    # make every later push READY. The gh path gets the same list from the commits response (.files).
    names="$(git --git-dir="$cache" diff-tree --no-commit-id --name-only -r --root "$head" 2>/dev/null)" || { _osrc_lane_evidence_error 1 "cannot read changed paths"; return; }
  fi
  if _osrc_msg_ready "$msg" "$marker" || grep -qxE "$marker|$id\\.$marker" <<<"$names"; then
    ready=true
  fi
  # A push that writes the lane's own <id>.READY or <id>.RESULT onto a tree carrying both (a RESULT
  # committed after its READY, or both landing between two polls) is READY at this head: queued for
  # review like any READY tip, so it is neither stalled nor left with nobody woken.
  local tree=""
  if [ "$ready" != true ] && grep -qxF -e "$id.READY" -e "$id.RESULT" <<<"$names"; then
    if [ "$transport" = gh ]; then
      tree="$(_osrc_gh_read "$id" "$mode" "$now" "repos/$url/git/trees/$head" --jq '.tree[].path' 2>&1)" || { _osrc_lane_evidence_error "$?" "$tree"; return; }
    else
      tree="$(git --git-dir="$cache" ls-tree --name-only "$head" 2>/dev/null)" || { _osrc_lane_evidence_error 1 "cannot read tree"; return; }
    fi
    grep -qxF "$id.READY" <<<"$tree" && grep -qxF "$id.RESULT" <<<"$tree" && ready=true
  fi
  # A READY head whose RESULT reports a failing rc is a failed lane, not one to review. The RESULT is
  # read at the head whatever commit added it (one committed before a later READY counts too); READY
  # heads are rare, so this is one extra call per hand-in. A missing RESULT reads as no rc.
  local rrc=""
  if [ "$ready" = true ]; then
    if [ "$transport" = gh ]; then
      rrc="$(_osrc_gh_read "$id" "$mode" "$now" -H 'Accept: application/vnd.github.raw' "repos/$url/contents/$id.RESULT?ref=$head" 2>"$f.err")" || rc=$?
      err="$(cat "$f.err" 2>/dev/null)"; rm -f "$f.err"
      if [ "$rc" != 0 ]; then
        # A missing-file response cannot override positive evidence at this tip.
        if [ "$rc" = 75 ] || { [ "$err" != "HTTP 404" ] && [ "$err" != "Not Found" ]; } ||
           grep -qxF "$id.RESULT" <<<"$tree" ||
           jq -e --arg file "$id.RESULT" 'any(.files[]?; .filename==$file and .status!="removed")' <<<"$out" >/dev/null; then
          _osrc_lane_evidence_error "$rc" "$err"; return
        fi
        rrc=""
      fi
    else
      tree="$(git --git-dir="$cache" ls-tree --name-only "$head" -- "$id.RESULT" 2>/dev/null)" || { _osrc_lane_evidence_error 1 "cannot locate RESULT"; return; }
      if [ -n "$tree" ]; then
        rrc="$(git --git-dir="$cache" show "$head:$id.RESULT" 2>/dev/null)" || { _osrc_lane_evidence_error 1 "cannot read RESULT"; return; }
      fi
    fi
    rrc="$(sed -n '2s/^rc=\([0-9][0-9]*\).*/\1/p' <<<"$rrc")"
    if [ -z "$rrc" ] || [ "$rrc" -eq 0 ] 2>/dev/null; then rrc=""; else ready=false; fi
  fi
  _osrc_lane_poll_ok "$id" "$f" "$now" "$head" "$branch" "${ltip:+local}"
  sha7="${head:0:7}"
  _osrc_jq_set "$f" --arg head "$head" --arg msg "$(printf '%s' "$msg" | head -1 | cut -c1-160)" \
    --argjson now "$now" --argjson ready "$ready" --arg rrc "$rrc" \
    '.head=$head | .head_msg=$msg | .last_push_ts=$now | .head_ready=$ready | .result_rc=$rrc'
  # a push invalidates reviews of older heads, whether or not the new head is READY
  type _osrc_review_supersede >/dev/null 2>&1 && _osrc_review_supersede "$id" "$head"
  if [ "$ready" = true ]; then
    _osrc_jq_set "$f" --argjson now "$now" --arg head "$head" '.ready_head=$head | .ready_ts=$now'
    _osrc_lane_check_and_enqueue "$id" "$f" "$head" "$now"
  elif [ -z "$rrc" ] && type _osrc_review_item_exists_for_lane >/dev/null 2>&1 \
       && [ "${OSRC_REVIEW_REREVIEW_ANY:-0}" = 1 ] && _osrc_review_item_exists_for_lane "$id"; then
    _osrc_lane_check_and_enqueue "$id" "$f" "$head" "$now"
  else
    # No check runs for a tip that is not READY: a review it already has counts again at once.
    if [ -z "$rrc" ] && type _osrc_review_item_known >/dev/null 2>&1 && _osrc_review_item_known "$id" "$head"; then
      _osrc_jq_set "$f" --arg h "$head" '.review_due=$h'; _osrc_lane_review_pass "$id" "$f"
    fi
    if ! declare -F osrc_proof_observe >/dev/null; then :
    elif [ -n "$rrc" ]; then osrc_proof_observe ready "$id" "" "$head" "" "$rrc"
    else osrc_proof_observe push "$id" "" "$head" "" pending; fi
  fi
  return 0
}

# <id> <json> <transport> <url> [ls-remote output] -> the session's own branch claude/<id>-<suffix>
# (the remote, else the name in the launch log), or nothing. Ownership is exact: a branch that a
# longer registered lane id also names (lane `a` vs `a-r2` and claude/a-r2-x) is never adopted.
_osrc_lane_alt_branch() {
  local id="$1" f="$2" transport="$3" url="$4" lsout="${5:-}" c logc remote="" pb
  pb="$(jq -r '.poll_branch // ""' "$f" 2>/dev/null)"
  case "$pb" in claude/*) printf '%s' "$pb"; return 0 ;; esac
  logc="$(grep -oE "claude/$id-[A-Za-z0-9._-]+" "$OSRC_HOME/cloud/$id.launch.log" 2>/dev/null | tail -1)"; logc="${logc%.}"
  if [ "$transport" = gh ]; then
    local refs=""
    if have gh; then
      refs="$(_osrc_gh_read "$id" "${6:-interactive}" "${7:-$(_osrc_now)}" "repos/$url/git/matching-refs/heads/claude/$id-" 2>/dev/null)" || { [ "$?" != 75 ] || return 75; }
      remote="$(jq -r '.[].ref' <<<"$refs" 2>/dev/null)" || remote=""
    fi
  else
    remote="$(printf '%s\n' "$lsout" | awk '{print $2}')"
  fi
  remote="$(printf '%s\n' "$remote" | sed 's#^refs/heads/##')"
  # The launch-log name is preferred, but only a branch the remote really has counts: a wrapped,
  # truncated or stale log name must never hide the real one.
  for c in $logc $remote; do
    grep -qxF -- "$c" <<<"$remote" || continue
    _osrc_lane_owns_branch "$id" "$c" && { printf '%s' "$c"; return 0; }
  done
  return 0
}
_osrc_lane_owns_branch() { # <id> <branch>: claude/<id>-<suffix> and no longer registered id claims it
  local id="$1" b="$2" o
  case "$b" in "claude/$id-"?*) ;; *) return 1 ;; esac
  for o in $(_osrc_remote_ids); do
    [ "${#o}" -gt "${#id}" ] || continue
    case "$b" in "claude/$o-"?*) return 1 ;; esac
  done
  return 0
}

# ONE marker rule, shared with the done contract (lib/done.sh, _osrc_done_marker_hit) when loaded: the
# marker must be a whole word at the START or END of the commit SUBJECT line, and a marker negated
# by "not" never counts. Body text and mid-subject mentions ("docs: explain the READY marker",
# "wip: not READY, tests red") do not make a lane READY. The local copy below is that same rule for
# when done.sh is not loaded.
_osrc_msg_ready() { # <commit message> <marker>
  local subj; subj="$(printf '%s' "$1" | head -1)"
  if type _osrc_done_marker_hit >/dev/null 2>&1; then _osrc_done_marker_hit "$subj" "$2"; else _osrc_marker_hit_local "$subj" "$2"; fi
}
_osrc_marker_hit_local() { # <subject> <marker>
  local subj="$1" marker="$2" rest pre pt
  [ -n "$subj" ] && [ -n "$marker" ] || return 1
  case "$subj" in
    "$marker"*) rest="${subj#"$marker"}"; case "$rest" in ''|[!A-Za-z0-9_]*) return 0 ;; esac ;;
  esac
  case "$subj" in
    *"$marker")
      pre="${subj%"$marker"}"
      case "$pre" in ''|*[!A-Za-z0-9_]) ;; *) return 1 ;; esac
      pt="${pre%"${pre##*[![:space:]]}"}"
      printf '%s' "$pt" | grep -qiE '(^|[^a-z0-9_])not$' && return 1
      return 0 ;;
  esac
  return 1
}

# Poll failure bookkeeping. auth, rate-limit and a lost working directory (cwd) are reported on the
# FIRST occurrence (silence is the failure we are fixing); other errors after OSRC_REMOTE_ERR_MAX in
# a row. Either way the event is `poll-failed`, and the lane is never called stalled on stale data.
_osrc_lane_poll_err() { # <id> <json> <now> <kind> <msg>
  local f="$2" now="$3" kind="$4" msg
  msg="$(printf '%s' "$5" | tr '\n\r' '  ' | cut -c1-200)"
  case "$msg" in *"Unable to read current working directory"*) kind=cwd ;; esac
  _osrc_jq_set "$f" --argjson now "$now" --arg k "$kind" --arg m "$msg" \
    '.last_poll_ts=$now | .err_count=((.err_count // 0) + 1) | .err_kind=$k | .err_msg=$m'
}

# Done contract: run `--done-when check:"CMD"` on the READY sha in a throwaway worktree before the
# reviewer is spent on it. The check runs in the BACKGROUND, detached from the caller's pipes, so
# osrc_remote_events never blocks on it: the lane reads `live` with check.state=running until the
# runner writes its own result, which the next poll collects. Pass -> enqueue; fail or a dead
# runner -> `failed` event, no review spent. NOTE the command executes code pushed by the remote lane,
# on this machine, with the user's own rights and no sandbox.
_osrc_lane_check_and_enqueue() { # <id> <json> <head> <now>
  local id="$1" f="$2" head="$3" now="$4" check _PR_REMOTE_BASE="" _PR_REMOTE_DETECTED=""
  check="$(jq -r '.done_when // ""' "$f")"
  if [ -z "$check" ] && type osrc_proof_remote_ready >/dev/null 2>&1; then
    osrc_proof_remote_ready "$id" "$f" "$head"; case $? in 0) check="$_PR_REMOTE_CHECK" ;; 2) _osrc_jq_set "$f" --arg h "$head" '.proof_back=$h'; return 0 ;; esac   # lib/proof.sh
  fi
  # review_due is the retry record of a head no check runs for: a busy queue must not lose its review.
  _osrc_jq_set "$f" --arg h "$([ -n "$check" ] || printf '%s' "$head")" '.review_due=$h'
  if [ -n "$check" ]; then _osrc_lane_check_start "$id" "$f" "$head" "$now" "$check"; return 0; fi
  _osrc_lane_review_pass "$id" "$f"
}

_osrc_lane_token() { python3 -I -c 'import uuid; print(uuid.uuid4().hex)'; }

_osrc_lane_check_start() { # <id> <json> <head> <now> <command>
  local id="$1" f="$2" head="$3" now="$4" check="$5" cache log rcfile pid run reg dir
  reg="$(jq -r '.registration // ""' "$f")"
  if [ -z "$reg" ]; then
    # Upgrade a legacy lane only when launching its next check. Its old runner can still finish.
    reg="$(_osrc_lane_token)" && _osrc_jq_set "$f" --arg r "$reg" '.registration=$r' || return 1
  fi
  dir="$OSRC_HOME/remote/checks/$id"
  if ! _osrc_checks_safe "$id" || ! run="$(_osrc_lane_token)" || ! mkdir -p "$dir" || ! cache="$(_osrc_lane_cache "$id" "$f")"; then
    ! declare -F osrc_proof_observe >/dev/null || osrc_proof_observe ready "$id" "" "$head" "" 125
    _osrc_jq_set "$f" --arg h "$head" --argjson now "$now" '.check={head:$h,state:"done",rc:125,ts:$now,log:"",pid:0,why:"could not prepare the branch for the check"}'
    return 0
  fi
  run="$reg-$run"; log="$dir/$run.check.log"; rcfile="$dir/$run.rc"
  _osrc_jq_set "$f" --arg h "$head" --argjson now "$now" --arg log "$log" --arg run "$run" \
    '.check={head:$h,state:"running",rc:null,ts:$now,log:$log,pid:0,why:"",run:$run}' || return 1
  ( ! type _osrc_disk_close_fds >/dev/null 2>&1 || _osrc_disk_close_fds; trap '' HUP; _osrc_lane_check_run "$id" "$cache" "$head" "$check" "$log" "$rcfile" "$run" "$reg" ) </dev/null >/dev/null 2>&1 &
  pid=$!
  local start
  start="$(TZ=UTC0 _pid_start_identity "$pid" 2>/dev/null)" || start=""
  disown 2>/dev/null || true
  _osrc_jq_set "$f" --argjson pid "$pid" --arg start "$start" '.check.pid=$pid | .check.pid_start=$start'
}

_osrc_lane_owns_check() { # <lane> <registration> <run>
  jq -e --arg reg "$2" --arg run "$3" '
    (.registration // "") == $reg and .check.run == $run and .check.state == "running"
  ' "$(_osrc_lane_json "$1")" >/dev/null 2>&1
}

_osrc_lane_check_run() { # <id> <cache> <head> <command> <log> <rcfile> <run> <registration>
  local id="$1" cache="$2" head="$3" check="$4" log="$5" rcfile="$6" run="${7:-}" wt rc=0 own=""
  local _PR_REGISTRATION="$8" _PR_RUN="$run"
  _osrc_lane_owns_check "$id" "$8" "$run" || return 0
  wt="$OSRC_HOME/remote/checks/$id/$run"
  local -x _OSRC_CHECK_LANE; _OSRC_CHECK_LANE="$(_osrc_lane_json "$id")"
  _osrc_checks_safe "$id" "$wt" || return 125
  if git --git-dir="$cache" worktree add -q --detach "$wt" "$head" >"$log" 2>&1; then
    own="$(ls -di "$wt" 2>/dev/null)"
    if ! _osrc_lane_owns_check "$id" "$8" "$run"; then rc=125
    elif type osrc_proof_remote_run >/dev/null 2>&1; then osrc_proof_remote_run "$id" "$wt" "$head" "$check" "$log" "$cache" || rc=$?
    else _osrc_run_timeout "${OSRC_CHECK_TIMEOUT:-900}" "$wt" "$check" >>"$log" 2>&1 || rc=$?; fi
    # `lane rm` took the folder: no result to leave, and one there now belongs to a newer check of the same lane
    _osrc_checks_safe "$id" "$wt" || return 125
    [ -n "$own" ] && [ "$(ls -di "$wt" 2>/dev/null)" = "$own" ] || { [ -e "$wt" ] || rm -f "$log"; return 0; }
    git --git-dir="$cache" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
  else
    rc=125
    _osrc_lane_owns_check "$id" "$8" "$run" || return 0
    ! declare -F osrc_proof_observe >/dev/null || osrc_proof_observe ready "$id" "$cache" "$head" "" 125
  fi
  # Even a replacement after this read has a different result path.
  _osrc_lane_owns_check "$id" "$8" "$run" || return 0
  printf '%s %s' "$rc" "$run" > "$rcfile.tmp" && mv -f "$rcfile.tmp" "$rcfile"
}

_osrc_lane_check_result() { # <rcfile> <run> -> sets the caller's rc; rc 1 when this run has left no result yet
  rc=""; by=""; read -r rc by 2>/dev/null < "$1"
  [ -n "$rc" ] && [ "$by" = "$2" ]
}

_osrc_lane_check_collect() { # <id> <json> <now>   (called under the lane lock)
  local id="$1" f="$2" head sha7 rcfile rc="" pid run by=""
  if jq -e '(.review_due // "") != ""' "$f" >/dev/null; then _osrc_lane_review_pass "$id" "$f"; fi
  case "$(jq -r '.check.state // ""' "$f")" in
    running) ;;
    done) _osrc_lane_review_pass "$id" "$f"; return ;;
    *) return 0 ;;
  esac
  head="$(jq -r '.check.head' "$f")"; sha7="${head:0:7}"; pid="$(jq -r '.check.pid // 0' "$f")"; run="$(jq -r '.check.run // ""' "$f")"
  if jq -e '.registration != null' "$f" >/dev/null; then rcfile="$OSRC_HOME/remote/checks/$id/$run.rc"
  else rcfile="$OSRC_HOME/remote/$id-$sha7.rc"; fi
  _osrc_lane_check_result "$rcfile" "$run" || {
    # runner gone without a result (killed, reaped by a sandbox)? say so instead of waiting forever
    local why="check runner died before writing a result" limit="${OSRC_CHECK_TIMEOUT:-900}"
    local start="" live="" grace=1
    if [ "$pid" -gt 0 ] 2>/dev/null; then
      start="$(jq -r '.check.pid_start // ""' "$f")"
      if kill -0 "$pid" 2>/dev/null; then
        live="$(TZ=UTC0 _pid_start_identity "$pid" 2>/dev/null)" || live=""
        if [ -n "$start" ] && [ "$live" = "$start" ]; then return 0; fi
        if [ -n "$start" ] && [ -n "$live" ]; then grace=0; fi
      else grace=0; fi
      why="check runner died or changed identity before writing a result"
    fi
    if [ "$grace" = 1 ]; then
      # No pid: the poller may have died between publishing running and linking the child.
      # No start time to compare (Git Bash, or a check begun by an older version): trust the pid until the
      # time limit, twice over: one run can hold the repo's own check and the lane's.
      case "$limit" in ''|*[!0-9]*) limit=900 ;; esac
      if jq -e --arg now "$3" --arg limit "$limit" '
        .check.ts | numbers | select(. <= ($now|tonumber))
        | . + 2 * ($limit|tonumber) + 60 > ($now|tonumber)' "$f" >/dev/null; then return 0; fi
      why="check runner could not be confirmed and recorded no result"
    fi
    if ! _osrc_lane_check_result "$rcfile" "$run"; then
      _osrc_jq_set "$f" --arg why "$why" '.check.state="done" | .check.rc=125 | .check.why=$why'
      ! declare -F osrc_proof_observe >/dev/null || osrc_proof_observe ready "$id" "" "$head" "" cancelled
    fi
    return 0
  }
  case "$rc" in ''|*[!0-9]*) rc=125 ;; esac
  _osrc_jq_set "$f" --argjson rc "$rc" '.check.state="done" | .check.rc=$rc' || return 1
  [ "$rc" -eq 0 ] || ! type osrc_proof_sendback >/dev/null 2>&1 || OSRC_PROOF_NO_SEND=1 osrc_proof_sendback "$id" "proof failed on ${sha7}: $(osrc_proof_stamp "$id")" "remote:$head" counted
  [ "$rc" -ne 0 ] || _osrc_lane_review_pass "$id" "$f"
}

# The durable pass (or review_due) is the retry record. Only a missing or still stale item needs repair.
_osrc_lane_review_pass() {
  local head
  declare -F _osrc_review_enqueue >/dev/null || return 0
  head="$(jq -er 'select(((.check.state=="done" and .check.rc==0 and .head==.check.head) or (.review_due // "")==.head)
    and .branch_deleted!=true and (.result_rc // "")=="" and .proof_back!=.head)
    | .head | strings | select(length>0)' "$2")" || return 0
  ! _osrc_review_settled "$1" "$head" || return 0
  _osrc_review_enqueue "$1" "$head" "$(jq -r '.brief // ""' "$2")" auto >/dev/null 2>&1 || true
}

# ---- state + events ----------------------------------------------------------------------------
osrc_remote_state() { # <id> -> live|ready|done|failed|gone  (cache only: no network, safe in hooks)
  local f; f="$(_osrc_lane_json "$1")"; [ -f "$f" ] || { printf gone; return 0; }
  if _osrc_remote_rec "$f"; then _osrc_remote_state_rec "$1"; else printf failed; fi   # unreadable record
}
# The lane file in ONE jq (it was ~14 per lane per pass, also when the poll was throttled): sets _RR_*.
# \037 separates; tabs and newlines inside values become spaces. _OSRC_RR_DEF/_OSRC_RR_ROW are also
# run over many lane files in one jq (lib/owner_state.sh, the stop guard's batch).
_OSRC_RR_DEF='def c: (if type == "string" then . else tojson end) | gsub("[\t\n\u001f]"; " ");'
_OSRC_RR_ROW='[(.head // ""), (.err_count // 0), (.err_kind // ""), (.branch_deleted // false), (.check.head // ""), (.check.state // ""),
     (.check.rc // 0), (.proof_back // ""), (.head_ready // false), (.ready_head // ""), (.poll_branch // .branch // ""),
     (.head_msg // ""), (.seen_branch // false), (.created_ts // 0), (.last_poll_ts // 0), (.last_push_ts // .created_ts // 0),
     (.session_ref // ""), (.result_rc // ""), (.registration // "")] | map(c) | join("\u001f")'
_osrc_remote_rec() { # <json>
  local l; IFS= read -r l < <(jq -r "$_OSRC_RR_DEF $_OSRC_RR_ROW" "$1" 2>/dev/null) || return 1
  _osrc_remote_rec_set "$l"
}
_osrc_remote_rec_set() { # <one \037-separated record line>
  IFS=$'\037' read -r _RR_head _RR_errn _RR_errk _RR_del _RR_chead _RR_cstate _RR_crc _RR_proofb _RR_hready _RR_readyh \
    _RR_pbranch _RR_msg _RR_seen _RR_created _RR_lastpoll _RR_lastpush _RR_ref _RR_rrc _RR_registration <<<"$1"
  _RR_errn="${_RR_errn:-0}"; _RR_crc="${_RR_crc:-0}"
  case "$_RR_created" in ''|*[!0-9]*) _RR_created=0 ;; esac; case "$_RR_lastpush" in ''|*[!0-9]*) _RR_lastpush="$_RR_created" ;; esac
}
_osrc_remote_rec_or_say() { # <id> <json> <renotify>: _osrc_remote_rec, else one `failed` per window
  _osrc_remote_rec "$2" && return 0
  _osrc_ev_due "$1" unreadable "$3" && _osrc_emit failed "$1" "lane record unreadable: $2" "jq . $(_osrc_q "$2")"
  return 1
}
_osrc_remote_state_rec() { # <id>: osrc_remote_state from the _RR_* record
  local id="$1" v ch_state=""
  if [ "$_RR_del" = true ]; then   # deleting a branch after its merge is tidy, not a failure
    if type _osrc_review_head_landed >/dev/null 2>&1 && _osrc_review_head_landed "$id" "$_RR_head"; then printf done; else printf failed; fi
    return 0
  fi
  [ "$_RR_chead" = "$_RR_head" ] && ch_state="$_RR_cstate"
  if [ "$ch_state" = done ] && [ "$_RR_crc" != 0 ]; then printf failed; return 0; fi
  [ -z "$_RR_rrc" ] || { printf failed; return 0; }   # the head's RESULT reports a failing rc
  [ -z "$_RR_head" ] || [ "$_RR_proofb" != "$_RR_head" ] || { printf live; return 0; }   # sent back for proof
  if [ "$_RR_hready" = true ]; then
    [ "$ch_state" != running ] || { printf live; return 0; }     # done-when check still running
    v=""; type _osrc_review_verdict_for >/dev/null 2>&1 && v="$(_osrc_review_verdict_for "$id" "$_RR_head")"
    # CHANGES: the ball is back with the lane, so it is live (and gets a stall clock from the verdict)
    case "$v" in MERGE|BLOCK) printf done; return 0 ;; CHANGES) printf live; return 0 ;; esac
    # An item closed as merged means this head already landed: the lane is done, not ready.
    type _osrc_review_item_closed_merged >/dev/null 2>&1 && _osrc_review_item_closed_merged "$id" "$_RR_head" && { printf done; return 0; }
    printf ready; return 0
  fi
  printf live
}

_osrc_remote_ids() { local p; for p in "$OSRC_HOME"/remote/*.json; do [ -f "$p" ] && basename "$p" .json; done; }

# Prints EVENT/NEXT pairs for every registered remote lane, plus the review queue's. Never blocks.
osrc_remote_events() {
  have jq || return 0
  _osrc_cwd_safe
  local id f now stall renotify head sha7 st last_move vts errn errk poll_rc
  now="$(_osrc_now)"
  stall="$(_osrc_mins "${OSRC_REMOTE_STALL:-90}")"
  renotify="$(_osrc_mins "${OSRC_RENOTIFY_MIN:-15}")"
  for id in $(_osrc_remote_ids); do
    f="$(_osrc_lane_json "$id")"
    poll_rc=0
    _osrc_remote_rec_or_say "$id" "$f" "$renotify" || continue
    # Throttled and no check result to collect: the poll would only take and drop its lock.
    case "$_RR_lastpoll" in ''|*[!0-9]*) _RR_lastpoll=0 ;; esac
    if [ $(( now - _RR_lastpoll )) -lt "${OSRC_REMOTE_POLL_SECS:-60}" ] && [ "$_RR_cstate" != running ] &&
       { [ "$_RR_cstate" != done ] || [ "$_RR_crc" != 0 ] || [ "$_RR_chead" != "$_RR_head" ] ||
         [ -n "$(_osrc_review_item_state "$id" "$_RR_head")" ]; }; then :
    else
      _osrc_lane_poll "$id" "" events || poll_rc=$?
      _osrc_remote_rec_or_say "$id" "$f" "$renotify" || continue
    fi
    head="$_RR_head"; sha7="${head:0:7}"
    # poll trouble: auth / rate limit / lost cwd at once, anything else after N consecutive failures;
    # once per reason per failure episode (a good poll clears the keys)
    errn="$_RR_errn"; errk="$_RR_errk"
    if [ "$errn" -gt 0 ] 2>/dev/null && { [ "$errk" = auth ] || [ "$errk" = rate ] || [ "$errk" = cwd ] || [ "$errn" -ge "${OSRC_REMOTE_ERR_MAX:-5}" ]; }; then
      _osrc_lane_poll_failed "$id" "$f" "$errn" "$errk"
    fi
    if [ "$_RR_del" = true ] && [ "$(_osrc_remote_state_rec "$id")" = failed ] && _osrc_ev_due "$id" deleted "$renotify"; then
      _osrc_emit failed "$id" "branch $_RR_pbranch was deleted from the remote, and no merge of ${sha7:-it} was found" "$(_osrc_self) lane show $id"
    fi
    if [ -n "$head" ] && [ "$_RR_chead" = "$head" ] && [ "$_RR_cstate" = done ] \
       && [ "$_RR_crc" != 0 ] && _osrc_ev_due "$id" "checkfail:$head" "$renotify"; then
      _osrc_emit failed "$id" "done-when check failed on $sha7 (rc=$_RR_crc$(jq -r '.check.why // "" | if . == "" then "" else ", " + . end' "$f")), no review spent$(type osrc_proof_remote_note >/dev/null 2>&1 && osrc_proof_remote_note "$id"); log $(jq -r '.check.log' "$f")" "$(nx=""; ! type osrc_proof_remote_next >/dev/null 2>&1 || nx="$(osrc_proof_remote_next "$id")"; [ -n "$nx" ] && printf '%s' "$nx" || printf 'tail -40 %s' "$(_osrc_q "$(jq -r '.check.log' "$f")")")"
    fi
    if [ -n "$head" ] && [ -n "$_RR_rrc" ] && _osrc_ev_due "$id" "resultrc:$head" 0; then
      _osrc_emit failed "$id" "READY $sha7 on $_RR_pbranch, but its $id.RESULT reports rc=$_RR_rrc: not queued for review" "$(_osrc_self) lane show $id"
    fi
    if [ -n "$head" ] && [ "$_RR_proofb" = "$head" ] && _osrc_ev_due "$id" "proofback:$head" "$renotify"; then
      _osrc_emit failed "$id" "READY $sha7 not reviewed: $(osrc_proof_gate "$id" "$head")$(osrc_proof_remote_note "$id")" "$(osrc_proof_remote_next "$id")"
    fi
    st="$(_osrc_remote_state_rec "$id")"
    # backstop: READY with no live review item for this head (removed and re-added lane, dropped or
    # lost item) is the "sat READY for hours" class. Say so instead of staying quiet.
    if [ "$st" = ready ] && [ -n "$head" ] && type _osrc_review_item_state >/dev/null 2>&1; then
      case "$(_osrc_review_item_state "$id" "$head")" in
        queued|inflight|verdict|closed)
          if [ "$_RR_readyh" = "$head" ] && _osrc_ev_due "$id" "ready:$head:$_RR_registration" 0; then
            _osrc_emit done "$id" "READY $sha7 on $_RR_pbranch: $_RR_msg (queued for review)" "$(_osrc_next_for_ready)"
          fi ;;
        *) if _osrc_ev_due "$id" "noitem:$head" "$renotify"; then
             _osrc_emit unreviewed "$id" "READY $sha7 has no review item queued, in flight or finished" "$(_osrc_review_requeue_cmd "$id" "$head")"
           fi ;;
      esac
    fi
    # A deferred poll cannot establish that a branch is still missing or stalled.
    [ "$poll_rc" != 75 ] || continue
    # A lane that has not pushed: "never started" (failed) only when the launch reported no session.
    # Cloud lanes often push only when done, so a lane whose launch reported a session is `stalled`,
    # not failed, and says so again every stall interval: nothing here checks that the session lives.
    if [ "$st" = live ] && [ -z "$head" ] && [ "$errn" = 0 ] && [ "$_RR_seen" != true ] && _osrc_lane_never_started "$_RR_created" "$now" \
       && ! { type _sv_target_stopped >/dev/null 2>&1 && _sv_target_stopped "$id"; }; then
      if [ -n "$_RR_ref" ]; then
        _osrc_ev_due "$id" neverstarted "${stall:-0}" && _osrc_emit stalled "$id" "no push yet after $(( (now - _RR_created) / ${OSRC_TIME_UNIT:-60} ))m (the launch reported session ${_RR_ref#url:}; cloud lanes often push only when done)" "$(_osrc_self) lane show $id"
      elif _osrc_ev_due "$id" neverstarted 0; then
        _osrc_emit failed "$id" "never started: no push to $(jq -r .branch "$f") after $(( (now - _RR_created) / ${OSRC_TIME_UNIT:-60} ))m$(_osrc_lane_vehicle_note "$id" "$f")" "$(_osrc_self) lane show $id"
      fi
    fi
    # a lane whose last poll failed is "can't check" (poll-failed above), never stalled on stale data
    if [ "$st" = live ] && [ "$errn" = 0 ] && [ -n "$stall" ] && [ "$stall" -gt 0 ] \
       && { [ -n "$head" ] || [ "$(_osrc_mins "${OSRC_REMOTE_NEVER_START:-45}")" -le 0 ]; }; then
      last_move="$_RR_lastpush"; vts="$(type _osrc_review_last_verdict_ts >/dev/null 2>&1 && _osrc_review_last_verdict_ts "$id" || echo 0)"
      [ "$vts" -gt "$last_move" ] 2>/dev/null && last_move="$vts"
      if [ $(( now - last_move )) -ge "$stall" ] && ! { type _sv_target_stopped >/dev/null 2>&1 && _sv_target_stopped "$id"; } \
         && _osrc_ev_due "$id" stalled "$stall"; then
        _osrc_emit stalled "$id" "no push on $_RR_pbranch for $(( (now - last_move) / ${OSRC_TIME_UNIT:-60} ))m (head ${sha7:-none}, last: $_RR_msg)" "$(_osrc_self) lane show $id" "$last_move"
      fi
    fi
  done
  type osrc_review_events >/dev/null 2>&1 && osrc_review_events
  type osrc_proof_events >/dev/null 2>&1 && osrc_proof_events   # lib/proof.sh: lanes stopped by a pin mismatch
  return 0
}

_osrc_lane_poll_failed() { # <id> <json> <err-count> <kind>: EVENT poll-failed, NEXT names the fix
  local id="$1" f="$2" n="$3" k="$4" m nx
  m="$(jq -r '.err_msg // ""' "$f")"
  _osrc_ev_due "$id" "pollfail:$k:$(printf '%s' "$m" | tr -d '0-9' | cksum | awk '{print $1}')" 0 || return 0
  case "$k" in
    auth) nx="gh auth status" ;;
    rate) nx="gh api rate_limit --jq .rate" ;;
    cwd) nx="cd $(_osrc_q "$OSRC_HOME") && $(_osrc_self) lane poll $id   # the poller's folder was deleted: run it from one that exists" ;;
    *) nx="$(_osrc_self) lane poll $id" ;;
  esac
  _osrc_emit poll-failed "$id" "can't check $_RR_pbranch ($k, ${n}x): $m" "$nx"
}

# Last sign the lane moved: its last push or its last review verdict, whichever is later. ONE rule
# for `lane events` (stalled) and `lane ls` (stale).
_osrc_lane_last_move() { # <id> <json>
  local lm vts
  lm="$(jq -r '.last_push_ts // .created_ts' "$2")"
  vts="$(type _osrc_review_last_verdict_ts >/dev/null 2>&1 && _osrc_review_last_verdict_ts "$1" || echo 0)"
  [ "$vts" -gt "$lm" ] 2>/dev/null && lm="$vts"
  printf '%s' "$lm"
}

# Counts as working: live, and it pushed or got a verdict within a day. A branch nobody touches stays on
# `lane ls` as stale until `lane rm`, but it must not keep a finished project looking busy.
_osrc_lane_moving() { # <id>
  [ "$(osrc_remote_state "$1" 2>/dev/null)" = live ] || return 1
  [ $(( $(_osrc_now) - $(_osrc_lane_last_move "$1" "$(_osrc_lane_json "$1")") )) -lt 86400 ]
}

# A lane that has not pushed within OSRC_REMOTE_NEVER_START minutes (default 45) never started.
_osrc_lane_never_started() { # <created-epoch|json> <now>
  local t c="$1"; t="$(_osrc_mins "${OSRC_REMOTE_NEVER_START:-45}")"
  case "$c" in ''|*[!0-9]*) c="$(jq -r '.created_ts' "$1")" ;; esac
  [ "$t" -gt 0 ] && [ $(( $2 - c )) -ge "$t" ]
}

# ", vehicle <v>: <last line it printed>" when the launch recorded a vehicle; empty otherwise.
_osrc_lane_vehicle_note() { # <id> <json>
  local v last
  v="$(jq -r '.vehicle // ""' "$2")"; [ -n "$v" ] || return 0
  last="$(grep -v '^[[:space:]]*$' "$OSRC_HOME/cloud/$1.launch.log" 2>/dev/null | tail -1 | cut -c1-120)"
  printf ', vehicle %s (%s)%s' "$v" "$(jq -r '.session_ref // "no session"' "$2")" "${last:+, last output: $last}"
}

# Evidence-based lane status for `lane ls`: "<state>\t<why>". The cached state is trusted only while
# there is evidence the lane is alive: a push (or, before the first push, its age) inside the timeout.
_osrc_lane_status() { # <id>
  local id="$1" f st now head last stall
  f="$(_osrc_lane_json "$id")"; st="$(osrc_remote_state "$id")"; now="$(_osrc_now)"
  head="$(jq -r '.head // ""' "$f")"
  if [ "$st" = live ] && [ "$(jq -r '.err_count // 0' "$f")" != 0 ]; then
    printf "can't check\t%s" "$(jq -r '"\(.err_kind // "net"): \(.err_msg // "")"' "$f" | cut -c1-120)"; return 0
  fi
  if [ "$st" = live ]; then
    stall="$(_osrc_mins "${OSRC_REMOTE_STALL:-90}")"
    if [ -z "$head" ]; then
      if _osrc_lane_never_started "$f" "$now"; then printf 'stale\tnever pushed %s' "$(jq -r .branch "$f")"
      else printf 'starting\tno branch yet'; fi
      return 0
    fi
    last="$(_osrc_lane_last_move "$id" "$f")"
    if [ "$stall" -gt 0 ] && [ $(( now - last )) -ge "$stall" ]; then printf 'stale\tno push for %sm' "$(( (now - last) / ${OSRC_TIME_UNIT:-60} ))"; return 0; fi
  fi
  case "$st" in
    failed) [ "$(jq -r '.branch_deleted' "$f")" = true ] && { printf 'failed\tbranch deleted'; return 0; } ;;
  esac
  printf '%s\t' "$st"
}

_osrc_next_for_ready() { # best next command when something just became READY
  if type _osrc_review_reviewer >/dev/null 2>&1 && [ -n "$(_osrc_review_reviewer)" ]; then
    printf '%s review next' "$(_osrc_self)"
  else
    printf '%s review reviewer <tmux-session>' "$(_osrc_self)"
  fi
}

# ---- commands ----------------------------------------------------------------------------------
cmd_lane() {
  local sub="${1:-}"; shift || true
  # L7 verbs (cap|billing|summary|limits, handlers in lib/spend.sh) need no jq;
  # the remote-lane verbs below do.
  case "$sub" in cap|cash-cap|billing|summary|limits) ;; *) have jq || die "lane needs jq" ;; esac
  case "$sub" in
    add) _osrc_lane_add "$@" ;;
    ls|list) _osrc_lane_ls ;;
    show) [ -n "${1:-}" ] || die "lane show <id>"; [ -f "$(_osrc_lane_json "$1")" ] || die "no lane '$1'"
          jq . "$(_osrc_lane_json "$1")"; printf 'state: %s\n' "$(osrc_remote_state "$1")" ;;
    poll) if [ -n "${1:-}" ]; then [ -f "$(_osrc_lane_json "$1")" ] || die "no lane '$1'"; _osrc_lane_poll "$1" force
          else local i; for i in $(_osrc_remote_ids); do _osrc_lane_poll "$i" force; done; fi ;;
    rm|remove) _osrc_lane_rm "${1:-}" ;;
    events) osrc_remote_events ;;
    msg) [ -n "${1:-}" ] || die "lane msg [<to|all|orchestrator>] \"<text>\" (no recipient = all)"; osrc_lane_msg "$@" ;;
    inbox) osrc_lane_inbox "$@" ;;
    finding) _finding_lane "$@" ;;
    # L7 spend/cap verbs (lib/spend.sh + lib/limits.sh): billing classifier, standing caps, limits feed.
    cap)     osrc_lane_cap "$@" ;;
    token-cap) osrc_lane_token_cap "$@" ;;
    cash-cap) osrc_lane_cash_cap "$@" ;;   # per-job dollar cap default for a paid lane (lib/cashcap.sh)
    billing) [ -n "${1:-}" ] || die "usage: lane billing <lane> [model]"; osrc_lane_billing "$@" ;;
    summary) osrc_lane_summary "$@" ;;
    limits)  osrc_lane_limits ;;
    *) die "lane: add <id> --branch B [--repo R] [--ready M] [--base BR] [--brief F] [--done-when check:\"CMD\"] | ls | show <id> | poll [id] | rm <id> | events | msg <to> \"<text>\" | inbox [--peek] | cap <lane> <meter><=pct>|--clear | token-cap [cx N|--clear] | cash-cap [<lane> <usd>|--clear] | billing <lane> [model] | summary [--json] | limits" ;;
  esac
}

_osrc_lane_add() {
  local id="${1:-}" branch="" repo="" marker=READY base=main brief="" donewhen="" rr transport url now
  [ -n "$id" ] || die "lane add <id> --branch <remote-branch> [--repo R] [--ready M] [--base BR] [--brief F] [--done-when check:\"CMD\"]"
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --branch) branch="${2:-}"; shift 2 ;;
      --repo) repo="${2:-}"; shift 2 ;;
      --ready) marker="${2:-}"; shift 2 ;;
      --base) base="${2:-}"; shift 2 ;;
      --brief) brief="${2:-}"; shift 2 ;;
      --done-when) donewhen="${2:-}"; shift 2 ;;
      *) die "lane add: unknown option '$1'" ;;
    esac
  done
  _osrc_id_ok "$id" || die "lane id must match [A-Za-z0-9._-]+ (max 64, no leading dot): '$id'"
  [ -n "$branch" ] || die "lane add needs --branch"
  case "$branch" in *[!A-Za-z0-9._/-]*|-*|*..*) die "branch '$branch' has characters this tool will not poll (allowed: A-Za-z0-9._/-)" ;; esac
  case "$marker" in ''|*[!A-Za-z0-9_-]*) die "--ready must be a single word [A-Za-z0-9_-]+" ;; esac
  case "$base" in ''|*[!A-Za-z0-9._/-]*) die "bad --base '$base'" ;; esac
  if [ -n "$donewhen" ]; then
    case "$donewhen" in check:?*) donewhen="${donewhen#check:}" ;; *) die "--done-when must look like check:\"<command>\"" ;; esac
  fi
  [ -z "$brief" ] || { [ -f "$brief" ] || die "--brief file not found: $brief"; brief="$(cd "$(dirname "$brief")" && pwd)/$(basename "$brief")"; }
  rr="$(_osrc_repo_resolve "$repo")" || die "cannot resolve a repo from '${repo:-the current directory}' (give owner/name, a git URL, or a path to a clone or bare repo)"
  transport="${rr%%	*}"; url="${rr#*	}"
  [ -z "$repo" ] || [ ! -d "$repo" ] || repo="$(cd "$repo" && pwd)"   # a local clone is read by later polls from any cwd
  mkdir -p "$(_osrc_rdir)" || die "cannot create $(_osrc_rdir)"
  local lk="$OSRC_HOME/remote/$id.lock" reg
  reg="$(_osrc_lane_token)" || die "cannot identify lane registration"
  _osrc_lock "$lk" || die "lane '$id' is busy, try again"
  [ ! -e "$(_osrc_lane_json "$id")" ] || { _osrc_unlock "$lk"; die "lane '$id' already exists (lane rm $id first)"; }
  if declare -F osrc_proof_remote_register >/dev/null && ! osrc_proof_remote_register "$id"; then
    _osrc_unlock "$lk"; die "cannot retire previous proof for '$id'"
  fi
  now="$(_osrc_now)"
  jq -n --arg id "$id" --arg reg "$reg" --arg branch "$branch" --arg repo "${repo:-$PWD}" --arg transport "$transport" --arg url "$url" \
    --arg marker "$marker" --arg base "$base" --arg brief "$brief" --arg dw "$donewhen" --argjson now "$now" '
    {id:$id, registration:$reg, branch:$branch, repo:$repo, transport:$transport, url:$url, ready_marker:$marker, base:$base, brief:$brief,
     done_when:$dw, created_ts:$now, last_poll_ts:0, last_ok_ts:0, err_count:0, err_kind:"", err_msg:"",
     seen_branch:false, branch_deleted:false, head:"", head_msg:"", head_ready:false, last_push_ts:$now,
     ready_head:"", ready_ts:0, check:null}' > "$(_osrc_lane_json "$id").new" && mv -f "$(_osrc_lane_json "$id").new" "$(_osrc_lane_json "$id")" \
    || { _osrc_unlock "$lk"; die "could not write lane record"; }
  [ -s "$(_osrc_lane_json "$id")" ] || { _osrc_unlock "$lk"; die "lane record was not written"; }
  _owner_record "$id" || { rm -f "$(_osrc_lane_json "$id")"; _osrc_unlock "$lk"; die "cannot register owner for $id"; }
  printf 'lane %s registered: %s %s branch %s (READY marker: %s%s)\n' "$id" "$transport" "$url" "$branch" "$marker" "${donewhen:+, done-when check set}"
  _osrc_lane_poll_locked "$id" "$(_osrc_lane_json "$id")" "$now"
  _osrc_unlock "$lk"
  printf 'state: %s   (events: %s lane events)\n' "$(osrc_remote_state "$id")" "$(_osrc_self)"
}

_osrc_lane_ls() {
  local id f any=0 row now; now="$(_osrc_now)"
  printf '%-22s %-8s %-30s %-8s %-10s %s\n' LANE STATE BRANCH HEAD LAST-PUSH NOTE
  for id in $(_osrc_remote_ids); do
    f="$(_osrc_lane_json "$id")"; any=1
    row="$(_osrc_lane_status "$id")"
    printf '%-22s %-8s %-30s %-8s %-10s %s\n' "$id" "${row%%	*}" "$(jq -r .branch "$f" | cut -c1-30)" \
      "$(jq -r '.head[0:7]' "$f")" "$(( ( now - $(jq -r '.last_push_ts' "$f") ) / ${OSRC_TIME_UNIT:-60} ))m ago" "${row#*	}"
  done
  [ "$any" = 1 ] || echo "(no remote lanes; add one with: lane add <id> --branch <b> --repo <owner/name>)"
}

_osrc_lane_rm() {
  local id="${1:-}" d w h7='[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]'
  [ -n "$id" ] || die "lane rm <id>"
  _osrc_id_ok "$id" || die "bad lane id"
  local lk="$OSRC_HOME/remote/$id.lock" pending='^[0-9a-f]{7}\.rc\.[0-9]+-[0-9]+$'
  _osrc_checks_safe "$id" "$OSRC_HOME/remote/.ev" "$OSRC_HOME/remote/wt" "$OSRC_HOME/cloud" || die "cannot safely remove checks for '$id'"
  _osrc_lock "$lk" || die "lane '$id' is busy, try again"
  [ -f "$(_osrc_lane_json "$id")" ] || { _osrc_unlock "$lk"; die "no lane '$id'"; }
  # The record goes first: a check still running sees that its lane ended and leaves no result.
  rm -f "$(_osrc_lane_json "$id")" || { _osrc_unlock "$lk"; die "cannot remove lane '$id'"; }
  _osrc_lane_cleanup checks "$id" || echo "lane $id: some check files stay in $OSRC_HOME/remote/checks/$id" >&2
  rm -rf "$OSRC_HOME/remote/$id.git" "$OSRC_HOME/remote/.ev/$id"
  rm -rf "$OSRC_HOME/cloud/$id.verify.git"   # the done check's scratch clone (lib/cloudrun.sh), ~70 MB
  rm -f "$OSRC_HOME/cloud/$id.done.sh"; ! type osrc_done_clear >/dev/null 2>&1 || { osrc_done_clear "$id" || echo "lane $id: done contract not cleared" >&2; }   # else a later done read re-clones it
  # exactly <id>-<sha7>: a bare "$id-*" glob would also hit lane "$id-other"
  for w in "$OSRC_HOME/remote/wt/$id"-$h7; do [ -e "$w" ] && rm -rf "$w"; done
  for w in "$OSRC_HOME/remote/$id"-$h7.check.log "$OSRC_HOME/remote/$id"-$h7.rc; do [ -f "$w" ] && rm -f "$w"; done
  for w in "$OSRC_HOME/remote/$id"-$h7.rc.*; do
    [ -f "$w" ] && [[ "${w#"$OSRC_HOME/remote/$id-"}" =~ $pending ]] && rm -f "$w"
  done
  for d in "$OSRC_HOME"/owners/*/"$id"; do [ -f "$d" ] && rm -f "$d" && { type osrc_hub_seen_lane >/dev/null 2>&1 && osrc_hub_seen_lane "$(basename "$(dirname "$d")")" "$id"; }; done
  type _osrc_review_lane_removed >/dev/null 2>&1 && _osrc_review_lane_removed "$id"
  _osrc_unlock "$lk" || die "cannot release lane '$id'"
  echo "lane $id removed"
}

# ---- moved verbatim from outsourcerer.sh (a remote-branch lane: waits on a branch the bot pushes) ----
delegate_grokbot() {
  local tier="$1"
  [ "${#REST[@]}" -gt 0 ] || die "no task prompt given"
  local task="${REST[*]}"
  have curl || die "curl not on PATH (the grokbot lane needs it)"
  have jq   || die "jq not on PATH (the grokbot lane needs it)"
  have git  || die "git not on PATH (the grokbot lane delivers through a git branch)"
  _gb_load
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "the grokbot lane runs inside a git repo: the bot delivers by pushing a branch to its origin."
  local repo base branch mode posture
  repo="$(git remote get-url origin 2>/dev/null)" || die "this repo has no 'origin' remote; the bot needs one to clone and push to."
  base="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"; [ "$base" != "HEAD" ] || base="$(git rev-parse HEAD)"
  branch="osrc/grokbot-$(_new_job_id)"
  case "$tier" in
    auto) mode="read-only"; posture="READ-ONLY by instruction (the bot is asked to change nothing but its result file; Grok Bot has no enforced read-only mode)" ;;
    accept-edits|autonomous|dangerous) mode="edit"; posture="MUTATING on its own branch (the bot edits a clone and pushes $branch; nothing is merged here)" ;;
    *) die "bad tier: $tier" ;;
  esac
  if [ -n "$(git status --porcelain 2>/dev/null)" ] || [ -n "$(git log --oneline "@{u}..HEAD" 2>/dev/null)" ]; then
    printf '>>> [grokbot] NOTE: you have uncommitted or unpushed work. The bot clones %s from origin, so it will not see it.\n' "$base" >&2
  fi
  [ -n "$EFFORT" ] && printf '>>> [effort] reasoning=%s (advisory only: Grok Bot has no effort setting; folded into the prompt)\n' "$EFFORT" >&2
  local ttier; ttier="$(resolve_tier "${MODEL:-}" "${TTIER:-}")" || ttier="capable"
  _with_preamble_render "bundle"
  local wrapped; wrapped="$(_build_prompt "${MODEL:-grokbot}" "$task" "$ttier" "bundle")"
  local delivery
  delivery="DELIVERY (required): clone $repo, check out $base, and create the branch $branch. Do the task there."
  if [ "$mode" = "read-only" ]; then
    delivery="$delivery This is a read-only task: change no files except OUTSOURCERER_RESULT.md."
  fi
  delivery="$delivery Write your final message to OUTSOURCERER_RESULT.md at the repo root, commit, and push $branch to origin. Pushing that branch is the only way your result is collected."
  _tier_banner "grokbot (Grok Bot routine)" "grokbot-default" "$ttier" "$posture | $(_lane_cost_disclosure grokbot)"
  local body resp code
  body="$(mktemp "$OSRC_HOME/.gb.$$.XXXXXX")"; resp="$(mktemp "$OSRC_HOME/.gbr.$$.XXXXXX")"
  chmod 600 "$body" "$resp" 2>/dev/null || true
  jq -n --arg repo "$repo" --arg base "$base" --arg branch "$branch" --arg mode "$mode" \
        --arg delivery "$delivery" --arg task "$wrapped" \
        '{source:"outsourcerer", repo:$repo, base:$base, branch:$branch, mode:$mode, instructions:($delivery + "\n\n" + $task)}' > "$body"
  code="$(_curl_with_auth "$GROKBOT_WEBHOOK_KEY" -sS --max-time 30 -o "$resp" -w '%{http_code}' \
            -X POST -H 'Content-Type: application/json' --data @"$body" "$GROKBOT_WEBHOOK_URL" 2>/dev/null)" || code="000"
  rm -f "$body" 2>/dev/null
  case "$code" in
    2??) printf '>>> [grokbot] routine started (HTTP %s). Waiting for the bot to push %s.\n' "$code" "$branch" >&2 ;;
    *) local why; why="$(head -c 300 "$resp" 2>/dev/null | tr -d '\r')"; rm -f "$resp"
       die "grokbot: the webhook did not start the routine (HTTP $code). ${why:+Response: $why}" ;;
  esac
  rm -f "$resp" 2>/dev/null
  local timeout="${OSRC_GROKBOT_TIMEOUT:-3600}" poll="${OSRC_GROKBOT_POLL:-20}" t0 sha="" elapsed=0
  case "$timeout" in ''|*[!0-9]*) timeout=3600 ;; esac
  case "$poll" in ''|*[!0-9]*|0) poll=20 ;; esac
  t0=$(date +%s)
  while :; do
    sha="$(git ls-remote --heads origin "$branch" 2>/dev/null | awk 'NR==1{print $1}')"
    [ -n "$sha" ] && break
    elapsed=$(( $(date +%s) - t0 ))
    if [ "$elapsed" -ge "$timeout" ]; then
      record_ledger grokbot "grokbot-default" "$ttier" "$tier" "$task" "" grokbot
      printf '>>> [grokbot] no branch after %ss. The routine may still be running: check Grok Bot, then look for %s on origin.\n' "$elapsed" "$branch" >&2
      return 124
    fi
    # Keep the watchdog fed: this lane is waiting on a remote machine, not hung.
    printf 'OSRC::PROGRESS#%s waiting for Grok Bot to push %s (%ss)\n' "${OSRC_MARK:-}" "$branch" "$elapsed"
    sleep "$poll"
  done
  git fetch -q origin "refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || true
  local result; result="$(git show "$sha:OUTSOURCERER_RESULT.md" 2>/dev/null)" || result=""
  if [ -n "$result" ]; then printf '%s\n' "$result"
  else printf '(the bot pushed %s without OUTSOURCERER_RESULT.md; its last commit says:)\n%s\n' "$branch" "$(git log -1 --format=%B "$sha" 2>/dev/null)"; fi
  printf '>>> [grokbot] delivered on branch %s (%s). Review: git diff %s...origin/%s\n' "$branch" "${sha:0:12}" "$base" "$branch" >&2
  record_ledger grokbot "grokbot-default" "$ttier" "$tier" "$task" "" grokbot
  printf '>>> [receipt] %s.\n' "$(_lane_cost_disclosure grokbot)" >&2
  return 0
}
