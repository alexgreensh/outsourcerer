#!/usr/bin/env bash
# lib/machine-host.sh -- the side that runs a job sent from another computer. One JSON request on
# stdin, one JSON line back (or the binary bundle for a finished job). No shell interpolation.
#   {"v":1,"op":"offer|status|withdraw|cancel","id":"...","job":{"repo","base","brief"}}
#   {"v":1,"id":"...","state":"...","reason":"...","branch":"...","head":"..."}   or {"v":1,"error":"..."}
# Record: $OSRC_HOME/machine-host/jobs/<id>.json, created in one step, so an id has one owner forever.
# Map: docs/STATE-MACHINES.md.

_mhost_file() { printf '%s/machine-host/jobs/%s.json' "$OSRC_HOME" "$1"; }
_mhost_error() { jq -cn --arg e "$1" '{v:1,error:$e}'; return 1; }

# _mhost_reply <id> -> what this computer knows. An unreadable record is an error, never "absent":
# "absent" would let the caller think nothing runs here.
_mhost_reply() {
  local f; f="$(_mhost_file "$1")"
  [ -e "$f" ] || { jq -cn --arg id "$1" '{v:1,id:$id,state:"absent"}'; return; }
  _mhost_reconcile "$1" </dev/null >/dev/null 2>&1
  jq -ce 'select(.state | type == "string") | {v:1,id,state,reason,branch,head,result}' "$f" 2>/dev/null || _mhost_error "unreadable record"
}

