# shellcheck shell=bash
# lib/composer_menu.sh: never type into an open approval menu, and never leave one blocked (D21).
#
# Claude Code (2.1.345, captured live) lets text be typed while a permission menu is open. The text
# lands in a composer drawn UNDER the menu, the menu footer turns into "Send or clear your message
# to answer", and from then on every answer key ("1") is appended to that text instead of picking a
# row. Enter sends the text AND picks the highlighted row (approves). A lane sat frozen ~3h that way.
#
#   osrc_sendq_put <sid> <message>   queue a message that could not be typed because a menu was open
#   osrc_sendq_count <sid>           how many are queued
#   osrc_sendq_flush <sid>           deliver queued messages in order once no menu is open (rc 0 = queue empty)
#   _osrc_composer_unblock_locked <pane> [eng] [queue 1|0]
#                                    menu open + text in the composer: keep the text (queue), C-u until
#                                    the composer is empty and the menu is back; rc 1 when it would not clear
#   _osrc_keys_ok <pane> [eng]       the check to run before typing keys: rc 0 = no prompt is open
#   _osrc_keys_enter_ok <pane> [eng] the same check between typed text and its Enter; clears the text
#                                    when a menu opened over it
#   _osrc_menu_detect_for_answer <pane>  `session answer` with no selector: unblock first, then list
#
# Every caller that answers a menu (session answer, the approver) unblocks first, under the endpoint
# lock, and verifies the menu closed afterwards; a menu that stays open is rc != 0, never success.

_osrc_sendq_dir() {
  if [ "${2:-}" = fleet ]; then printf '%s/sendq/.fleet/%s' "$OSRC_HOME" "$1"
  else printf '%s/sendq/%s' "$OSRC_HOME" "$1"; fi
}

