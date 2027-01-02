# shellcheck shell=bash
# lib/plan-auto.sh: a started plan advances by itself, and says so when it cannot.
#
# `plan run` moves a plan only while it runs. This file keeps a started plan moving after that call
# returned: one small background driver per plan runs a `plan run --once` pass every
# OSRC_PLAN_ADVANCE_SECS (default 60, below the heartbeat's 300): a finished job is checked, landed
# when the plan was started with --auto-land, retried or held, and ready tasks start.
#
# The driver (`plan keep <plan>`, internal) is its own process, so a slow heartbeat tick or a long
# check in another plan never delays it. `plan run`, the task commands, the heartbeat, the watcher
# and every `supervise` poll restart one that died; keeper.lock allows one per plan.
#
# A plan is also a supervise target, plan.<name>, recorded for the session that started it. Whatever
# the driver cannot settle (a held task, a failed task or check, a land conflict, a plan that stopped
# moving) is an EVENT with the exact NEXT command, repeated on the usual reminder clock until it is
# settled; a finished plan is one `done` event.
#
# plans/<plan>/auto.json: {mode, finished, owner, cwd, depth, max, auto_land, setup, provider}
#   mode on      full passes, with the options of the last `plan run`
#   mode check   the task was started by hand (`task start`): finished jobs are checked, but the
#                other ready tasks wait for a `plan run` (an event says so)
#   mode capped  an explicit --max-minutes ran out: nothing moves, an event says so
#   mode off     `plan auto off`, or Ctrl-C on `plan run`: nothing moves and nothing is reported
# Off with OSRC_PLAN_AUTO=0 and wherever the heartbeat is off (OSRC_HEARTBEAT_DISABLED=1,
# OSRC_FLEET_SUPERVISION=0, Windows). supervise then still reports a finished job that nobody checked.
# Spend consent is never stored: a paid launch that needs it is refused, and that raises the event.

