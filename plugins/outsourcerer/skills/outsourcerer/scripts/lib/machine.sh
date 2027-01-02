#!/usr/bin/env bash
# lib/machine.sh -- a job this computer sent to another one. Record: $OSRC_HOME/machines/jobs/<id>.json
#   state   what to show and act on; `unknown` when the other computer could not be asked
#   known   the last state it confirmed
# A lost connection never means failed: the job may be running there. Work may run elsewhere only after
# _machine_reclaim says so. Map: docs/STATE-MACHINES.md. The other side: lib/machine-host.sh.

_machine_file() { printf '%s/machines/jobs/%s.json' "$OSRC_HOME" "$1"; }
_machine_get() { jq -r --arg k "$2" '.[$k] // ""' "$(_machine_file "$1")" 2>/dev/null; }

_machine_transport() { python3 -I "$_OSRC_FACTORY_DIR/lib/machine_io.py" ssh "$@" | head -c 65537; }
_machine_exists() { _osrc_id_ok "${1:-}" && [ -f "$(_machine_file "$1")" ]; }

_machine_update() {   # <id> <jq args...>, under the record's lock
  local f n=0 rc; f="$(_machine_file "$1")"; shift
  until _osrc_lock "$f.lock"; do n=$((n + 1)); [ "$n" -lt 50 ] || return 1; sleep 0.1; done
  _osrc_jq_set "$f" "$@"; rc=$?
  _osrc_unlock "$f.lock"
  return "$rc"
}

# Two answers can arrive out of order, so the order is checked in the same step that writes: a job
# never goes back, and one that ended stays ended.
_MACHINE_RANK='def rank: {offered:0,accepted:1,running:2,canceling:3}[.] // 4;'
_machine_confirm() {   # <id> <reply> <jq filter that sets the state>
  _machine_update "$1" --argjson r "$2" "$_MACHINE_RANK
    if (.known | rank) == 4 or (\$r.state | rank) < (.known | rank) then .
    elif \$r.state == \"refused\" and .known != \"offered\" then .state=\"unknown\" | .reason=\"contradictory refusal\"
    else $3 | .known = .state | .reason = (\$r.reason // \"\") | .branch = (\$r.branch // \"\") | .head = (\$r.head // \"\") | .result = (\$r.result // \"\") end"
}
_machine_unsure() {   # <id> <why>
  _machine_update "$1" --arg why "$2" "$_MACHINE_RANK"' if (.known | rank) == 4 then . else .state="unknown" | .reason=$why end'
}

_machine_apply() {   # <id> <reply>
  case "$(printf '%s' "$2" | jq -r .state)" in
    accepted)  _machine_confirm "$1" "$2" '.state="accepted"' ;;
    running)   _machine_confirm "$1" "$2" '.state="running"' ;;
    canceling) _machine_confirm "$1" "$2" '.state="canceling"' ;;
    done)      if [ -n "$(_machine_get "$1" root)" ] && ! _machine_receive "$1" "$2"; then
                 # The host has seen the id. Never replay the offer to fetch a result.
                 _machine_update "$1" "$_MACHINE_RANK"' if (.known | rank)==4 then . else
                   if .known=="offered" then .known="running" else . end |
                   .state="unknown" | .reason="cannot verify the result branch yet, retry status" end'
                 return 1
               fi
               _machine_confirm "$1" "$2" '.state="done"' ;;
    failed)    _machine_confirm "$1" "$2" '.state="failed"' ;;
    blocked)   _machine_confirm "$1" "$2" '.state="blocked"' ;;
    canceled)  _machine_confirm "$1" "$2" '.state="canceled"' ;;
    # Refused after it was accepted would be a contradiction, and believing it could start a second worker.
    refused)   if [ "$(_machine_get "$1" known)" = offered ]; then _machine_confirm "$1" "$2" '.state="refused"'
               else _machine_unsure "$1" "it accepted this job and now says it refused it"; fi ;;
    # Not proof that it is free to run here: the offer may still be on its way.
    absent)    _machine_unsure "$1" "it has no record of this job" ;;
    *)         _machine_unsure "$1" "it answered with a state this version does not know" ;;
  esac
}

# _machine_ask <id> <op> -> send, then record the answer. rc 1 when there was no usable answer.
_machine_ask() {
  local f req reply target; f="$(_machine_file "$1")"
  req="$(jq -c --arg op "$2" '{v:1,op:$op,id} + (if $op == "offer" then {job} else {} end)' "$f" 2>/dev/null)" || return 1
  target="$(jq -r '.target // .machine' "$f")" || return 1
  if reply="$(printf '%s\n' "$req" | _machine_transport "$target")" &&
    printf '%s' "$reply" | jq -Rse --arg id "$1" 'utf8bytelength<=65536 and (fromjson | .v == 1 and .id == $id
      and (.state | type == "string" and test("^[a-z]+\\z"))
      and ([.reason,.result,.head,.branch] | all(. == null or type == "string"))
      and (if .state=="done" then true else (.branch//"")=="" and (.head//"")=="" end))' >/dev/null 2>&1; then
    _machine_apply "$1" "$reply"; return
  fi
  _machine_unsure "$1" "can't check, no reliable answer"
  return 1
}

# _machine_offer <id> <machine> <job-json> -> saved before it is sent, so a crash cannot lose a job that
# the other computer accepted.
_machine_offer() {
  local f tmp; f="$(_machine_file "$1")"
  _osrc_id_ok "$1" || return 2
  ( umask 077; mkdir -p "${f%/*}" ) 2>/dev/null || return 2
  tmp="$(umask 077; mktemp "${f%/*}/.new.XXXXXX")" || return 2
  jq -cn --arg id "$1" --arg m "$2" --argjson job "$3" --arg target "${4:-$2}" --arg root "${5:-}" \
    '{id:$id,machine:$m,job:$job,target:$target,root:$root,known:"offered",cancel:false} | .state="offered"' > "$tmp" 2>/dev/null \
    && ln "$tmp" "$f" 2>/dev/null || { rm -f "$tmp"; return 2; }
  rm -f "$tmp"; ! type _launch_watch_stop >/dev/null 2>&1 || _launch_watch_stop
  _machine_ask "$1" offer
}

# _machine_sync <id> -> ask again. A cancel that never got through is sent again, and so is an offer.
_machine_sync() {
  local known; known="$(_machine_get "$1" known)"
  [ -n "$known" ] || return 2
  case "$known" in offered|accepted|running|canceling) ;; *) return 0 ;; esac   # ended
  if [ "$(_machine_get "$1" cancel)" = true ]; then _machine_ask "$1" cancel
  elif [ "$known" = offered ] && [ "$(_machine_get "$1" withdraw)" = true ]; then _machine_ask "$1" withdraw
  elif [ "$known" = offered ]; then _machine_ask "$1" offer
  else _machine_ask "$1" status; fi
}

_machine_cancel() {
  _machine_update "$1" '.cancel=true' || return 1   # first, so a lost connection cannot forget it
  _machine_sync "$1"
}

# _machine_reclaim <id> -> rc 0 only when this job can never run there, so it may run somewhere else.
_machine_reclaim() {
  if [ "$(_machine_get "$1" known)" = offered ]; then
    _machine_update "$1" '.withdraw=true' && _machine_ask "$1" withdraw || return 1
  fi
  case "$(_machine_get "$1" state)" in refused|canceled) return 0 ;; *) return 1 ;; esac
}