# _mhost_create <id> <jq filter that sets the state> <job-json> -> rc 0 when this call made the record.
_mhost_create() {
  local f tmp rc; f="$(_mhost_file "$1")"
  ( umask 077; mkdir -p "${f%/*}" ) 2>/dev/null || return 2
  tmp="$(umask 077; mktemp "${f%/*}/.new.XXXXXX")" || return 2
  jq -cn --arg id "$1" --argjson job "$3" --arg why "${4:-}" \
    "{id:\$id,job:\$job,created:(now|floor)} | $2" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 2; }
  ln "$tmp" "$f" 2>/dev/null; rc=$?   # fails when the name exists: two offers cannot both win
  rm -f "$tmp"
  [ "$rc" = 0 ] && return 0
  [ -e "$f" ] && return 1
  return 2
}

# _mhost_move <id> <state it must be in, a|b> <jq args...> -> rc 1 when it is in another state.
_mhost_move() {
  local f from="$2" n=0 rc=1; f="$(_mhost_file "$1")"; shift 2
  [ -f "$f" ] || return 1
  until _osrc_lock "$f.lock"; do n=$((n + 1)); [ "$n" -lt 50 ] || return 2; sleep 0.1; done
  case "|$from|" in *"|$(jq -r '.state // "?"' "$f" 2>/dev/null)|"*) _osrc_jq_set "$f" "$@" && rc=0 || rc=2 ;; esac
  _osrc_unlock "$f.lock"
  return "$rc"
}

_machine_valid_job() {
  jq -e 'def token: type=="string" and test("^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,200}\\z");
    (.repo | type=="string" and test("^((https://|ssh://(git@)?)[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?/|git@[A-Za-z0-9][A-Za-z0-9.-]*:)[A-Za-z0-9._/-]+\\z"))
    and (.base | type=="string" and test("^[0-9a-f]{40}([0-9a-f]{24})?\\z"))
    and (.brief | type=="string" and length>0 and (startswith("-")|not) and (explode|index(0)==null))
    and (if has("route") then (.verb=="run" or .verb=="edit") and
      (.route.provider|token) and (.route.model|token) and (.route.disp|token) and
      ((.account//"default")|type=="string" and test("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\\z")) and
      (.hash | type=="string" and test("^[0-9a-f]{64}\\z")) else true end)' >/dev/null 2>&1
}

# Serialize the fresh reading with creation. A duplicate must see the original
# receipt even if the job itself now takes the last slot.
_mhost_admit() (
  local lock="$OSRC_HOME/machine-host/admission" why
  _osrc_guarded_mutex_acquire "$lock" || return 2
  trap '_osrc_guarded_mutex_release "$lock"' EXIT
  [ ! -e "$(_mhost_file "$1")" ] || return 1
  why="$(_mhost_doctor probe | _osrc_load_py places check '' '' '')" || why="cannot check room"
  if [ -n "$why" ]; then
    _mhost_create "$1" '.state="refused" | .reason=$why' "$2" "$why"
  else
    _mhost_create "$1" '.state="accepted"' "$2"
  fi
)

_mhost_offer() {   # <id> <job-json>
  local rc
  printf '%s' "$2" | _machine_valid_job || { _mhost_error "bad job"; return 1; }
  if jq -e 'has("route")' <<<"$2" >/dev/null; then
    [ "$(jq -j .brief <<<"$2" | _machine_hash)" = "$(jq -r .hash <<<"$2")" ] || { _mhost_error "brief mismatch"; return 1; }
    _mhost_admit "$1" "$2"; rc=$?
  else
    # Old receipts without a pinned route cannot launch a worker.
    _mhost_create "$1" '.state="accepted"' "$2"; rc=$?
  fi
  [ "$rc" != 2 ] || { _mhost_error "cannot save the job"; return 1; }
  # Sent twice is fine; the same id for other work is not. A withdrawn id has no job and stays refused.
  if [ "$rc" = 1 ] && ! jq -e --argjson job "$2" '.job == null or .job == $job' "$(_mhost_file "$1")" >/dev/null 2>&1; then
    _mhost_error "this id already belongs to other work"; return 1
  fi
  _mhost_reply "$1"
}

# Withdrawing an id nobody has seen reserves it, so an offer still in transit is refused when it lands.
_mhost_withdraw() {
  _mhost_create "$1" '.state="refused" | .reason="withdrawn"' null
  [ "$?" != 2 ] || { _mhost_error "cannot save the withdrawal"; return 1; }
  _mhost_reply "$1"
}

_mhost_cancel() {
  local rc
  _mhost_create "$1" '.state="canceled" | .reason="canceled before it arrived"' null; rc=$?
  [ "$rc" != 2 ] || { _mhost_error "cannot save the cancel"; return 1; }
  if [ "$rc" = 1 ]; then
    _mhost_move "$1" accepted '.state="canceled" | .reason="canceled before it started"'; rc=$?
    [ "$rc" != 1 ] || { _mhost_move "$1" running '.state="canceling"'; rc=$?; }
    [ "$rc" != 2 ] || { _mhost_error "busy"; return 1; }
  fi
  _mhost_reply "$1"
}

# The worker in the logged-in session: rc 0 from _mhost_start means the job is this caller's alone.
_mhost_start() { _mhost_move "$1" accepted '.state="running" | .started=(now|floor)'; }
_mhost_expire() { _mhost_move "$1" accepted '.state="failed" | .reason="no logged-in worker claimed the job in 5 minutes"'; }
_mhost_link() { _mhost_move "$1" running --arg bg "$2" 'select(.bg==null) | .bg=$bg'; }
_mhost_end() {   # <id> done|failed|blocked|canceled [branch] [head] [reason]
  local set
  case "$2" in
    done)     set='.state="done"' ;;
    failed)   set='.state="failed"' ;;
    blocked)  set='.state="blocked"' ;;
    canceled) set='.state="canceled"' ;;
    *) return 2 ;;
  esac
  _mhost_move "$1" 'running|canceling' --arg b "${3:-}" --arg h "${4:-}" --arg r "${5:-}" --arg msg "${6:-}" \
    "${7:-.} | $set | .branch=\$b | .head=\$h | .reason=\$r | .result=\$msg"
}

# _mhost_handle < request -> the only entry for another computer.
_mhost_handle() {
  local req id job
  req="$(head -c 65537 | jq -Rsc 'if utf8bytelength<=65536 then fromjson else error("too long") end' 2>/dev/null)" || { _mhost_error "bad request"; return 1; }
  printf '%s' "$req" | jq -e 'type=="object" and .v==1 and (.id|type=="string") and
    (.op|type=="string" and test("^[a-z]+\\z"))' >/dev/null 2>&1 || { _mhost_error "bad request"; return 1; }
  jq -e '.id | test("^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\\z")' <<<"$req" >/dev/null || { _mhost_error "bad id"; return 1; }
  id="$(printf '%s' "$req" | jq -r .id)"
  _osrc_id_ok "$id" || { _mhost_error "bad id"; return 1; }
  job="$(printf '%s' "$req" | jq -cS '.job // null')"
  case "$(printf '%s' "$req" | jq -r '.op // ""')" in
    doctor)   _mhost_doctor "$id" ;;
    bundle)   _mhost_bundle "$id" ;;
    offer)    _mhost_offer "$id" "$job" ;;
    status)   _mhost_reply "$id" ;;
    withdraw) _mhost_withdraw "$id" ;;
    cancel)   _mhost_cancel "$id" ;;
    *)        _mhost_error "unknown request" ;;
  esac
}