_pa_enabled() {
  [ "${OSRC_PLAN_AUTO:-1}" != 0 ] && [ "${OSRC_HEARTBEAT_DISABLED:-0}" != 1 ] && [ "${OSRC_FLEET_SUPERVISION:-1}" != 0 ] || return 1
  [ "${OSRC_PLATFORM:-}" != windows ] || return 1
  # A script that only sourced the engine is not the engine: never start that script as the driver.
  [ "${OSRC_SOURCED:-}" != 1 ] || [ -n "${OSRC_PLAN_KEEPER_EXE:-}" ]
}
_pa_file() { printf '%s/auto.json' "$(_plan_dir "$1")"; }
_pa_get() { _ff_jq -r --arg k "$2" '.[$k] // "" | tostring' "$(_pa_file "$1")" 2>/dev/null; }
_pa_set() { # <plan> <jq filter> [jq args...]
  local f cur new p="$1" flt="$2"; shift 2
  f="$(_pa_file "$p")"; cur='{}'
  if [ -e "$f" ]; then
    cur="$(_ff_jq -cse 'select(length == 1) | .[0] | objects' "$f")" || return 1
  fi
  new="$(printf '%s' "$cur" | _ff_jq -c "$@" "$flt")" && [ -n "$new" ] && _factory_write_json "$f" "$new"
}
_pa_owner() { # <plan> -> the session that owns it now (`adopt` moves the marker), else the recorded one
  local f; for f in "$OSRC_HOME"/owners/*/"plan.$1"; do [ -f "$f" ] && { f="${f%/*}"; printf '%s' "${f##*/}"; return 0; }; done
  _pa_get "$1" owner
}
_pa_own() { # <plan>: put the owner's marker (back)
  local o; o="$(_owner_sid "$(_pa_get "$1" owner)")"; [ -n "$(_pa_get "$1" owner)" ] && [ -n "$o" ] || return 0
  CLAUDE_CODE_SESSION_ID="$o" _owner_record "plan.$1"
}
_pa_disown() { rm -f "$OSRC_HOME"/owners/*/"plan.$1" 2>/dev/null; return 0; }

# _pa_enroll <plan> <mode> [max] [auto-land] [setup]: record how this plan is driven from here on.
_pa_enroll() {
  [ -z "${_PA_KEEPER:-}" ] || return 0
  local prov=""; [ "${PROVIDER_EXPLICIT:-0}" != 1 ] || prov="${PROVIDER:-}"
  _pa_set "$1" '{mode:$m, finished:false, owner:$o, cwd:$c, depth:$d, max:$x, auto_land:($l == "1"), setup:$s, provider:$p}' \
    --arg m "$2" --arg o "$(_owner_sid)" --arg c "$PWD" --arg d "${OUTSOURCERER_DEPTH:-0}" --arg x "${3:-}" --arg l "${4:-0}" \
    --arg s "${5:-}" --arg p "$prov" || return 1
  _pa_disown "$1"; _pa_own "$1"
}

# _pa_lock <run.lock>: the plan's run lock. A hand-run `plan run` waits for the driver's current
# pass instead of being told the plan is busy.
_pa_lock() {
  local rc t0 said=0; t0="$(date +%s)"
  while :; do
    _ff_lock_acquire "$1"; rc=$?
    [ "$rc" = 1 ] && [ -z "${_PA_KEEPER:-}" ] && [ -f "${1%/*}/auto.pass" ] \
      && [ $(( $(date +%s) - t0 )) -lt "$(_ff_num "${OSRC_PLAN_PASS_WAIT:-120}" 120)" ] || return "$rc"
    [ "$said" = 1 ] || { said=1; echo "waiting for this plan's automatic pass to end..." >&2; }
    sleep 1
  done
}

# _pa_after <plan> <plan-run rc> <1 when --max-minutes was given>: what happens once the call returned.
_pa_after() {
  [ -z "${_PA_KEEPER:-}" ] || return 0
  case "$2" in
    0) _pa_set "$1" '.finished = true'; _pa_disown "$1"; return 0 ;;   # the caller just read it
    2) [ "${3:-0}" != 1 ] || { _pa_set "$1" '.mode = "capped"'; return 0; } ;;
  esac
  _pa_enabled || return 0
  if [ "$2" = 3 ] && [[ "$(_plan_cash_stop "$1")" == "Plan held:"* ]]; then return 0; fi
  _pa_ensure "$1"
  echo "$1 keeps advancing in the background; what needs you arrives as an event (outsourcerer supervise). Stop that with: outsourcerer plan auto off $1"
}

# ---- what a plan needs ---------------------------------------------------------------------------

# _pa_contained <repo> <head> <branch>: the build is already part of <branch> (merged by other work).
_pa_contained() { [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && git -C "$1" merge-base --is-ancestor "$2" "$3" 2>/dev/null; }

_pa_item() { # <id> <kind> <why> <next>: one more thing the plan cannot settle; the first one leads
  PA_ST=need; PA_SIG="$PA_SIG|$1:$2:$3"; PA_N=$((PA_N + 1))
  if [ "$PA_N" = 1 ]; then PA_K="$2"; PA_NX="$4"; PA_D="$1: $3"
  elif [ "$PA_N" -le 4 ]; then PA_D="$PA_D · $1: $3 [$4]"
  else PA_D="$PA_D · $1"; fi
}

# _pa_eval <plan> -> PA_ST gone|off|finished|moving|need, PA_K/PA_D/PA_NX the event, PA_SIG its
# identity, PA_MOVE=1 while a pass could still move something.
_pa_eval() {
  local plan="$1" pd mode v us s q row id kind why wt head into repo base job st lim now counts active ready todo other age on=0 opts
  PA_ST=gone; PA_K=""; PA_D=""; PA_NX=""; PA_SIG=""; PA_MOVE=0; PA_N=0
  pd="$(_plan_dir "$plan")"; [ -f "$pd/plan.json" ] || return 0
  PA_ST=off; mode="$(_pa_get "$plan" mode)"; case "$mode" in on|check|capped) ;; *) return 0 ;; esac
  v="$(_task_view "$plan" 2>/dev/null)" || v=""
  q="$(_osrc_q "$plan")"; s="$(_osrc_q "$SCRIPT_PATH")"; us="$(printf '\037')"; now="$(date +%s)"
  if [ -z "$v" ]; then _pa_item plan failed "its task files cannot be read" "$s plan show $q"; return 0; fi
  [ "$v" != '[]' ] || return 0
  [ "${2:-}" != observe ] || _plan_clash_events "$plan" "$pd" "$v" "$3" "$4"
  PA_ST=moving
  repo="$(_ff_jq -r '.repo // ""' "$pd/plan.json" 2>/dev/null)"; base="$(_ff_jq -r '.base_branch // ""' "$pd/plan.json" 2>/dev/null)"
  opts="$(printf ' --max-parallel %s' "$(_pa_get "$plan" max)")"; [ "$opts" != " --max-parallel " ] || opts=""
  [ "$(_pa_get "$plan" auto_land)" != true ] || opts="$opts --auto-land"
  # Held, failed and not-landed tasks, questions first.
  while IFS="$us" read -r id kind why wt head; do
    [ -n "$id" ] || continue
    case "$kind" in
      question) _pa_item "$id" question "held: $why" "$s task release $id --plan $q --answer '<your answer>'" ;;
      failed) _pa_item "$id" failed "failed: $why" "$s task retry $id --plan $q" ;;
      land)
        into="$(_ff_jq -r '.land.into // ""' "$pd/tasks/$id/evidence.json" 2>/dev/null)"; into="${into:-$base}"
        _pa_contained "$repo" "$head" "$into" && continue
        row="$s land $id --plan $q"; [ -z "$into" ] || [ "$into" = "$base" ] || row="$row --into $(_osrc_q "$into")"
        # The land that conflicted recorded it with the build it tried; the wording of the reason varies.
        if [ -d "$wt" ] && [ -n "$into" ] && _ff_jq -e --arg h "$head" '
          .land.verdict == "conflict" and .land.head_sha == $h and
          (.land.conflicts | type == "array" and any(.[]; type == "string" and length > 0))
        ' "$pd/tasks/$id/evidence.json" >/dev/null 2>&1; then
          row="git -C $(_osrc_q "$wt") rebase $(_osrc_q "$into") && $row"; fi
        _pa_item "$id" failed "not landed: $why" "$row" ;;
    esac
  done <<EOF_NEED
$(printf '%s' "$v" | _ff_jq -r '
    def c: (. // "" | tostring | gsub("[[:cntrl:]]+"; " ") | .[0:240]);
    [ .[] | if .state == "held" then [0, .id, "question", (.hold.reason | c), "", ""]
            elif .state == "failed" then [1, .id, "failed", (.result | c), "", ""]
            elif '"$_FF_JQ_LANDFAIL"' then [2, .id, "land", (.land_error | c), (.worktree | c), (.head_sha | c)]
            else empty end ] | sort_by(.[0])[] | .[1:] | join("\u001f")' 2>/dev/null)
EOF_NEED
  counts="$(printf '%s' "$v" | _ff_jq -r 'def n(f): [.[] | select(f)] | length;
    [n(.state == "running" or .state == "verifying"), n(.derived == "ready"), n(.state == "todo"),
     n((.state == "done" and .auto_land_pending == true) or (.state == "held" and ((.hold.until_epoch // 0) | tonumber? // 0) > 0))] | join(" ")')"
  read -r active ready todo other <<<"$counts"
  active="$(_ff_num "$active" 0)"; ready="$(_ff_num "$ready" 0)"; todo="$(_ff_num "$todo" 0)"; other="$(_ff_num "$other" 0)"
  if [ "$mode" != capped ] && { [ "$active" -gt 0 ] || [ "$other" -gt 0 ] || { [ "$mode" = on ] && [ "$ready" -gt 0 ]; }; }; then PA_MOVE=1; fi
  # A driver gets OSRC_PLAN_STUCK_SECS to act; without one, a finished job is reported at once.
  lim=0; if [ "$mode" != capped ] && _pa_enabled; then on=1; lim="$(_ff_num "${OSRC_PLAN_STUCK_SECS:-300}" 300)"; fi
  while IFS="$us" read -r id job; do
    [ -n "$job" ] && [ -d "$OSRC_JOBS/$job" ] || continue
    st="$(OSRC_RECONCILE_READ_ONLY=1 _reconcile_status "$job" 2>/dev/null)"
    _osrc_job_ended "$st" || continue
    age=$(( now - $(_ff_num "$(_mtime "$OSRC_JOBS/$job/status" 2>/dev/null)" "$now") ))
    [ "$age" -ge "$lim" ] || continue
    _pa_item "$id" stalled "its job $job ended ($st) and nothing has checked it$(_pa_why "$pd" "$on" "$mode")" "$s plan run $q --once$opts"
  done <<EOF_RUN
$(printf '%s' "$v" | _ff_jq -r '.[] | select(.state == "running" and (.job // "") != "") | .id + "\u001f" + .job')
EOF_RUN
  [ "$mode" != check ] || lim=0
  why=""
  if [ "$ready" -gt 0 ]; then why="$(_plan_cash_stop "$plan")"; fi
  id="$(printf '%s' "$v" | python3 -I "$_OSRC_FACTORY_DIR/lib/plan_clocks.py" "$pd" "$now" "$lim" "${why:+reserved}")" ||
    _pa_item plan failed "cannot track task progress" "$s plan show $q"
  if [ "$ready" -gt 0 ] && [ "$active" = 0 ] && [[ "$why" == "Plan held:"* ]]; then
    PA_MOVE=0
    _pa_item plan question "$why" "$s plan status $q"
  elif [ "$ready" -gt 0 ]; then
    if [ -n "$id" ]; then
      if [ "$mode" = check ]; then _pa_item "$id" idle "ready, not started: this plan's tasks were started by hand" "$s plan run $q --once$opts"
      else _pa_item "$id" stalled "ready, not started$(_pa_why "$pd" "$on" "$mode")" "$s plan run $q --once$opts"; fi
    fi
  elif [ "$active" = 0 ] && [ "$todo" -gt 0 ] && [ "$PA_N" = 0 ]; then
    row="$(printf '%s' "$v" | _ff_jq -r '[.[] | select(.derived == "blocked")] | first | .id as $i | (.blocked_by[0] // {}) | [$i, .id // "", .state // ""] | join(" ")')"
    read -r id job st <<<"$row"
    _pa_item "$id" question "cannot start: it waits on $job, which is $st" "$s task retry $job --plan $q"
  fi
  [ "$PA_N" -le 4 ] || PA_D="$PA_D ($PA_N in all)"
  if [ "$PA_ST" = moving ] && [ "$active" = 0 ] && [ "$todo" = 0 ] && [ "$PA_MOVE" = 0 ]; then
    PA_ST=finished; PA_K=done; PA_NX="$s plan show $q"
    PA_D="plan $plan finished: $(printf '%s' "$v" | _ff_jq -r '[.[] | select(.state == "done")] | length') task(s) done"
    row="$(_plan_records finish "$plan" <<<"$v")" || row=""
    [ -z "$row" ] || PA_D="$PA_D. $row"
    row=""
    while IFS="$us" read -r id head; do
      [ -n "$id" ] || continue; _pa_contained "$repo" "$head" "$base" && continue
      [ -n "$row" ] || PA_NX="$s land $id --plan $q"
      row="$row${row:+, }$id"
    done <<EOF_LAND
$(printf '%s' "$v" | _ff_jq -r '.[] | select(.state == "done" and .shape == "ship" and ((.landed // false) | not) and (.pr // "") == ""
    and (.deliver // "local") == "local" and (.land_error // "") == "") | .id + "\u001f" + (.head_sha // "")')
EOF_LAND
    [ -z "$row" ] || PA_D="$PA_D; not landed yet: $row"
    PA_SIG="$(printf '%s' "$v" | _ff_jq -r '[.[] | .id + ":" + .state] | join(",")')"
  else [ "$PA_N" = 0 ] || PA_D="plan $plan needs you: $PA_D"; fi
  PA_SIG="$(printf '%s' "$PA_SIG" | cksum | awk '{print $1}')"
}
_pa_changed() { # <plan dir> -> mtime of its most recently changed task
  local f m best=0; for f in "$1"/tasks/t*.json; do m="$(_ff_num "$(_mtime "$f" 2>/dev/null)" 0)"; [ "$m" -le "$best" ] || best="$m"; done; printf '%s' "$best"
}
_pa_why() { # <plan dir> <driver on> <mode>
  if [ "$3" = capped ]; then printf ': the plan run reached its --max-minutes'
  elif [ "$2" = 0 ]; then printf ' (automatic advancing is off here)'
  else printf '%s' "$(grep -E 'launches paused|not started this pass|incomplete flow|ERROR' "$1/auto.log" 2>/dev/null | tail -1 | tr -d '[:cntrl:]' | sed 's/^ */: /' | cut -c1-200)"; fi
}

