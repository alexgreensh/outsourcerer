# shellcheck shell=bash
# =============================================================================
# CREW: turn `fanout --worktree edit` into a SAFE TRANSACTION.
# Coordinator only: reuses cmd_fanout (launch/wait), _worktree_setup (isolation, pinned base),
# _loop_check + _check_signature (grading), _osrc_wt_remove (teardown), record_outcome (history).
# Only workers that finished successfully are integrated, only what they committed is integrated, and
# a worker's worktree or branch is removed only when everything in it is on the integration branch.
# A merge conflict -> skip that worker, preserve it, record a NON-learnable outcome (no auto-merge).
# =============================================================================

# _crew_check <dir> <check> <outfile> -> run the frozen check with cwd=<dir>; echo its rc. Reuses the
# loop family's bounded runner so a hung check can't wedge the crew (stock macOS has no timeout(1)).
_crew_check() {
  local dir="$1" check="$2" out="$3" secs="${OSRC_CHECK_TIMEOUT:-${OSRC_CHECK_TIMEOUT_DEFAULT:-300}}"
  # </dev/null so a check that reads stdin cannot consume the caller's members-list loop.
  ( cd "$dir" 2>/dev/null && _loop_check "$secs" "$check" "$out" ) </dev/null; return $?
}

# _crew_worse <base_rc> <base_sig> <post_rc> <post_sig> -> rc 0 if POST is WORSE than baseline.
# Ladder (v1): post passes -> not worse; baseline passed & post fails -> worse; both fail & signatures
# differ -> conservative worse (revert ambiguous change); both fail & identical -> not worse (a
# non-regressing failing baseline). Signature via _check_signature strips volatile tokens.
_crew_worse() {
  local brc="$1" bsig="$2" prc="$3" psig="$4"
  [ "${prc:-1}" -eq 0 ] 2>/dev/null && return 1
  [ "${brc:-1}" -eq 0 ] 2>/dev/null && return 0
  diff -q "$bsig" "$psig" >/dev/null 2>&1 && return 1 || return 0
}

# _crew_worktree_clean <root> -> rc 0 if the caller tree has no TRACKED changes. Ignores our own
# untracked worktree dir (.outsourcerer/worktrees/ lives inside the repo and would otherwise read as
# dirty). Untracked and ignored files a promotion would overwrite are a separate check.
_crew_worktree_clean() {
  # -uno = ignore ALL untracked (the promotion checks those itself); only tracked divergence matters.
  # A status git cannot read is never reported as clean.
  local _st
  _st="$(git -C "$1" status --porcelain -uno 2>/dev/null)" || return 1
  [ -z "$_st" ]
}

# _crew_scan_staged <dir> -> rc 0 if the STAGED delta ADDS a live-secret VALUE (block integration),
# rc 1 when it was read and is clean, rc 2 when it could not be read. Callers continue only on rc 1.
# Mirrors the value patterns in _secret_scan (second defense; workers already passed the cloud gate).
_crew_scan_staged() {
  # --text/--no-ext-diff/--no-textconv defeat a worker-planted .gitattributes that would hide or
  # execute during the diff. Only added lines count: deleting a leaked key must not block.
  # The diff is captured before matching: a staged diff larger than the pipe buffer would SIGPIPE
  # git on grep's early exit, and pipefail would then report a planted key as "clean" (rc 141).
  local _sd
  _sd="$(git -C "$1" diff --cached --text --no-ext-diff --no-textconv --no-color 2>/dev/null)" || return 2
  grep -Eq "$OSRC_SECRET_ADDED_ERE" <<<"$_sd"
}
# Live-secret VALUE shapes (never variable NAMES: code that reads OPENROUTER_API_KEY or
# AWS_SECRET_ACCESS_KEY from the environment is not a leak). OpenAI/Anthropic sk-, Stripe live
# sk_live_/rk_live_, GitHub ghp_/github_pat_, npm, PyPI, Slack xox*/xapp-, AWS AKIA, Google AIza, PEM keys.
# Shared with the factory merge gate (factory-land.sh scans base..head with the same patterns).
OSRC_SECRET_VALUES_ALT='sk-[A-Za-z0-9_-]{20,}|sk_live_[A-Za-z0-9]{16,}|rk_live_[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[bpoas]-[A-Za-z0-9-]{10,}|xapp-[0-9]+-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|npm_[A-Za-z0-9]{36}|pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----'
# A value anywhere in text (not glued to a preceding letter or digit, so "task-..." is not "sk-...").
OSRC_SECRET_VALUE_ERE="(^|[^A-Za-z0-9])($OSRC_SECRET_VALUES_ALT)"
# A value on an ADDED line of a unified diff ("+..."; removed and context lines never match).
OSRC_SECRET_ADDED_ERE="^[+](.*[^A-Za-z0-9])?($OSRC_SECRET_VALUES_ALT)"

