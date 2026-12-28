# shellcheck shell=bash
# Condition waits share supervise's target lock, owner registry and delivery ledger.
_waitfor_python() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/waitfor.py" "$OSRC_HOME" "$@"
}

_waitfor_live_state() {
  if [ -f "$OSRC_HOME/waitfor/$1.sent" ]; then printf done; else printf live; fi
}

_waitfor_owner() {
  local file pid
  _osrc_lane_self && [ "$_OL_SELF_KIND" = orchestrator ] || return 1
  if _osrc_proof_in_lane; then return 1; fi
  # A sandbox can deny the ancestry lookup in _osrc_lane_self. An inherited
  # session id alone is insufficient when a running job could be our parent.
  if ! ps -o ppid= -p "$$" >/dev/null 2>&1; then
    for file in "$OSRC_JOBS"/*/pid "$OSRC_JOBS"/*/supervisor_pid; do
      [ -f "$file" ] || continue
      pid=""; read -r pid _ < "$file"
      case "$pid" in ''|0|*[!0-9]*) continue ;; esac
      if [ "$pid" = "$PPID" ] || kill -0 "$pid" 2>/dev/null; then return 1; fi
    done
  fi
  return 0
}

cmd_waitfor() {
  local key="${1:-}" action=create id rc=0 row _OL_SELF _OL_SELF_KIND
  case "$key" in
    -h|--help)
      cat <<'EOF'
waitfor KEY [--wake-on exit_0|exit_nonzero|output_changed] [--timeout 1..30] [--max-checks 1..1000] -- CMD
  CMD is test -e|-f|-d|-s|-r PATH, cat FILE, wc -c FILE, grep -Fq TEXT FILE, true or false.
waitfor KEY [--timeout S] [--max-checks N] --github-check OWNER/REPO CHECK_ID
waitfor KEY [--timeout S] [--max-checks N] --github-pr OWNER/REPO PR_NUMBER
waitfor --status TARGET | waitfor --cancel KEY
Register from an existing orchestrator session, then arm supervise. The first sample counts.
Defaults are exit_0 (GitHub uses output_changed), 15 seconds, 60 checks. Never paste lane text as a command.
EOF
      return 0 ;;
    --status) [ "$#" = 2 ] || die "waitfor --status TARGET"; _waitfor_python status "$2"; return ;;
    --cancel) [ "$#" = 2 ] || die "waitfor --cancel KEY"; action=cancel; shift; key="$1" ;;
  esac
  case "$key" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_-]*) die "waitfor needs a simple key (see --help)" ;; esac
  [ "${#key}" -le 48 ] || die "waitfor key exceeds 48 characters"
  shift
  _waitfor_owner || die "waitfor requires a verifiable registered orchestrator outside a lane"
  id="watch.waitfor.$_OL_SELF.$key"
  _sv_target_lock "$id" || die "waitfor $key is busy, retry after this check"
  if row="$(_waitfor_python "$action" "$id" "$@")"; then
    if [ "$action" = cancel ]; then
      rm -f -- "$OSRC_HOME/waitfor/$id.sent"
      printf 'canceled %s\n' "$id"
    else
      _sv_observe_waitfor "$id" waitfor "$_OL_SELF" "$row" || rc=$?
      printf '%s %s\n' "$id" "${row%% *} ${row#* * }"
    fi
  else rc=$?; fi
  _sv_target_unlock "$id"
  return "$rc"
}

_sv_observe_waitfor() { # id, source, owner, optional creation sample
  local id="$1" src="$2" owner="$3" row="${4:-}" state event detail kind next sent old=""
  SV_OUT=1
  case "$id" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  sent="$OSRC_HOME/waitfor/$id.sent"
  local sid="${id#watch.waitfor.}"
  sid="${sid%.*}"
  case "$sid" in ''|.|..) return 1 ;; esac
  if [ -z "$owner" ] || [ ! -f "$OSRC_HOME/owners/$owner/$id" ]; then owner="$sid"; fi
  if [ -z "$row" ]; then
    if [ ! -f "$OSRC_HOME/owners/$owner/$id" ]; then SV_OUT=0; return 0; fi
    if ! row="$(_waitfor_python tick "$id")"; then
      row="gave-up unreadable saved check unavailable"
    fi
  fi
  read -r state event detail <<< "$row"
  case "$state" in
    waiting) return 0 ;;
    canceled) SV_OUT=0; SV_DROP=1; return 0 ;;
    fired) kind=condition ;;
    gave-up) kind=gave-up ;;
    *) return 1 ;;
  esac
  [ ! -f "$sent" ] || IFS= read -r old < "$sent"
  if [ "$old" != "$event" ]; then
    next="$(printf '%q' "$SCRIPT_PATH") waitfor --status $id"
    # A crash between append and receipt can replay this row. Its ledger id stays fixed.
    _sv_append "$kind" "$id" "$detail" "$next" "$src" "$owner" "waitfor/$id/$event" || return 1
    ( set -C; printf '%s\n' "$event" > "$sent.$$" ) && mv -f -- "$sent.$$" "$sent" || return 1
  fi
  SV_OUT=0; SV_DROP=1
  return 0
}