# The plan as a supervise target (called by _sv_observe with the SV_* outputs reset).
_sv_observe_plan() { # <plan.NAME>
  local plan="${1#plan.}"
  if [ "${src:-}" = stopguard ]; then _pa_eval "$plan"
  else _pa_eval "$plan" observe "${src:-supervise}" "${owner:-}"; fi
  SV_H="$PA_SIG"
  case "$PA_ST" in
    finished) SV_K="$PA_K"; SV_D="$PA_D"; SV_NX="$PA_NX"; SV_DROP=1; return 0 ;;
    need) SV_K="$PA_K"; SV_D="$PA_D"; SV_NX="$PA_NX"; SV_OUT=1; SV_PEND="$PA_MOVE" ;;
    moving) SV_OUT=1; SV_PEND=1
      _sv_state_read "$1"; [ "$SVS_LK" = - ] || { SVS_LK=-; _sv_state_write "$1"; } ;;   # settled: the same trouble later is new
    *) SV_DROP=1; return 0 ;;
  esac
  _pa_ensure "$plan"
}
_pa_live_state() { # <plan.NAME> -> live|waiting|done|gone, for the stop guard
  _pa_eval "${1#plan.}"
  case "$PA_ST" in moving) printf live ;; need) printf waiting ;; finished) printf done ;; *) printf gone ;; esac
}

