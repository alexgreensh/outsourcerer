# shellcheck shell=bash
# A resume continues the same checkout, including uncommitted work.
_cap_checkout() {
  local old="$1" cwd wt branch base head=""
  cwd="$(jq -er '.cwd | strings | select(length>0)' "$old/meta.json")" || return 1
  wt="$(jq -r '.worktree // empty' "$old/meta.json")" || return 1
  if [ -f "$old/worktree.json" ]; then
    local path
    path="$(jq -er '.path | strings | select(length>0)' "$old/worktree.json")" || return 1
    [ -z "$wt" ] || [ "$wt" = "$path" ] || return 1
    wt="$path"
    head="$(jq -er '.head_sha | strings | select(length>0)' "$old/worktree.json")" || return 1
  fi
  if [ -n "$wt" ]; then
    [ -f "$old/worktree.json" ] || return 1
    branch="$(jq -er '.branch | strings | select(length>0)' "$old/worktree.json")" || return 1
    base="$(jq -er '.base_sha | strings | select(length>0)' "$old/worktree.json")" || return 1
    jq -e --arg w "$wt" --arg b "$branch" --arg s "$base" '
      (.worktree // $w)==$w and (.branch // $b)==$b and (.base_sha // $s)==$s' "$old/meta.json" >/dev/null || return 1
    cd -P -- "$wt" && [ -f .git ] && [ "$PWD" -ef "$(git rev-parse --show-toplevel)" ] &&
      [ "$branch" = "$(git symbolic-ref --short HEAD)" ] && [ "$head" = "$(git rev-parse HEAD)" ] &&
      git cat-file -e "$base^{commit}" || return 1
    export OSRC_WORKTREE=1 OSRC_WORKTREE_REQUIRED=1
  else
    cd -P -- "$cwd" || return 1
    export OSRC_WORKTREE=0
  fi
}

_cap_resume_context() {
  local old="$1" ref
  unset OSRC_TASK_REF OSRC_TASK_ATTEMPT OSRC_TASK_SHAPE OSRC_WORKTREE_BASE OSRC_WORKTREE_REQUIRED
  _cap_checkout "$old" || { echo "resume: original checkout missing or changed" >&2; return 1; }
  if [ -f "$old/task_ref" ]; then
    ref="$(cat "$old/task_ref")" && _plan_name_ok "${ref%%/*}" && _task_id_ok "${ref#*/}" || return 1
    OSRC_TASK_ATTEMPT="$(cat "$old/task_attempt")" && [ -n "$OSRC_TASK_ATTEMPT" ] || return 1
    OSRC_TASK_SHAPE="$(jq -r '.shape // empty' "$OSRC_HOME/plans/${ref%%/*}/tasks/${ref#*/}.json")" || return 1
    [ "$OSRC_TASK_SHAPE" != ship ] || [ "$OSRC_WORKTREE" = 1 ] || return 1
    export OSRC_TASK_REF="$ref" OSRC_TASK_ATTEMPT OSRC_TASK_SHAPE
  elif [ -f "$old/task_attempt" ] || [ -n "${OSRC_TOKEN_PLAN:-}" ]; then
    echo "resume: missing factory task reference" >&2
    return 1
  fi
  export OSRC_CAP_PARENT="${old##*/}"
}

_cap_restore_job() {
  local old="$OSRC_JOBS/$OSRC_CAP_PARENT"
  if ! _cap_checkout "$old"; then
    echo resume-checkout-unavailable > "$1/reason"
    echo failed > "$1/status"
    return 1
  fi
  if [ "$OSRC_WORKTREE" = 1 ]; then
    _cap_owner "${old##*/}" > "$1/worktree-owner" || return 1
    wt="$(jq -er .path "$old/worktree.json")" &&
      wbr="$(jq -er .branch "$old/worktree.json")" &&
      wbase="$(jq -er .base_sha "$old/worktree.json")"
  fi
}

_cap_owner() {
  local owner="$1"
  if [ -e "$OSRC_JOBS/$1/worktree-owner" ]; then
    owner="$(cat "$OSRC_JOBS/$1/worktree-owner")" || return 1
  fi
  case "$owner" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ -d "$OSRC_JOBS/$owner" ] && [ ! -L "$OSRC_JOBS/$owner" ] && printf '%s\n' "$owner"
}