osrc_sendq_put() { # <sid> <message>  -> OSRC_SENDQ_LAST = the exact file it queued
  local sid="$1" d f t
  OSRC_SENDQ_LAST=""
  case "$sid" in ""|.*|*/*) return 1 ;; esac
  d="$(_osrc_sendq_dir "$sid" "${3:-}")"; mkdir -p "$d" 2>/dev/null || return 1
  # Private temp, then a no-clobber link to <epoch>-<6-digit seq>-<pid><rand>.msg: plain glob order
  # is queue order, and two puts in one second can never share a name or a temp file.
  t="$(umask 077; mktemp "$d/.put.XXXXXX")" || return 1
  printf '%s' "$2" > "$t" || { rm -f "$t"; return 1; }
  while :; do
    f="$d/$(date +%s)-$(printf '%06d' "$(( $(osrc_sendq_count "$sid" "${3:-}") + 1 ))")-$$${RANDOM}.msg"
    ln "$t" "$f" 2>/dev/null && break
    # Only a name collision can be fixed by choosing another name.
    [ -e "$f" ] || { rm -f "$t"; return 1; }
  done
  rm -f "$t"; OSRC_SENDQ_LAST="$f"
}

osrc_sendq_count() { # <sid>
  local d n=0 f; d="$(_osrc_sendq_dir "$1" "${2:-}")"
  for f in "$d"/*.msg; do [ -f "$f" ] && n=$((n + 1)); done
  printf '%s' "$n"
}

# Oldest first; stops at the first message that does not land (it stays queued, order kept).
# Each message is claimed (renamed to .sending.<pid>) before it is typed, so supervise and
# `session send` flushing at once never type it twice; a dead flusher's claim is handed back.
osrc_sendq_flush() { # <sid>
  local sid="$1" d f c msg rc owner
  d="$(_osrc_sendq_dir "$sid")"; [ -d "$d" ] || return 0
  type _managed_session_send >/dev/null 2>&1 || return 1
  for c in "$d"/*.msg.sending.*; do
    [ -f "$c" ] || continue
    owner="${c##*.sending.}"
    case "$owner" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$owner" 2>/dev/null || mv -f "$c" "${c%.sending.*}" 2>/dev/null
  done
  for f in "$d"/*.msg; do
    [ -f "$f" ] || continue
    c="$f.sending.$$"
    mv "$f" "$c" 2>/dev/null || continue   # another flusher claimed it
    msg="$(cat "$c")"
    OSRC_SEND_REQUEUE=0 _managed_session_send "$sid" "$msg"; rc=$?
    case "$rc" in
      0) rm -f "$c"; printf '[outsourcerer] %s: delivered a message queued while a menu was open\n' "$sid" >&2 ;;
      2) rm -f "$c"; printf '[outsourcerer] %s: submitted a message queued while a menu was open (delivery not verified: %s)\n' "$sid" "${OSRC_SEND_EVIDENCE:-no reaction seen yet}" >&2 ;;
      *) mv -f "$c" "$f" 2>/dev/null
         printf '[outsourcerer] %s: %s queued message(s) still waiting (%s)\n' "$sid" "$(osrc_sendq_count "$sid")" "${OSRC_SEND_EVIDENCE:-not delivered}" >&2; return 1 ;;
    esac
  done
  rmdir "$d" 2>/dev/null
  return 0
}

# rc 0 = keys may be typed; 1 = an approval menu or picker is open and would take them; 2 = the pane
# cannot be read. A question asked in prose leaves the composer usable, so it is no prompt.
# OSRC_KEYS_EVIDENCE says why; the OSRC_SCR_* globals hold the screen that was judged.
_osrc_keys_ok() { # <pane> [engine]
  local cap eng="${2:-}"
  OSRC_KEYS_EVIDENCE=""
  [ -n "$eng" ] || eng="$(_osrc_screen_engine_of "$1" 2>/dev/null)"
  cap="$(_osrc_screen_capture "$1")" || { OSRC_KEYS_EVIDENCE="pane unreadable"; return 2; }
  _osrc_screen_analyze_text "$eng" <<<"$cap"
  _osrc_scr_prompt_open || return 0
  OSRC_KEYS_EVIDENCE="$OSRC_SCR_STATE: $OSRC_SCR_EVIDENCE"
  return 1
}

# The last analysed screen shows a prompt that would take typed keys.
_osrc_scr_prompt_open() {
  case "$OSRC_SCR_STATE" in
    approval|menu-unsent) return 0 ;;
    question) [ "${OSRC_SCR_COMPOSER_FOUND:-0}" != 1 ] ;;
    *) return 1 ;;
  esac
}

# Text was typed and Enter is next. Not ok = do not press it. Text left under a menu is wiped, so the
# menu can be answered. Caller holds the endpoint mutation lock.
_osrc_keys_enter_ok() { # <pane> [engine]
  local rc why
  _osrc_keys_ok "$@"; rc=$?
  [ "$rc" != 0 ] || return 0
  if [ "$rc" = 1 ] && [ "$OSRC_SCR_STATE" = menu-unsent ]; then
    why="$OSRC_KEYS_EVIDENCE"
    _osrc_composer_unblock_locked "$1" "${2:-}" 0 || why="$why; $OSRC_UNBLOCK_EVIDENCE"
    OSRC_KEYS_EVIDENCE="$why"
  fi
  return "$rc"
}

_osrc_keys_refused() { # <what> <pane>
  printf 'outsourcerer: %s stopped: the open prompt was not answered (%s). Answer an open prompt first: OUTSOURCERER_TMUX=%s %s session answer\n' "$1" "${OSRC_KEYS_EVIDENCE:-a prompt is open}" "$2" "$0" >&2
}

# Text that is only answer keys someone kept pressing ("1", "111", "y") is not a message to keep.
_osrc_composer_keys_only() { case "$1" in *[!0-9yYnN\ ]*) return 1 ;; esac; return 0; }

# Caller holds the endpoint mutation lock. rc 0 = no blocked menu (or now unblocked), rc 1 = still
# blocked; OSRC_UNBLOCK_EVIDENCE says what happened, OSRC_UNBLOCK_QUEUED=1 when text was kept.
_osrc_composer_unblock_locked() { # <pane> [engine] [queue 1|0]
  local pane="$1" eng="${2:-}" q="${3:-1}" cap text f="" tries=0
  OSRC_UNBLOCK_EVIDENCE=""; OSRC_UNBLOCK_QUEUED=0
  [ -n "$eng" ] || eng="$(_osrc_screen_engine_of "$pane" 2>/dev/null)"
  cap="$(_osrc_screen_capture "$pane")" || { OSRC_UNBLOCK_EVIDENCE="pane unreadable"; return 1; }
  _osrc_screen_analyze_text "$eng" <<<"$cap"
  [ "$OSRC_SCR_STATE" = menu-unsent ] || return 0
  text="$OSRC_SCR_COMPOSER"
  if [ "$q" = 1 ] && [ -n "$text" ] && ! _osrc_composer_keys_only "$text"; then
    osrc_sendq_put "${pane%%:*}" "$text" && { OSRC_UNBLOCK_QUEUED=1; f="$OSRC_SENDQ_LAST"; }
  fi
  # C-u kills one composer line; wrapped text needs one per row (live: a 2-row draft kept its first row).
  while [ "$tries" -lt "${OSRC_COMPOSER_CLEAR_TRIES:-8}" ]; do
    tmux send-keys -t "$pane" C-u 2>/dev/null || break
    tries=$((tries + 1))
    sleep "${OSRC_COMPOSER_CLEAR_SLEEP:-0.2}"
    cap="$(_osrc_screen_capture "$pane")" || break
    _osrc_screen_analyze_text "$eng" <<<"$cap"
    if [ "$OSRC_SCR_STATE" != menu-unsent ]; then
      OSRC_UNBLOCK_EVIDENCE="cleared unsent composer text over the menu ($tries x C-u)$([ "$OSRC_UNBLOCK_QUEUED" = 1 ] && printf '; the text is queued and will be sent after the menu closes')"
      return 0
    fi
  done
  # Still blocked: the queued copy would be a duplicate of what still sits in the composer.
  [ -n "$f" ] && rm -f "$f"; OSRC_UNBLOCK_QUEUED=0
  OSRC_UNBLOCK_EVIDENCE="the composer under the menu would not clear after $tries x C-u: $OSRC_SCR_EVIDENCE"
  return 1
}

_osrc_menu_detect_for_answer() { # <pane>: `session answer` with no selector
  local pane="$1" key
  if _endpoint_mutation_lock "$pane"; then
    key="$(printf '%s' "$pane" | cksum | awk '{print $1}')"
    if _osrc_composer_unblock_locked "$pane"; then
      [ -z "$OSRC_UNBLOCK_EVIDENCE" ] || printf '[outsourcerer] %s\n' "$OSRC_UNBLOCK_EVIDENCE" >&2
    else
      printf '[outsourcerer] %s\n' "$OSRC_UNBLOCK_EVIDENCE" >&2
    fi
    _endpoint_mutation_unlock "$key"
  fi
  _managed_menu_detect "$pane"
}