# ---- the driver ----------------------------------------------------------------------------------

_pa_alive() { # <plan dir>
  local pid="" ident=""; read -r pid ident 2>/dev/null < "$1/keeper.lock/owner"
  [ -n "$pid" ] && ! _ff_owner_dead "$pid" "$ident"
}
# A plan nobody touched for OSRC_PLAN_KEEP_HOURS (24) and that cannot move keeps no process; supervise
# still reports it.
_pa_fresh() { [ $(( $(date +%s) - $(_pa_changed "$1") )) -lt $(( $(_ff_num "${OSRC_PLAN_KEEP_HOURS:-24}" 24) * 3600 )) ]; }

_pa_ensure() { # <plan>: start its driver unless one is alive
  local pd m; _pa_enabled || return 0
  [ -z "${OSRC_STEP_GROUP:-}" ] || return 0   # it would stop with this loop step (lib/loop_guard.py)
  pd="$(_plan_dir "$1")"; [ -f "$pd/auto.json" ] || return 0
  ! _pa_alive "$pd" || return 0
  case "$(_pa_get "$1" mode):$(_pa_get "$1" finished)" in on:true|check:true|capped:true|off:*|:*) return 0 ;; esac
  m="$(_ff_num "$(_mtime "$pd/keeper.spawn" 2>/dev/null)" 0)"; [ $(( $(date +%s) - m )) -ge 10 ] || return 0   # one is starting
  _pa_fresh "$pd" || { _pa_eval "$1"; [ "$PA_MOVE" = 1 ]; } || return 0
  : > "$pd/keeper.spawn" 2>/dev/null || return 0
  # A launcher's own job, worktree and one-command consent never reach the plan's workers.
  ( unset OSRC_JOB_DIR OSRC_WORKER_ID OSRC_WORKTREE OSRC_WORKTREE_BASE OSRC_WORKTREE_REQUIRED OSRC_TASK_REF OSRC_TASK_ATTEMPT OSRC_TASK_SHAPE \
      OSRC_SPEND_OK OSRC_SPEND_NEXT OSRC_SOURCED OSRC_FACTORY_ROOT
    export OUTSOURCERER_DEPTH="$(_ff_num "$(_pa_get "$1" depth)" 0)" CLAUDE_CODE_SESSION_ID="$(_pa_owner "$1")"
    [ -n "$CLAUDE_CODE_SESSION_ID" ] || unset CLAUDE_CODE_SESSION_ID
    cd "$(_pa_get "$1" cwd)" 2>/dev/null || cd "$OSRC_HOME" || exit 0
    set -m   # own group: the job that starts it must not take it down
    nohup "${OSRC_PLAN_KEEPER_EXE:-$SCRIPT_PATH}" plan keep "$1" </dev/null >/dev/null 2>&1 7>&- 8>&- 9>&- & ) 2>/dev/null
  return 0
}

