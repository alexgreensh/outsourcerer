# A foreground registration has no job directory. Keep its second receipt
# outside paused/ so a lost index can be rebuilt from the registrations.
_osrc_disk_copy() {
  case "$1" in
    */disk-paused) printf '%s.identity' "$1" ;;
    *) printf '%s/identities/%s' "$(_osrc_disk_dir)" "${1##*/}" ;;
  esac
}

_osrc_disk_index() {
  local f d
  d="$(_osrc_disk_dir)"
  for f in "$OSRC_JOBS"/*/disk-paused "$d"/paused/*; do
    [ -f "$f" ] && printf '%s\n' "$f"
  done
  for f in "$OSRC_JOBS"/*/disk-paused.identity "$d"/identities/*; do
    [ -f "$f" ] || continue
    case "$f" in
      */disk-paused.identity) f="${f%.identity}" ;;
      *) f="$d/paused/${f##*/}" ;;
    esac
    [ -f "$f" ] || printf '%s\n' "$f"
  done
  return 0
}

# Check the complete list, including descendants. A syntactically valid
# prefix of a truncated receipt must not hide a stopped child.
_osrc_disk_intact() {
  local body seal
  [ -s "$1" ] && [ ! -L "$1" ] || return 1
  seal="$(tail -1 "$1" 2>/dev/null)" || return 1
  case "$seal" in
    proof\|*) body="$(sed '$d' "$1" | cksum)" && [ "$seal" = "proof|$body" ] ;;
    *) # Legacy receipts have no check line or process group rows.
       [ "${2:-}" = legacy ] && ! grep -Eq '^(pgid|proof)\|' "$1" ;;
  esac
}

_osrc_disk_choose() {
  local rec="$1" copy mode=""
  copy="$(_osrc_disk_copy "$rec")"
  [ -e "$copy" ] || mode=legacy
  if _osrc_disk_intact "$rec" "$mode"; then
    if _osrc_disk_intact "$copy" && ! cmp -s "$rec" "$copy"; then return 1; fi
    printf '%s' "$rec"
  elif _osrc_disk_intact "$copy"; then printf '%s' "$copy"
  else return 1; fi
}

# The same lock covers publishing both copies, applying STOP, and handing
# the receipt to a resumer. Keep the .resuming claim through the last CONT.
_osrc_disk_pair_locked() (
  local rec="$1" copy lock
  shift
  copy="$(_osrc_disk_copy "$rec")"
  lock="$(_osrc_disk_dir)/pause-guard"
  [ -d "${lock%/*}" ] || _mkdir_private "${lock%/*}" || return 1
  _state_lock_acquire "$lock" || return 1
  trap '_state_lock_release "$lock"' EXIT
  "$@"
)

# _osrc_disk_left <pid> <identity> -> 0 when that process has ended, whether or not its number is in use again.
_osrc_disk_left() {
  local now
  _devin_pid_gone "$1" && return 0
  [ -n "$2" ] || return 1
  now="$(_osrc_disk_ident "$1")" && [ -n "$now" ] && [ "$now" != "$2" ]
}

_osrc_disk_publish() {
  local content="" tag role pid flag ident group groups="" check
  _osrc_disk_rec_taken "$rec" && return 2
  while IFS='|' read -r tag role pid flag ident; do
    if [ "$tag" = proc ]; then
      group=""
      _osrc_disk_same "$pid" "$ident" utc && group="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
      # Busy work starts and ends short commands all the time. One that ended since the list was read
      # leaves the receipt. One that is alive but unreadable stops the pause.
      case "$group" in ''|0*|*[!0-9]*) _osrc_disk_left "$pid" "$ident" && continue; return 1 ;; esac
      groups="${groups}pgid|$pid|$group"$'\n'
      content="$content$tag|$role|$pid|$flag|$ident"$'\n'
    elif [ -n "$tag" ]; then content="$content$tag|$role${pid:+|$pid}${flag:+|$flag}${ident:+|$ident}"$'\n'; fi
  done <<<"$1"
  [ -n "$groups" ] || return 1
  content="$content$groups"
  check="$(printf '%s' "$content" | cksum)" || return 1
  content="${content}proof|$check"$'\n'
  [ "${copy%/*}" = "${rec%/*}" ] || _mkdir_private "${copy%/*}" || return 1
  _osrc_disk_rec_write "$rec" "$content" || return $?
  if ! _osrc_disk_rec_write "$copy" "$content"; then rm -f "$rec"; return 1; fi
  # Flush the independent files before a monitor can leave anything frozen.
  python3 -I -c '