# Follow the same one-child claims that authorize dispatch. An owner pointer
# alone must never give one job permission to clean another job's checkout.
_cap_cleanup_owner() {
  local owner id jd seen=" " pid file
  owner="$(_cap_owner "$1")" || return 1
  id="$owner"
  while :; do
    case "$seen" in *" $id "*) return 1 ;; esac
    seen="$seen$id "
    jd="$OSRC_JOBS/$id"
    [ -d "$jd" ] && [ ! -L "$jd" ] && [ "$(_cap_owner "$id")" = "$owner" ] || return 1
    if [ "$id" != "$owner" ]; then
      _osrc_job_ended "$(cat "$jd/status" 2>/dev/null)" || return 1
      for file in pid supervisor_pid resume-started; do
        [ -s "$jd/$file" ] || continue
        pid="$(cat "$jd/$file")" && _factory_owner_dead "$pid" "" || return 1
      done
      if [ -s "$jd/pgid" ]; then
        if _osrc_job_group_left "$jd"; then return 1
        else [ "$?" = 1 ] || return 1; fi
      fi
    fi
    [ -d "$jd/.resume.claim" ] || break
    [ -f "$jd/.resume.claim/armed" ] || return 1
    id="$(cat "$jd/.resume.claim/job")" || return 1
    case "$id" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  done
  case "$seen" in *" $1 "*) printf '%s\n' "$owner" ;; *) return 1 ;; esac
}

_cap_bind() {
  [ -n "${OSRC_CAP_PARENT:-}" ] || return 0
  local claim="$OSRC_JOBS/$OSRC_CAP_PARENT/.resume.claim"
  ( set -C; printf '%s\n' "$1" > "$claim/job" )
}