_pa_pass() ( # <plan> <mode>: one `plan run --once` with the recorded options
  _FF_LOCK=""; _PA_KEEPER=1; set -- "$@" "$(_pa_get "$1" max)" "$(_pa_get "$1" setup)" "$(_pa_get "$1" provider)"
  [ "$2" = on ] || _ff_dispatch() { _FF_MOVED=0; }   # started by hand: check what ran, start nothing
  if [ -n "$5" ]; then PROVIDER="$5"; PROVIDER_EXPLICIT=1; OSRC_PROVIDER_ARG=1; fi
  local -a a=(--once); [ -z "$3" ] || a+=(--max-parallel "$3"); [ -z "$4" ] || a+=(--setup "$4")
  [ "$(_pa_get "$1" auto_land)" != true ] || a+=(--auto-land)
  cmd_plan_run "$1" "${a[@]}"
)

cmd_plan_keep() { # <plan>: internal, the detached driver
  local plan="${1:-}" pd iv mode id own
  _ff_name_ok "$plan" || return 1
  pd="$(_plan_dir "$plan")"; [ -f "$pd/auto.json" ] && _pa_enabled || return 0
  _ff_lock_acquire "$pd/keeper.lock" || return 0
  trap '_ff_lock_release' EXIT; trap 'exit 0' TERM INT HUP
  iv="$(_ff_num "${OSRC_PLAN_ADVANCE_SECS:-60}" 60)"; [ "$iv" -ge 1 ] || iv=60
  id="plan.$plan"
  # The lock is re-read every round: a plan that was removed, or made again, is no longer this driver's.
  while own="$(cat "$pd/keeper.lock/owner" 2>/dev/null)" && [ "$own" = "$_FF_LOCK_OWNER" ]; do
    mode="$(_pa_get "$plan" mode)"; [ "$(_pa_get "$plan" finished)" != true ] || break
    case "$mode" in on|check|capped) ;; *) break ;; esac
    local receipt result="nothing found"
    receipt="$(_quiet_job start "plan/$plan" "$iv" "${OSRC_FACTORY_VERIFY_STALE_SECS:-900}")"
    _osrc_sweep_tick >/dev/null 2>&1 || :
    _pa_eval "$plan"
    if [ "$PA_MOVE" = 1 ]; then
      [ "$(_ff_num "$(wc -c 2>/dev/null < "$pd/auto.log" | tr -d ' ')" 0)" -le 262144 ] || { tail -c 65536 "$pd/auto.log" > "$pd/auto.log.1" && mv -f "$pd/auto.log.1" "$pd/auto.log"; }
      result="found 1"
      : > "$pd/auto.pass"
      _pa_pass "$plan" "$mode" >> "$pd/auto.log" 2>&1 || case $? in
        2|3|4|124) : ;;  # settled with issues, captain needed, another driver, still running
        *) result=failed ;;
      esac
      rm -f "$pd/auto.pass"
    elif ! _pa_fresh "$pd"; then
      _quiet_job finish "plan/$plan" "$receipt" "skipped: inactive plan"; break
    fi
    _quiet_job finish "plan/$plan" "$receipt" "$result"
    _sv_observe_emit "$id" "$(_sv_now)" keeper "$(_pa_owner "$plan")"
    if [ "$SV_K" = done ]; then _pa_set "$plan" '.finished = true'; break; fi
    sleep "$iv" & wait "$!" 2>/dev/null
  done
  return 0
}