# _crew_reset <iwt> <ibr> <sha> <nohooks> -> put the integration worktree back on its own branch at
# exactly <sha>, dropping whatever a check or a refused worker left: edits, staged files, commits,
# a switched branch, untracked files. Ignored files stay (installed dependencies are expensive and
# only the index is ever committed). rc 1 = the worktree is not at <sha>.
_crew_reset() {
  git -C "$1" -c "core.hooksPath=$4" checkout -q -f -B "$2" "$3" >/dev/null 2>&1 || return 1
  git -C "$1" clean -ffdq >/dev/null 2>&1 || true
  [ "$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null)" = "refs/heads/$2" ] \
    && [ "$(git -C "$1" rev-parse HEAD 2>/dev/null)" = "$3" ]
}

# _crew_job_finished <job-id> -> rc 0 only for terminal success. An allowlist: a failed, blocked,
# killed, still-running or unknown job may have committed half of its task.
_crew_job_finished() {
  case "$(_reconcile_status "$1" 2>/dev/null)" in done|'done?') return 0 ;; esac
  return 1
}

# _crew_verdict <cdir> <job-id> <label> <verdict> [merged-sha] -> append one verdict row.
_crew_verdict() {
  printf '{"worker":"%s","job":"%s","verdict":"%s","head":"%s"}\n' "$3" "$2" "$4" "${5:-}" >> "$1/verdicts.jsonl"
}

# _crew_remove_worker <root> <job-id> <merged-sha> -> remove a worker whose work is fully accounted
# for. rc 1 = kept: its HEAD or branch is not the commit crew read, or it holds uncommitted,
# untracked or ignored files (dependency caches excepted). Never forces; the branch is deleted only
# while it still points at <merged-sha>.
_crew_remove_worker() {
  local root="$1" jid="$2" sha="$3" wj="$OSRC_JOBS/$2/worktree.json" path br co
  [ -n "$sha" ] || return 1
  path="$(jq -r '.path // ""' "$wj" 2>/dev/null)"; br="$(jq -r '.branch // ""' "$wj" 2>/dev/null)"
  [ -n "$path" ] && [ -n "$br" ] || return 1
  path="$(cd "$path" 2>/dev/null && pwd -P)" || return 1
  [ "$path" = "$(cd "$root" 2>/dev/null && pwd -P)/.outsourcerer/worktrees/$jid" ] || return 1
  [ "$(git -C "$path" rev-parse HEAD 2>/dev/null)" = "$sha" ] || return 1
  [ "$(git -C "$root" rev-parse -q --verify "refs/heads/$br" 2>/dev/null)" = "$sha" ] || return 1
  [ "$(git -C "$path" symbolic-ref --no-recurse -q HEAD 2>/dev/null)" = "refs/heads/$br" ] || return 1
  co="$(_merge_target "$root" "$br")" && [ "$co" -ef "$path" ] || return 1
  _osrc_wt_remove "$root" "$path" "crew $jid" caches || return 1
  co="$(_merge_target "$root" "$br")" && [ -z "$co" ] || return 1
  git -C "$root" update-ref --no-deref -d "refs/heads/$br" "$sha" 2>/dev/null || return 1
  rm -f "$wj"
}

