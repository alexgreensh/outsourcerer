# Loop children run in their own group. Bash handles signals promptly during wait.
_loop_reap() {
  [ -e "$1/delegate.json" ] || [ -e "$1/delegate.active" ] || return 0
  python3 -I "$_OSRC_FACTORY_DIR/lib/loop_guard.py" reap "$1"
}

_loop_recover() {
  local rc=1 n=0
  until _osrc_lock "$1/.claim"; do n=$((n + 1)); [ "$n" -lt 50 ] || return 1; sleep 0.1; done
  if [ "$(_loop_state "$1")" != running ] && _loop_reap "$1"; then rc=0; fi
  _osrc_unlock "$1/.claim"
  return "$rc"
}

_loop_tick() {
  local file d failed=0
  for file in "$OSRC_HOME"/loops/*/delegate.json "$OSRC_HOME"/loops/*/delegate.active; do
    [ -f "$file" ] || continue
    d="${file%/*}"
    if [ "$file" = "$d/delegate.active" ] && [ -f "$d/delegate.json" ]; then continue; fi
    _osrc_lock "$d/.claim" || continue
    if [ "$(_loop_state "$d")" = interrupted ]; then
      _loop_reap "$d" || failed=1
    fi
    _osrc_unlock "$d/.claim"
  done
  return "$failed"
}

_loop_signal() {
  _cancelled=$1
  : > "$ldir/cancel-$_job"
}

_loop_child() {
  local kind="$1" secs="$2" out="$3" _job="$lid-a$attempt-$1" guard rc=0 _cancelled=0
  local old_int old_term old_hup
  shift 3
  if [ "$kind" = check ]; then
    local KEYCARD_CMD=()
    _keycard_vector check || die "keycard: cannot launch loop check"
    set -- "${KEYCARD_CMD[@]}" "$@"
  fi
  old_int="$(trap -p INT)"; old_term="$(trap -p TERM)"; old_hup="$(trap -p HUP)"
  rm -f "$ldir/exit-$_job" "$ldir/cancel-$_job" "$ldir/timeout-$_job" || die "loop: cannot prepare $_job"
  trap '_loop_signal 130' INT
  trap '_loop_signal 143' TERM
  trap '_loop_signal 129' HUP
  python3 -I "$_OSRC_FACTORY_DIR/lib/loop_guard.py" run "$ldir" "$kind" "$_loop_owner" "$secs" "$@" > "$out" 2>&1 &
  guard=$!
  wait "$guard" 2>/dev/null || rc=$?
  if [ "$_cancelled" != 0 ]; then
    trap '' INT TERM HUP
    wait "$guard" 2>/dev/null || :
    _loop_reap "$ldir" || :
    exit "$_cancelled"
  fi
  trap - INT TERM HUP
  eval "$old_int"; eval "$old_term"; eval "$old_hup"
  _loop_reap "$ldir" || die "loop: cannot confirm $_job stopped"
  if [ -f "$ldir/timeout-$_job" ]; then
    printf '\n[outsourcerer] acceptance check TIMED OUT after %ss.\n' "$secs" >> "$out"
    return 124
  fi
  [ -s "$ldir/exit-$_job" ] || die "loop: guard failed for $_job (exit $rc), see $out"
  return "$(cat "$ldir/exit-$_job")"
}

_loop_delegate() {
  local rc=0
  rm -f "$ldir/attempt-$attempt.rc" || die "loop: cannot clear old exit code"
  if [ "${OSRC_PLATFORM:-}" = windows ]; then set -- bash "$SCRIPT_PATH" "$@"; else set -- "$SCRIPT_PATH" "$@"; fi
  OSRC_LOOP_RUN_ID="$lid-a$attempt" OSRC_NO_AUTODETACH=1 \
    _loop_child delegate 0 "$ldir/attempt-$attempt.out" "$@" || rc=$?
  [ "$rc" = 0 ] || printf '%s\n' "$rc" > "$ldir/attempt-$attempt.rc" || die "loop: cannot save exit code"
}