# _pa_sweep <src>: every plan that is being driven. Restarts dead drivers, reopens a finished plan
# whose tasks changed since (a task added, a land that failed), and reports plans no session owns.
_pa_sweep() {
  local f plan mode fin
  for f in "$OSRC_HOME"/plans/*/auto.json; do
    [ -f "$f" ] || continue
    plan="${f%/auto.json}"; plan="${plan##*/}"
    read -r mode fin <<<"$(_ff_jq -r '"\(.mode // "off") \(.finished // false)"' "$f" 2>/dev/null)"
    case "$mode" in on|check|capped) ;; *) continue ;; esac
    if [ "$fin" = true ]; then
      [ -n "$(find "${f%/*}/tasks" -name 't*.json' -newer "$f" 2>/dev/null | head -1)" ] || continue
      _pa_eval "$plan"
      if [ "$PA_ST" = finished ]; then _pa_set "$plan" '.finished = true'; continue; fi
      _pa_set "$plan" '.finished = false'; _pa_own "$plan"
    fi
    _pa_ensure "$plan"
    [ "$1" != poke ] && [ -z "$(ls "$OSRC_HOME"/owners/*/"plan.$plan" 2>/dev/null)" ] || continue
    _sv_observe_emit "plan.$plan" "$(_sv_now)" "$1" ""
    [ "$SV_K" != done ] || _pa_set "$plan" '.finished = true'
  done
  return 0
}