import os, sys
for path in sys.argv[1:]:
    with open(path, "rb+") as stream:
        os.fsync(stream.fileno())
if os.name == "posix":
    for folder in {os.path.dirname(p) for p in sys.argv[1:]}:
        fd = os.open(folder, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
' "$rec" "$copy" || { rm -f "$rec" "$copy"; return 1; }
  [ ! "$rec" -ef "$copy" ] && cmp -s "$rec" "$copy" && _osrc_disk_stop_rec "$rec" "$content"
}

_osrc_disk_reserve_resume() {
  local source claim suffix
  _osrc_disk_rec_taken "$rec" || return 2
  for claim in "${rec%/*}"/.resuming."${rec##*/}".*; do
    [ -f "$claim" ] || continue
    suffix="${claim##*/.resuming.${rec##*/}.}"
    case "$suffix" in ''|.*|*.|*.*.*|*[!0-9.]*) continue ;; *.*) return 1 ;; esac
  done
  source="$(_osrc_disk_choose "$rec")" || return 1
  if [ "$source" = "$copy" ]; then
    [ ! -e "$rec" ] || { [ -f "$rec" ] && [ ! -L "$rec" ]; } || return 1
    # Restore the primary without consuming the last intact copy.
    [ -d "${rec%/*}" ] || _mkdir_private "${rec%/*}" || return 1
    local tmp="${rec%/*}/.restore.$$.$RANDOM"
    # A hard link also works when no space remains for a new file.
    if ! ( umask 077; cat "$copy" > "$tmp" ) || ! cmp -s "$tmp" "$copy"; then
      rm -f "$tmp"
      ln "$copy" "$tmp" || return 1
    fi
    mv -f "$tmp" "$rec" || return 1
  fi
  mv "$rec" "$1"
}

_osrc_disk_stopped() {
  case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in *T*) return 0 ;; *) return 1 ;; esac
}

_osrc_disk_audit_one() {
  local rec="$1" pid="$2" copy f count=0 live mode="" line
  _osrc_disk_stopped "$pid" || return 0
  copy="$(_osrc_disk_copy "$rec")"
  live="$(_osrc_disk_ident "$pid")"
  [ -e "$copy" ] || mode=legacy
  for f in "$rec" "$copy"; do
    if [ -n "$live" ] && _osrc_disk_intact "$f" "$mode"; then
      line="$(awk -F'|' -v p="$pid" '$1=="proc" && $3==p {print $5; exit}' "$f")"
      [ "$line" != "$live" ] || count=$((count+1))
    fi
    mode=""
  done
  if [ "$count" = 2 ] && ! cmp -s "$rec" "$copy"; then count=0; fi
  [ "$count" = 2 ] || printf 'stopped pid=%s copies=%s receipt=%s\n' "$pid" "$count" "$rec"
}

_osrc_disk_audit() {
  local rec pid copy
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    copy="$(_osrc_disk_copy "$rec")"
    while IFS= read -r pid; do
      _osrc_disk_audit_one "$rec" "$pid"
    done < <(cat "$rec" "$copy" 2>/dev/null | awk -F'|' '$1=="proc" && !seen[$3]++ {print $3}')
  done < <(_osrc_disk_index)
  # The job and registration trees are evidence for display only. Even a
  # live, stopped root cannot authorize CONT when both receipts are missing.
  while IFS='|' read -r pid rec; do
    [ -n "$pid" ] || continue
    copy="$(_osrc_disk_copy "$rec")"
    # Frozen with its recorded group leader: the resume covers it.
    if ! { cat "$rec" "$copy" 2>/dev/null || :; } | awk -F'|' -v p="$pid" -v g="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')" \
      '$1=="proc" && ($3==p || ($3==g && $4==1)) {seen=1} END {exit !seen}'; then
      _osrc_disk_audit_one "$rec" "$pid"
    fi
  done < <(ps -axo pid=,ppid=,stat= 2>/dev/null | python3 -I "$_OSRC_FACTORY_DIR/lib/disk_stopped.py" "$OSRC_JOBS" "$(_osrc_disk_dir)")
}
