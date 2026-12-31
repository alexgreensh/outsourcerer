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
    wt="$(jq -er .path "$old/worktree.json")" &&
      wbr="$(jq -er .branch "$old/worktree.json")" &&
      wbase="$(jq -er .base_sha "$old/worktree.json")"
  fi
}

_cap_bind() {
  [ -n "${OSRC_CAP_PARENT:-}" ] || return 0
  local claim="$OSRC_JOBS/$OSRC_CAP_PARENT/.resume.claim"
  ( set -C; printf '%s\n' "$1" > "$claim/job" )
}

_cap_attach() {
  local jd="$1" old="$2" ref tok
  if [ ! -f "$old/task_ref" ]; then [ ! -f "$jd/task_ref" ]; return; fi
  ref="$(cat "$jd/task_ref")" && cmp -s "$jd/task_ref" "$old/task_ref" &&
    tok="$(cat "$jd/task_attempt")" && cmp -s "$jd/task_attempt" "$old/task_attempt" || return 1
  FACTORY_EVENT_NOTE="resume ${old##*/} as ${jd##*/}" _task_update_locked "${ref%%/*}" "${ref#*/}" '
    select(.job==$old and .attempt_token==$tok and (.worktree // "")==$wt and (.branch // "")==$branch
        and ($wt=="" or (.base_sha // $base)==$base))
    | select(.state=="running" or (.state=="held" and .hold.generated==true and
        (.hold.person_only!=true) and (.hold.reason | test("(cash|token)-cap-parked"))))
    | .state="running" | .job=$job | del(.hold)
    | .jobs=((.jobs // []) + [$old,$job] | reduce .[] as $j ([]; if index($j) then . else .+[$j] end))' \
    --arg old "${old##*/}" --arg job "${jd##*/}" --arg tok "$tok" --arg wt "${wt:-}" --arg branch "${wbr:-}" --arg base "${wbase:-}"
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
  : > "$old/.resume.claim/armed"
  mv -f "$old/.resume.claim/receipt" "$state"
  unset OSRC_CAP_PARENT
  return 0
}

_cap_run_job() {
  local parent="${OSRC_CAP_PARENT:-}" _cap_committed=0 rc=0 claim
  run_job "$@" || rc=$?
  if [ -n "$parent" ] && [ "$_cap_committed" = 0 ]; then
    claim="$OSRC_JOBS/$parent/.resume.claim"
    if [ "$(cat "$claim/job" 2>/dev/null)" = "$1" ]; then
      mv "$claim" "$OSRC_JOBS/$1/resume-refused"
    fi
  fi
  return "$rc"
}
