# lib/cloud-claim.sh: one start at a time per cloud lane id. Sourced by outsourcerer.sh; defines functions only.
#
# cloud/<id>.starting holds the starter's pid, its start time, a token and a phase:
#   reserved   the id is taken, nothing was launched. A starter proven gone frees it.
#   launching  the provider may have been called. A starter proven gone leaves the result unknown: the id
#              stays closed and `status` says so until a person has checked the dashboard.
# The file goes away once the lane or its warning note (cloud/<id>.orphan) is on disk.
_cloudrun_claim_file() { printf '%s/%s.starting' "$(_cloudrun_cdir)" "$1"; }
_cloudrun_claim_get() { sed -n "s/^$2: //p" "$1" 2>/dev/null | head -1; } # <file> <key>
_cloudrun_claim_settled() { # <id>: its lane or its warning note exists
  local lane="$(_cloudrun_rdir)/$1.json" note="$(_cloudrun_cdir)/$1.orphan"
  [ -e "$lane" ] || [ -L "$lane" ] || [ -e "$note" ] || [ -L "$note" ]
}
_cloudrun_claim_dead() { # <file> -> rc0 only when the starter is proven gone
  local pid start now
  pid="$(_cloudrun_claim_get "$1" pid)"; start="$(_cloudrun_claim_get "$1" start)"
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 0
  now="$(_pid_start_identity "$pid" 2>/dev/null)" || return 1
  [ -n "$start" ] && [ -n "$now" ] && [ "$start" != "$now" ]
}
_cloudrun_claim_locked() { # <function> [args]
  local f; f="$(_cloudrun_cdir)"; _mkdir_private "$f" 2>/dev/null || { echo "cloud: cannot create $f" >&2; return 1; }
  f="$f/starts"
  ( _state_lock_acquire "$f" || { echo "cloud: another start is being recorded; try again" >&2; exit 1; }
    rc=0; "$@" || rc=$?
    _state_lock_release "$f"; exit "$rc" )
}
_cloudrun_claim_write() { # <id> <token> <phase>
  local f; f="$(_cloudrun_claim_file "$1")"
  ( umask 077; printf 'pid: %s\nstart: %s\ntoken: %s\nphase: %s\n' "$$" "$(_pid_start_identity "$$" 2>/dev/null)" "$2" "$3" > "$f.tmp.$$" ) 2>/dev/null \
    && mv -f "$f.tmp.$$" "$f" || { rm -f "$f.tmp.$$"; echo "cloud: cannot write $f" >&2; return 1; }
}
_cloudrun_claim_take() { # <id> <token>
  local id="$1" f phase
  _cloudrun_claim_settled "$id" && return 0   # the start itself refuses, and says why
  f="$(_cloudrun_claim_file "$id")"
  if [ -e "$f" ] || [ -L "$f" ]; then
    phase="$(_cloudrun_claim_get "$f" phase)"
    if ! _cloudrun_claim_dead "$f" && [ -n "$phase" ]; then
      echo "cloud: lane '$id' is being started by another command (pid $(_cloudrun_claim_get "$f" pid)). Nothing was launched." >&2; return 1
    fi
    [ "$phase" = reserved ] || { _cloudrun_claim_say "$id" >&2; return 1; }
  fi
  _cloudrun_claim_write "$id" "$2" reserved
}
_cloudrun_claim_say() { # <id>
  local f ref; f="$(_cloudrun_claim_file "$1")"
  for ref in claude devin codex ''; do
    [ -z "$ref" ] && break
    ref="$(_cloudrun_extract_ref "$(_cloudrun_cdir)/$1.launch.log" "$ref" 2>/dev/null)" && break
  done
  printf '!! cloud %s: a start was cut off while launching, so an untracked session may exist%s. Check the vehicle dashboard and stop it if it runs; then: rm %s\n' \
    "$1" "${ref:+ (${ref#*:})}" "$(_osrc_q "$f")"
}
_cloudrun_claim_mark() { # <id> <token>: reserved -> launching, only while the reservation is still ours
  [ "$(_cloudrun_claim_get "$(_cloudrun_claim_file "$1")" token)" = "$2" ] && ! _cloudrun_claim_settled "$1" \
    && _cloudrun_claim_write "$1" "$2" launching
}
_cloudrun_claim_launch() { [ -z "${_CLOUDRUN_TOKEN:-}" ] || _cloudrun_claim_locked _cloudrun_claim_mark "$1" "$_CLOUDRUN_TOKEN"; } # <id>
_cloudrun_claim_end() { # <id> <token>: the start is over
  local id="$1" f; f="$(_cloudrun_claim_file "$id")"
  [ "$(_cloudrun_claim_get "$f" token)" = "$2" ] || return 0
  if [ "$(_cloudrun_claim_get "$f" phase)" != reserved ] && ! _cloudrun_claim_settled "$id"; then
    _cloudrun_claim_say "$id" >&2; return 1   # cut off after launching: the file stays as the warning
  fi
  rm -f "$f"
}

# _cloudrun_start_claimed <id> ...: _cloudrun_start while holding the id. It runs in a subshell, because a
# refusal ends the shell it happens in, and the reservation has to be settled after that too.
_cloudrun_start_claimed() {
  local rc=0 _CLOUDRUN_TOKEN="$$.$RANDOM$RANDOM"
  _cloudrun_id_ok "${1:-}" || { _cloudrun_start "$@"; return; }
  _cloudrun_claim_locked _cloudrun_claim_take "$1" "$_CLOUDRUN_TOKEN" || return 1
  ( _cloudrun_start "$@" ) || rc=$?
  _cloudrun_claim_locked _cloudrun_claim_end "$1" "$_CLOUDRUN_TOKEN" || rc=1
  return "$rc"
}
_cloudrun_claims_lost() { # one warning per start that died while launching
  local f id
  for f in "$(_cloudrun_cdir)"/*.starting; do
    [ -f "$f" ] || continue
    id="$(basename "$f" .starting)"
    _cloudrun_claim_settled "$id" && continue
    case "$(_cloudrun_claim_get "$f" phase)" in
      reserved) continue ;;
      launching) _cloudrun_claim_dead "$f" || continue ;;
    esac
    _cloudrun_claim_say "$id"
  done
  return 0
}