# _crew_promote <root> <iwt> <ibr> <tip> <base_sha> <caller_branch> <accepted> <crew-dir> -> ff-only update of
# the caller's branch to <tip>. rc 1 = refused, with the reason printed and nothing changed.
_crew_promote() {
  local root="$1" iwt="$2" ibr="$3" tip="$4" base_sha="$5" caller_branch="$6" accepted="$7" cdir="$8" coll
  if [ "$(git -C "$root" rev-parse HEAD)" != "$base_sha" ] || [ "$(git -C "$root" symbolic-ref --no-recurse -q HEAD 2>/dev/null)" != "refs/heads/$caller_branch" ]; then
    echo "[crew] caller branch moved/switched during the run; REFUSING to promote. Integration preserved at $iwt (branch $ibr). Inspect, then merge manually." >&2
    return 1
  fi
  if ! _crew_worktree_clean "$root"; then
    echo "[crew] caller tree has uncommitted tracked changes; REFUSING to promote. Integration preserved at $iwt." >&2
    return 1
  fi
  # A fast-forward replaces git-ignored files without a word, so look before updating.
  if ! declare -F _land_untracked_collisions >/dev/null 2>&1; then
    echo "[crew] cannot check your untracked files (factory-land.sh is missing from this install); REFUSING to promote. Integration preserved at $iwt (branch $ibr)." >&2
    return 1
  fi
  coll="$(_land_untracked_collisions "$root" "$base_sha" "$tip")"
  if [ -n "$coll" ]; then
    echo "[crew] the work adds files that already exist, untracked or git-ignored, in your checkout: $(printf '%s' "$coll" | tr '\n' ' '); REFUSING to promote, it would overwrite them. Move or back them up, then: git merge --ff-only $ibr. Integration preserved at $iwt." >&2
    return 1
  fi
  if ! _merge_target "$root" "$caller_branch" "$root" "$base_sha" "$tip" "$cdir/nohooks" "crew: promote $ibr"; then
    echo "[crew] ff-only promotion refused (caller diverged, or a file is in the way); integration preserved at $iwt." >&2
    return 1
  fi
  if [ "$(git -C "$root" rev-parse "refs/heads/$caller_branch")" = "$tip" ]; then
    echo "[crew] promoted $accepted worker(s) onto $caller_branch (ff-only)." >&2
  else
    echo "[crew] promotion applied but caller advanced again in the gap; verify $caller_branch." >&2
  fi
}