# _pa_poke <what>: after a task command or a land by hand, never inside a scheduler pass.
_pa_poke() {
  [ -z "${_FF_LOCK:-}" ] && [ -z "${_PA_KEEPER:-}" ] || return 0
  case "$1" in ls|list|show|ready|brief|-h|--help|help) return 0 ;; esac
  case "$1" in start|dispatch) [ -z "${_TASK_PLAN:-}" ] || [ -f "$(_pa_file "$_TASK_PLAN")" ] || _pa_enroll "$_TASK_PLAN" check ;; esac
  _pa_sweep poke
}

cmd_plan_auto() { # [status|on|off] [plan]
  local sub=status plan mode
  case "${1:-}" in on|off|status) sub="$1"; shift ;; -h|--help) echo "usage: plan auto [status|on|off] [plan]"; return 0 ;; esac
  plan="$(_plan_resolve ${1:+"$1"})" && [ -n "$plan" ] || return 1
  [ -d "$(_plan_dir "$plan")" ] || die "no plan named '$plan' (see: plan ls)"
  case "$sub" in
    on)
      _pa_enabled || { echo "$plan: automatic advancing is switched off here (OSRC_PLAN_AUTO, OSRC_HEARTBEAT_DISABLED, OSRC_FLEET_SUPERVISION, or Windows); use: outsourcerer plan run $plan" >&2; return 1; }
      if [ -f "$(_pa_file "$plan")" ]; then
        _pa_set "$plan" '.mode = "on" | .finished = false' && _pa_own "$plan"
      else
        _pa_enroll "$plan" on
      fi || { echo "$plan: cannot save automatic advancing or its owner, check $(_pa_file "$plan")" >&2; return 1; }
      _pa_ensure "$plan"; echo "$plan advances by itself." ;;
    off) _pa_set "$plan" '.mode = "off"' || { echo "$plan: cannot disable advancing, check $(_pa_file "$plan")" >&2; return 1; }
      _pa_disown "$plan"; echo "$plan no longer advances by itself; running jobs keep going. Resume with: outsourcerer plan run $plan" ;;
    *) mode="$(_pa_get "$plan" mode)"; _pa_eval "$plan"
       printf '%s: %s, %s%s%s\n' "$plan" "${mode:-never started}" "$PA_ST" "$(_pa_alive "$(_plan_dir "$plan")" && printf ', driver running')" "${PA_D:+
  $PA_D
  next: $PA_NX}" ;;
  esac
}