_cap_attach() {
  local jd="$1" old="$2" ref tok original="${wbase:-}"
  if [ ! -f "$old/task_ref" ]; then [ ! -f "$jd/task_ref" ]; return; fi
  ref="$(cat "$jd/task_ref")" && cmp -s "$jd/task_ref" "$old/task_ref" &&
    tok="$(cat "$jd/task_attempt")" && cmp -s "$jd/task_attempt" "$old/task_attempt" || return 1
  if [ -n "${wt:-}" ]; then
    original="$(jq -er '.base_sha | strings | select(test("^[0-9a-f]+$"))' "$OSRC_HOME/plans/${ref%%/*}/tasks/${ref#*/}.json")" ||
      { echo "resume: missing original task base" >&2; return 1; }
    if [ "$original" != "$wbase" ]; then
      [ "$(git -C "$wt" rev-parse --verify "$original^{commit}")" = "$original" ] &&
        [ "$(_att_task_start "${ref%%/*}" "${ref#*/}" "$wt" "$original")" = "$wbase" ] ||
        { echo "resume: retry start does not match the task base and saved attempts" >&2; return 1; }
    fi
  fi
  FACTORY_EVENT_NOTE="resume ${old##*/} as ${jd##*/}" _task_update_locked "${ref%%/*}" "${ref#*/}" '
    select(.job==$old and .attempt_token==$tok and (.worktree // "")==$wt and (.branch // "")==$branch
        and ($wt=="" or .base_sha==$base))
    | select(.state=="running" or (.state=="held" and .hold.generated==true and
        (.hold.person_only!=true) and (.hold.reason | test("(cash|token)-cap-parked"))))
    | .state="running" | .job=$job | del(.hold)
    | .jobs=((.jobs // []) + [$old,$job] | reduce .[] as $j ([]; if index($j) then . else .+[$j] end))' \
    --arg old "${old##*/}" --arg job "${jd##*/}" --arg tok "$tok" --arg wt "${wt:-}" --arg branch "${wbr:-}" --arg base "$original"
}

# Only the detached supervisor can consume a bound claim. A launcher that
# returns while the job waits for a slot leaves the claim provisional.
_cap_ack() {
  local jd="$1" old="$OSRC_JOBS/$OSRC_CAP_PARENT" state
  [ "$(cat "$old/.resume.claim/job")" = "${jd##*/}" ] || return 1
  ( _cap_checkout "$old" && [ "$PWD" -ef "$(jq -r .cwd "$jd/meta.json")" ] ) ||
    { echo "resume: original checkout changed while waiting" >&2; return 1; }
  state="$old/cashcap.json"
  if [ -f "$old/tokencap.json" ]; then
    state="$old/tokencap.json"
    [ "${_token_active:-0}" = 1 ] && jq -e --arg id "${old##*/}" '.resumed_from==$id and .cap>.carry' "$jd/tokencap.json" >/dev/null || return 1
  else
    jq -e --arg id "${old##*/}" '.applied==true and .resumed_from==$id and .cap>.carry' "$jd/cashcap.json" >/dev/null || return 1
  fi
  jq '.resumed=true' "$state" > "$old/.resume.claim/receipt" || return 1
  _cap_attach "$jd" "$old" || { echo "resume: factory task no longer belongs to the parked job" >&2; return 1; }
  _cap_committed=1
  : > "$old/.resume.claim/armed" && mv -f "$old/.resume.claim/receipt" "$state" ||
    { echo "resume: cannot save the attachment receipt, refusing dispatch" >&2; return 1; }
  unset OSRC_CAP_PARENT
  return 0
}

_cap_run_job() {
  local parent="${OSRC_CAP_PARENT:-}" _cap_committed=0 rc=0 claim
  if [ -n "$parent" ]; then
    [ "$(cat "$OSRC_JOBS/$parent/.resume.claim/job")" = "$1" ] || return 1
    echo "$$" > "$OSRC_JOBS/$1/resume-started" || return 1
  fi
  run_job "$@" || rc=$?
  if [ -n "$parent" ] && [ "$_cap_committed" = 0 ]; then
    claim="$OSRC_JOBS/$parent/.resume.claim"
    if [ "$(cat "$claim/job" 2>/dev/null)" = "$1" ]; then
      mv "$claim" "$OSRC_JOBS/$1/resume-refused"
    fi
  fi
  return "$rc"
}

# A detached launcher can exit before the supervisor enters _cap_run_job.
# A slot wait is still live. Only recover a dead process before dispatch.
_cap_recover_claim() (
  local claim="$1/.resume.claim" child jd pid file ref plan=""
  [ ! -e "$claim/armed" ] && [ -s "$claim/job" ] || return 1
  child="$(cat "$claim/job")" || return 1
  case "$child" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  jd="$OSRC_JOBS/$child"
  [ -d "$jd" ] && [ ! -L "$jd" ] && [ ! -e "$jd/pid" ] || return 1
  file="$jd/resume-started"
  [ -e "$file" ] || file="$jd/resume-launch-pid"
  if [ -e "$file" ]; then
    pid="$(cat "$file")" && _factory_owner_dead "$pid" "" || return 1
  else
    case "$(cat "$jd/status" 2>/dev/null)" in failed|canceled) ;; *) return 1 ;; esac
  fi
  # Elect one reaper per child. A racing retry may already own a fresh claim.
  _osrc_guarded_mutex_acquire "$jd/resume-recovery" || return 1
  trap '_osrc_guarded_mutex_release "$jd/resume-recovery"' EXIT
  [ ! -e "$claim/armed" ] && [ "$(cat "$claim/job" 2>/dev/null)" = "$child" ] || return 1
  if [ -f "$1/task_ref" ]; then
    ref="$(cat "$1/task_ref")" && _plan_name_ok "${ref%%/*}" && _task_id_ok "${ref#*/}" || return 1
    plan="${ref%%/*}"
    _plan_lock "$plan" || return 1
    trap '_plan_unlock "$plan"; _osrc_guarded_mutex_release "$jd/resume-recovery"' EXIT
    # Attachment may have completed just before a crash. Never reclaim a
    # reservation once the task has changed hands.
    jq -e --arg old "${1##*/}" '.job==$old' "$OSRC_HOME/plans/$plan/tasks/${ref#*/}.json" >/dev/null || return 1
    rm -f "$OSRC_HOME/plans/$plan/token-legs/$child" || return 1
  fi
  mv "$claim" "$jd/resume-refused" || return 1
  if ! _osrc_job_ended "$(cat "$jd/status" 2>/dev/null)"; then
    echo failed > "$jd/status"
    echo resume-supervisor-exited > "$jd/reason"
  fi
  echo "resume: supervisor for $child exited before arming. The parked job can resume again." >&2
)