# crew --check '<cmd>' [fanout routing flags] -- "task1" "task2" ...
cmd_crew() {
  local check="" a; local -a passthru=() tasks=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) [ -n "${2:-}" ] || die "crew --check needs a command"; check="$2"; shift 2 ;;
      --)      shift; tasks=("$@"); break ;;
      *)       passthru+=("$1"); shift ;;
    esac
  done
  [ -n "$check" ] || die "crew requires --check '<command>' (run on the baseline and after each worker)"
  # Exclude list (#45): refuse an excluded -m BEFORE any worktree is created (fanout re-checks too).
  local _cx_prev=""
  for a in ${passthru[@]+"${passthru[@]}"}; do
    case "$_cx_prev" in -m|--model) _exclude_refuse "$a" crew ;; esac
    _cx_prev="$a"
  done
  [ "${#tasks[@]}" -gt 0 ] || die "crew needs tasks after -- (e.g. crew --check 'make test' -- \"do X\" \"do Y\")"
  have git || die "crew needs git"; have jq || die "crew needs jq"

  # --- Preflight: fail closed (R7) ---
  local root; root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  [ -n "$root" ] || die "crew needs a git repository (cwd is not one). Read-only fanout still works without git."
  git -C "$root" rev-parse HEAD >/dev/null 2>&1 || die "crew: repo has no HEAD commit; make an initial commit first."
  git -C "$root" worktree list >/dev/null 2>&1 || die "crew: this git build lacks 'git worktree'."
  _crew_worktree_clean "$root" || die "crew: caller tree has uncommitted tracked changes; commit or stash first (crew never auto-stashes)."
  local caller_branch base_sha
  caller_branch="$(git -C "$root" symbolic-ref --no-recurse -q HEAD 2>/dev/null)"
  case "$caller_branch" in refs/heads/*) caller_branch="${caller_branch#refs/heads/}" ;; *) die "crew: HEAD is detached; check out a branch to promote onto." ;; esac
  base_sha="$(git -C "$root" rev-parse HEAD)"

  # --- Crew state + integration worktree at the PINNED base (baseline runs HERE, before launch) ---
  local crew_id cdir; crew_id="crew-$(_new_job_id)"; cdir="$OSRC_HOME/fanout/$crew_id"
  _mkdir_private "$cdir" || true; : > "$cdir/verdicts.jsonl"
  local iwt ibr; iwt="$root/.outsourcerer/worktrees/$crew_id-int"; ibr="outsourcerer/$crew_id-int"
  git -C "$root" worktree add -q -b "$ibr" "$iwt" "$base_sha" 2>/dev/null \
    || die "crew: could not create integration worktree at $iwt"
  echo "[crew] $crew_id: integration worktree at $base_sha (branch $ibr)" >&2

  # --- Baseline (frozen check) in the integration worktree ---
  local base_rc bsig="$cdir/baseline.sig" bout="$cdir/baseline.out"
  _crew_check "$iwt" "$check" "$bout"; base_rc=$?
  _check_signature < "$bout" > "$bsig" 2>/dev/null || : > "$bsig"
  local promote_ok=1
  mkdir -p "$cdir/nohooks"
  _crew_reset "$iwt" "$ibr" "$base_sha" "$cdir/nohooks" \
    || die "crew: could not restore the integration worktree after the baseline check; nothing launched, see $iwt."
  if [ "$base_rc" = "124" ] || [ "$base_rc" = "125" ]; then
    echo "[crew] baseline check is UNMEASURABLE (rc=$base_rc); integrating candidates but auto-promotion DISABLED. Fix the check or use a self-contained one." >&2
    promote_ok=0
  else
    echo "[crew] baseline check rc=$base_rc (this is the bar every worker must not worsen)" >&2
  fi

  # --- Launch workers isolated, all branched from the SAME pinned base ---
  jq -cn '$ARGS.positional' --args "${tasks[@]}" > "$cdir/tasks.json"   # newline-safe task list
  local gid
  gid="$(OSRC_WORKTREE_REQUIRED=1 OSRC_WORKTREE_BASE="$base_sha" cmd_fanout --worktree --verb edit ${passthru[@]+"${passthru[@]}"} -- "${tasks[@]}")" || true
  gid="$(printf '%s' "$gid" | tail -1)"
  case "$gid" in fanout-*) ;; *) git -C "$root" worktree remove --force "$iwt" 2>/dev/null; git -C "$root" branch -D "$ibr" 2>/dev/null; die "crew: worker fanout failed to launch (gid='$gid')" ;; esac
  echo "$gid" > "$cdir/fanout_gid"
  _fanout_wait "$gid" || true

  _crew_integrate "$root" "$iwt" "$ibr" "$gid" "$crew_id" "$cdir" "$check" "$base_rc" "$bsig" "$base_sha" "$caller_branch" "$promote_ok"
}

# _crew_co_trailers <wt> <base> <branch> -> deduped Co-Authored-By trailer lines from the worker
# branch's commits (base..branch), one per line. The integration squash writes ONE fresh commit, so
# without this every human co-author trailer the worker harness wrote is silently laundered away.
# Output feeds the squash -m verbatim (trailer block at the end, blank-line separated).
_crew_co_trailers() {
  # Harvest, then VALIDATE each trailer to a strict `Name <email>` shape before it reaches the
  # squash `-m`: a bounded name (no angle brackets), an angle-bracketed email with an @ and a dot,
  # end-anchored, and a total length cap. Only well-formed trailers pass through; anything else is
  # dropped rather than copied verbatim into the commit.
  git -C "$1" log --format='%B' "${2}..${3}" 2>/dev/null \
    | sed -n 's/^[[:space:]]*\(Co-Authored-By:[[:space:]]*[^[:space:]].*\)/\1/p' \
    | grep -E '^Co-Authored-By: [^<>]{1,80} <[^<> ]+@[^<> ]+\.[^<> ]+>$' \
    | awk 'length <= 140' \
    | sort -uf
}

# _crew_integrate <root> <iwt> <ibr> <gid> <crew_id> <cdir> <check> <base_rc> <bsig> <base_sha> <caller_branch> <promote_ok>
# The post-launch transaction: integrate each finished worker (squash -> scan -> commit -> grade ->
# keep or drop), ff-only promote from the caller worktree, selective cleanup. Split from the launch so
# it can be exercised against a pre-built worker group without real delegations. Reads the task list
# from cdir/tasks.json. `tip` is the last accepted commit: every worker starts from a worktree reset
# to it, so a worker that is not accepted, and anything a check wrote, is dropped by the next reset.
_crew_integrate() {
  local root="$1" iwt="$2" ibr="$3" gid="$4" crew_id="$5" cdir="$6" check="$7" base_rc="$8" bsig="$9" base_sha="${10}" caller_branch="${11}" promote_ok="${12}"
  local gd; gd="$(_fanout_dir "$gid")"
  local -a hooksoff=(-c "core.hooksPath=$cdir/nohooks" -c commit.gpgsign=false -c user.name=outsourcerer-crew -c user.email=outsourcerer-crew@users.noreply.github.com)
  mkdir -p "$cdir/nohooks"
  local jid label idx=0 accepted=0 reverted=0 skipped=0 tip="$base_sha"
  while IFS="$(printf '\t')" read -r jid label; do
    [ -n "$jid" ] || continue
    idx=$((idx+1))
    local wj="$OSRC_JOBS/$jid/worktree.json" wbr wpath wsha lane model tclass new
    if ! _crew_job_finished "$jid"; then
      # The job's own ending is already in the outcome ledger; a second row here would blur it.
      echo "[crew] $label: worker did not finish (status: $(_reconcile_status "$jid" 2>/dev/null || echo unknown)); not integrated, work preserved." >&2
      _crew_verdict "$cdir" "$jid" "$label" unfinished
      skipped=$((skipped+1)); continue
    fi
    [ -f "$wj" ] || { echo "[crew] $label: no worktree receipt (worker fell back to shared checkout); skipping, non-learnable." >&2; record_outcome blocked provider_error "" "$jid" "" ""; skipped=$((skipped+1)); continue; }
    local reasons
    if ! reasons="$(_choices reasons '{}' '' '' "$jid")"; then
      echo "[crew] $label: choice review required or history unavailable. Work preserved." >&2
      _crew_verdict "$cdir" "$jid" "$label" blocked
      skipped=$((skipped+1)); continue
    fi
    wbr="$(jq -r '.branch // ""' "$wj" 2>/dev/null)"; wpath="$(jq -r '.path // ""' "$wj" 2>/dev/null)"
    lane="$(_job_field "$jid" '.lane')"; [ "$lane" = "?" ] && lane=""
    model="$(_job_field "$jid" '.model')"; [ "$model" = "?" ] && model=""
    # task_class by the ORIGINAL task index encoded in the label (task-NN); non-numeric label -> position.
    local _ti="${label##*-}"; case "$_ti" in ''|*[!0-9]*) _ti="$idx" ;; *) _ti="$((10#$_ti))" ;; esac
    tclass="$(_classify_task "$(jq -r --argjson i "$((_ti-1))" '.[$i] // ""' "$cdir/tasks.json" 2>/dev/null)")"
    _crew_reset "$iwt" "$ibr" "$tip" "$cdir/nohooks" \
      || die "crew: could not restore the integration worktree to $tip before $label; aborting, integration preserved at $iwt."
    # One read of the branch: the commit merged here is the commit cleanup compares against.
    wsha="$(git -C "$root" rev-parse -q --verify "refs/heads/$wbr^{commit}" 2>/dev/null)" || wsha=""
    if [ -z "$wsha" ]; then
      echo "[crew] $label: its branch '$wbr' cannot be read; skipped + preserved, non-learnable." >&2
      record_outcome blocked provider_error "" "$jid" "$lane" "$model" "$tclass"
      _crew_verdict "$cdir" "$jid" "$label" blocked
      skipped=$((skipped+1)); continue
    fi
    # The squash stages exactly the worker's committed delta; nothing else is ever added to the index.
    local merge_output
    if ! merge_output="$(git -C "$iwt" merge --squash "$wsha" 2>&1)"; then
      if _merge_unmerged "$iwt" >/dev/null; then
        echo "[crew] $label: MERGE CONFLICT; skipped + preserved (resolve manually), non-learnable." >&2
        record_outcome blocked merge_conflict "" "$jid" "$lane" "$model" "$tclass"
        _crew_verdict "$cdir" "$jid" "$label" conflict "$wsha"
      else
        echo "[crew] $label: merge failed, worker preserved. $(_merge_clean_message <<<"$merge_output")" >&2
        record_outcome blocked provider_error "" "$jid" "$lane" "$model" "$tclass"
        _crew_verdict "$cdir" "$jid" "$label" blocked "$wsha"
      fi
      skipped=$((skipped+1)); continue
    fi
    local _dirty=0; [ -n "$(git -C "$wpath" status --porcelain 2>/dev/null)" ] && _dirty=1
    if git -C "$iwt" diff --cached --quiet 2>/dev/null; then
      # An empty squash may mean the worker left UNCOMMITTED edits; preserve them, never delete.
      if [ "$_dirty" = 1 ]; then
        echo "[crew] $label: worker left uncommitted changes; preserved, non-learnable." >&2
        record_outcome blocked provider_error "" "$jid" "$lane" "$model" "$tclass"
        _crew_verdict "$cdir" "$jid" "$label" dirty "$wsha"
      else
        echo "[crew] $label: no changes; skipped (non-learnable)." >&2
        record_outcome completed_unverified "" "" "$jid" "$lane" "$model" "$tclass"
        _crew_verdict "$cdir" "$jid" "$label" no_change "$wsha"
      fi
      skipped=$((skipped+1)); continue
    fi
    local _src=0; _crew_scan_staged "$iwt" || _src=$?
    if [ "$_src" = 0 ]; then
      echo "[crew] $label: SECRET in staged delta; blocked + preserved, non-learnable." >&2
      record_outcome blocked secret_scan "" "$jid" "$lane" "$model" "$tclass"
      _crew_verdict "$cdir" "$jid" "$label" secret "$wsha"
      skipped=$((skipped+1)); continue
    elif [ "$_src" != 1 ]; then
      echo "[crew] $label: the secret scan could not read the staged delta; blocked + preserved, non-learnable." >&2
      record_outcome blocked provider_error "" "$jid" "$lane" "$model" "$tclass"
      _crew_verdict "$cdir" "$jid" "$label" unscanned "$wsha"
      skipped=$((skipped+1)); continue
    fi
    # squash commit (hooks off + no gpgsign + noreply identity). The message carries the worker
    # branch's deduped Co-Authored-By trailers so human attribution survives the squash.
    local _sqmsg="crew: $label" _cotr
    [ -z "$reasons" ] || _sqmsg="$_sqmsg"$'\n\n'"$reasons"
    _cotr="$(_crew_co_trailers "$iwt" "$base_sha" "$wsha")"
    [ -n "$_cotr" ] && _sqmsg="$_sqmsg"$'\n\n'"$_cotr"
    if ! git -C "$iwt" "${hooksoff[@]}" commit -q -m "$_sqmsg" >/dev/null 2>&1; then
      echo "[crew] $label: could not commit the integration squash; skipped, non-learnable." >&2
      record_outcome blocked provider_error "" "$jid" "$lane" "$model" "$tclass"
      _crew_verdict "$cdir" "$jid" "$label" blocked "$wsha"
      skipped=$((skipped+1)); continue
    fi
    new="$(git -C "$iwt" rev-parse HEAD)"
    # grade against the baseline bar
    local prc=0 psig="$cdir/w-$idx.sig" pout="$cdir/w-$idx.out"
    _crew_check "$iwt" "$check" "$pout" || prc=$?
    _check_signature < "$pout" > "$psig" 2>/dev/null || : > "$psig"
    # A check that could not RUN (timeout/couldn't-start) is infra, never a learnable quality failure.
    case "$prc" in
      124|125) echo "[crew] $label: check could not run (rc=$prc); reverted, branch kept, non-learnable." >&2
               record_outcome blocked timeout "" "$jid" "$lane" "$model" "$tclass"
               _crew_verdict "$cdir" "$jid" "$label" reverted "$wsha"
               skipped=$((skipped+1)); continue ;;
    esac
    if _crew_worse "$base_rc" "$bsig" "$prc" "$psig"; then
      echo "[crew] $label: regressed the check -> REVERTED (back to $tip); its branch is kept." >&2
      # Only a MEASURABLE baseline yields a learnable outcome; otherwise the comparison is meaningless.
      if [ "$promote_ok" = "1" ]; then record_outcome reverted test_failure "" "$jid" "$lane" "$model" "$tclass"
      else record_outcome completed_unverified "" "" "$jid" "$lane" "$model" "$tclass"; fi
      _crew_verdict "$cdir" "$jid" "$label" reverted "$wsha"
      reverted=$((reverted+1))
    else
      tip="$new"
      echo "[crew] $label: check holds -> KEPT." >&2
      [ "$_dirty" = 1 ] && echo "[crew] $label: it also left UNCOMMITTED changes, which are NOT included; kept in $wpath." >&2
      if [ "$promote_ok" = "1" ]; then record_outcome passed "" "" "$jid" "$lane" "$model" "$tclass"
      else record_outcome completed_unverified "" "" "$jid" "$lane" "$model" "$tclass"; fi
      _crew_verdict "$cdir" "$jid" "$label" accepted "$wsha"
      accepted=$((accepted+1))
    fi
  done < "$gd/members.tsv"
  _crew_reset "$iwt" "$ibr" "$tip" "$cdir/nohooks" \
    || die "crew: could not restore the integration worktree to $tip after the last check; nothing promoted, integration preserved at $iwt."

  # --- Promotion: ff-only from the CALLER's own worktree, after re-verify (R5) ---
  local ahead; ahead="$(git -C "$iwt" rev-list --count "$base_sha..$tip" 2>/dev/null || echo 0)"
  echo "[crew] $crew_id: accepted=$accepted reverted=$reverted skipped=$skipped (integration ahead $ahead)" >&2
  local promoted=0
  if [ "${ahead:-0}" -eq 0 ]; then
    echo "[crew] nothing to promote (no worker was accepted)." >&2
  elif [ "$promote_ok" != "1" ]; then
    echo "[crew] promotion disabled (unmeasurable baseline); integration preserved at $iwt (branch $ibr)." >&2
  elif _crew_promote "$root" "$iwt" "$ibr" "$tip" "$base_sha" "$caller_branch" "$accepted" "$cdir"; then
    promoted=1
  fi

  # --- Selective cleanup: remove ONLY accepted/no_change workers with nothing unsaved; keep the rest ---
  local preserved="" row v
  while IFS="$(printf '\t')" read -r jid label; do
    [ -n "$jid" ] || continue
    row="$(grep -F "\"job\":\"$jid\"" "$cdir/verdicts.jsonl" 2>/dev/null | tail -1)"
    v="$(jq -r '.verdict // ""' <<<"$row" 2>/dev/null)"
    case "$v" in
      accepted|no_change) _crew_remove_worker "$root" "$jid" "$(jq -r '.head // ""' <<<"$row" 2>/dev/null)" && continue ;;
    esac
    preserved="$preserved $label($jid)"
  done < "$gd/members.tsv"
  if [ "$promoted" = "1" ]; then
    git -C "$root" worktree remove --force "$iwt" 2>/dev/null || true
    git -C "$root" branch -D "$ibr" 2>/dev/null || true
  fi
  if [ -n "$preserved" ]; then
    echo "[crew] preserved for inspection:$preserved  (remove with: $0 cleanup <job-id> --force)" >&2
    [ "$promoted" = "1" ] || echo "[crew] integration worktree: $iwt" >&2
  fi
  echo "$crew_id"
}
