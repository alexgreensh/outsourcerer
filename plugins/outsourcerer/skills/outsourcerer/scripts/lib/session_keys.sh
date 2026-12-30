# shellcheck shell=bash
# lib/session_keys.sh: the lifecycle and model-switch keys typed into a delegate pane (`session control
# exit`, `session model`, the model restores). Every one of them reads the screen first with the
# shared check in lib/composer_menu.sh: an open approval menu gets no keys, and never an Enter.

# The /model picker is open: its own legend is in the last rows of the screen.
_cc_picker_open() { # <capture>
  printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -n 4 | grep -q 'use this session only'
}

# Devin's model picker is a prompt too, so the shared check cannot be used while it is open. This one
# is rc 0 only for a prompt about a command or a file (or a pane that cannot be read): no Enter.
_osrc_dv_command_prompt() { # <pane>
  local cap
  cap="$(_osrc_screen_capture "$1")" || { OSRC_KEYS_EVIDENCE="pane unreadable"; return 0; }
  _osrc_screen_analyze_text devin <<<"$cap"
  OSRC_KEYS_EVIDENCE="$OSRC_SCR_STATE: $OSRC_SCR_EVIDENCE"
  [ "$OSRC_SCR_STATE" = approval ] || return 1
  [ "$OSRC_SCR_KIND" != other ] || [ -n "$OSRC_SCR_SCOPE" ] || _osrc_scr_any "*requires your approval*" 0 || _osrc_scr_any "*Approval required*" 0
}

# exit: ask the delegate to quit gracefully. Provider-aware quit keystroke (cc/claude: /exit + Enter;
# devin/codex/others: Ctrl-D). Verified by polling until the pane returns to a shell prompt (the TUI
# is gone). Does NOT kill the tmux session and does NOT discard work (the worktree is untouched).
_session_control_exit() { # <pane> <provider>
  local pane="$1" prov="$2" i cap bottom trim key lock_target="$1"
  [ "${3:-}" != fleet ] || lock_target="$_mid"
  _endpoint_mutation_lock "$lock_target" || return 1
  key="$(printf '%s' "$lock_target" | cksum | awk '{print $1}')"
  # An open approval menu would take these keys (Enter picks its highlighted row): type nothing.
  if ! _osrc_keys_ok "$pane" "$prov"; then
    _osrc_keys_refused "session control exit" "$pane"; _endpoint_mutation_unlock "$key"; return 1
  fi
  case "$prov" in
    cc|claude)
      if [ "${3:-}" = fleet ]; then
        _main_solo && _main_ready stop || { _endpoint_mutation_unlock "$key"; return 1; }
      else
        _tmux_reset_input "$pane"
      fi
      tmux send-keys -t "$pane" -l -- "/exit" 2>/dev/null || { _endpoint_mutation_unlock "$key"; return 1; }
      if [ "${3:-}" = fleet ]; then
        _main_composed /exit || { _endpoint_mutation_unlock "$key"; return 1; }
      elif ! _osrc_keys_enter_ok "$pane" "$prov"; then   # a menu opened while typing
        _osrc_keys_refused "session control exit" "$pane"; _endpoint_mutation_unlock "$key"; return 1
      fi
      tmux send-keys -t "$pane" Enter 2>/dev/null || { _endpoint_mutation_unlock "$key"; return 1; }
      ;;
    *)
      tmux send-keys -t "$pane" C-d 2>/dev/null || { _endpoint_mutation_unlock "$key"; return 1; }
      ;;
  esac
  _endpoint_mutation_unlock "$key"
  i=0
  while [ "$i" -lt "${OSRC_CONTROL_VERIFY_POLLS:-30}" ]; do
    if [ "${3:-}" = fleet ]; then
      tmux has-session -t "=$_mid" 2>/dev/null || return 0
      [ "$(tmux display-message -p -t "$pane" '#{pane_dead}')" != 1 ] || return 0
      sleep 0.1; i=$((i+1)); continue
    fi
    cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)" || break
    bottom="$(printf '%s\n' "$cap" | grep -v '^[[:space:]]*$' | tail -1)"
    trim="$(printf '%s' "$bottom" | sed -E 's/[[:space:]]+$//')"
    case "$trim" in
      *[$%#])
        SESSION_NAME="$pane" _session_registry_end control-exit || {
          printf 'receipt: exit sent, but the terminal registry event could not be persisted.\n' >&2
          return 1
        }
        printf 'receipt: exit sent; the delegate returned to a shell. Pane state: %s\n' "$(printf '%s\n' "$cap" | _pane_state_classify 2>/dev/null)"
        return 0
        ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)" || { _pane_state_json unknown "capture failed"; return 1; }
  printf 'receipt: exit sent but the delegate did NOT return to a shell. Pane state: %s\n' "$(printf '%s\n' "$cap" | _pane_state_classify 2>/dev/null)" >&2
  return 1
}

_managed_session_model() { # <session-id> [model-name/filter]
  local session_id="$1" filter="${2:-}" pane="$1" key prov rc=0 mark=""   # mark: verify reads only what the switch drew
  _managed_endpoint_live "$session_id" "$pane" || return 1
  # Switching is TUI-specific, so branch on the harness this session was launched with, not a guess.
  prov="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" 2>/dev/null | jq -r --arg id "$session_id" 'select(.event=="start" and .session_id==$id) | .provider // empty' | tail -1)"
  [ -n "$prov" ] || prov="${PROVIDER:-devin}"
  _endpoint_mutation_lock "$pane" || return 1
  key="$(printf '%s' "$pane" | cksum | awk '{print $1}')"
  _managed_endpoint_live "$session_id" "$pane" || { _endpoint_mutation_unlock "$key"; return 1; }
  # An open approval menu would take these keys (Escape rejects, Enter approves): type nothing.
  if ! _osrc_keys_ok "$pane" "$prov"; then
    _osrc_keys_refused "session model" "$pane"; _endpoint_mutation_unlock "$key"; return 1
  fi
  case "$prov" in
    devin|dv)
      [ -z "$filter" ] || mark="$(_osrc_pane_mark "$pane")"; tmux send-keys -t "$pane" Escape || { _endpoint_mutation_unlock "$key"; return 1; }; sleep 1
      if ! _osrc_keys_ok "$pane" "$prov"; then
        _osrc_keys_refused "session model" "$pane"; _endpoint_mutation_unlock "$key"; return 1
      fi
      tmux send-keys -t "$pane" M-m || { _endpoint_mutation_unlock "$key"; return 1; }
      sleep 1
      if [ -n "$filter" ]; then
        filter="$(printf '%s' "$filter" | tr -cd '[:alnum:][:space:]._:/-')"
        tmux send-keys -t "$pane" -l -- "$filter" || { _endpoint_mutation_unlock "$key"; return 1; }
        sleep 1
      fi
      if _osrc_dv_command_prompt "$pane"; then
        _osrc_keys_refused "session model" "$pane"; _endpoint_mutation_unlock "$key"; return 1
      fi
      tmux send-keys -t "$pane" Enter || { _endpoint_mutation_unlock "$key"; return 1; }
      [ -z "$filter" ] || _osrc_dv_model_verify "$pane" "$filter" "$mark" || rc=1   # fuzzy pick: confirm the gated id (lib/spend-paths.sh)
      ;;
    cc|claude)
      # Claude-native uses the /model picker; a target model name is required (there is no blind switch).
      # ONE clean attempt: Claude Code's /model picker only opens between turns (a mid-turn /model does
      # not open it), so this reliably flips an IDLE session — which is the drift-correction case, since
      # an orchestrator notices drift by reading the session's output, i.e. once it is idle. On a busy
      # session the attempt declines cleanly (no picker -> _session_model_restore_cc dismisses menus,
      # footer unchanged); the caller retries when the turn is done. We do NOT loop-and-re-type /model,
      # which risks queuing stray input into a busy composer.
      [ -n "$filter" ] || { _endpoint_mutation_unlock "$key"; echo "a claude-native session needs a model name to switch to (e.g. session model fable)" >&2; return 1; }
      _tmux_reset_input "$pane"
      _session_model_restore_cc "$pane" "$filter" || rc=1
      ;;
    *) _endpoint_mutation_unlock "$key"; return 1 ;;
  esac
  _endpoint_mutation_unlock "$key"
  return "$rc"
}

_session_model_restore_devin() { # <pane> <model>
  _osrc_keys_ok "$1" devin || { _osrc_keys_refused "model restore" "$1"; return 1; }
  tmux send-keys -t "$1" M-m || return 1
  tmux send-keys -t "$1" -l -- "$2" || return 1
  if _osrc_dv_command_prompt "$1"; then _osrc_keys_refused "model restore" "$1"; return 1; fi
  tmux send-keys -t "$1" Enter
}

# Flip a live Claude Code session back to <requested> via its /model picker. Never touches the GLOBAL
# default: it navigates to the target row and presses 's' (this-session-only). Returns 0 ONLY when the
# footer confirms the switch afterward -- a verified restore, not a blind keystroke.
_session_model_restore_cc() { # <tmux-pane> <requested-model>
  local pane="$1" requested="$2" fam cap ln n label rownum="" cursornum="" delta i
  fam="$(_cc_model_family "$requested")" || return 1
  tmux send-keys -t "$pane" -l -- "/model" || { _cc_dismiss_menus "$pane"; return 1; }
  # Read the screen before Enter. With the picker already open Enter would set the global default, so
  # it is skipped; any other open prompt took the keys, and Enter would answer it.
  cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)" || { _cc_dismiss_menus "$pane"; return 1; }
  if ! _cc_picker_open "$cap"; then
    _osrc_keys_enter_ok "$pane" cc || { _osrc_keys_refused "session model" "$pane"; return 1; }
    tmux send-keys -t "$pane" Enter || { _cc_dismiss_menus "$pane"; return 1; }
    sleep "${OSRC_CC_PICKER_WAIT:-2}"
    cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)" || { _cc_dismiss_menus "$pane"; return 1; }
    # A permission prompt instead of the picker: leave it alone (dismissing would answer it too).
    if ! _cc_picker_open "$cap"; then
      _osrc_screen_analyze_text cc <<<"$cap"
      case "$OSRC_SCR_KIND" in shell|write|read|trust) OSRC_KEYS_EVIDENCE="$OSRC_SCR_STATE: $OSRC_SCR_EVIDENCE"; _osrc_keys_refused "session model" "$pane"; return 1 ;; esac
    fi
  fi
  # Prove the picker is actually open before navigating (its legend is unique), else abort clean.
  printf '%s\n' "$cap" | grep -qE 'use this session only|Select model' || { _cc_dismiss_menus "$pane"; return 1; }
  # Match the target on the LABEL word right after "N." (so family=opus picks the "Opus" row, not the
  # "Default (recommended) Opus 5" row), and read which row the pointer sits on.
  while IFS= read -r ln; do
    n="$(printf '%s' "$ln" | sed -nE 's/^[^0-9]*([0-9]+)\.[[:space:]].*/\1/p')"
    [ -n "$n" ] || continue
    label="$(printf '%s' "$ln" | sed -nE 's/^[^0-9]*[0-9]+\.[[:space:]]+([A-Za-z]+).*/\1/p' | tr '[:upper:]' '[:lower:]')"
    [ "$label" = "$fam" ] && rownum="$n"
    case "$ln" in *❯*) cursornum="$n" ;; esac
  done <<EOF
$cap
EOF
  [ -n "$rownum" ] && [ -n "$cursornum" ] || { _cc_dismiss_menus "$pane"; return 1; }
  delta=$((cursornum - rownum))
  # Guard each navigation keystroke: a partial move would land the selector on the wrong row, and the
  # next 's' would switch to the WRONG model. On any failed send, dismiss and decline before selecting.
  if [ "$delta" -gt 0 ]; then i=0; while [ "$i" -lt "$delta" ]; do tmux send-keys -t "$pane" Up || { _cc_dismiss_menus "$pane"; return 1; }; i=$((i+1)); done
  elif [ "$delta" -lt 0 ]; then i=0; while [ "$i" -lt "$((0 - delta))" ]; do tmux send-keys -t "$pane" Down || { _cc_dismiss_menus "$pane"; return 1; }; i=$((i+1)); done; fi
  sleep "${OSRC_CC_PICKER_NAV_WAIT:-1}"
  tmux send-keys -t "$pane" -l -- "s" || { _cc_dismiss_menus "$pane"; return 1; }
  sleep "${OSRC_CC_PICKER_WAIT:-2}"
  # A session that already holds conversation history triggers a SECOND confirmation ("Switch model? …
  # This conversation is cached … ❯ 1. Yes, switch / 2. No") because switching forces a history re-read.
  # A drifted, working session always has history, so this path is the common one — confirm it (cursor
  # defaults to "Yes"). A fresh session skips the dialog and this is a no-op.
  cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)"
  # Enter only when the highlighted row itself is that "Yes, switch" answer.
  if printf '%s\n' "$cap" | LC_ALL=C grep -qE '❯[[:space:]]*([0-9]+\.[[:space:]]*)?Yes, switch'; then
    tmux send-keys -t "$pane" Enter || { _cc_dismiss_menus "$pane"; return 1; }
  fi
  # Poll the footer rather than reading it once: the confirmation + history re-read settles with a
  # variable delay, so a single fixed-delay read can miss a switch that DID happen (a false negative).
  local tries=0
  while [ "$tries" -lt "${OSRC_CC_VERIFY_TRIES:-8}" ]; do
    [ "$(_session_model_observe_cc_builtin "$pane")" = "$fam" ] && return 0
    sleep 1; tries=$((tries + 1))
  done
  # Never leave the session stuck in a picker/confirmation because our keystrokes were ignored or the
  # wording changed: close any lingering menu before reporting failure, so a failed auto-restore cannot
  # convert the interactive session into a blocking UI state.
  _cc_dismiss_menus "$pane"
  return 1
}

# Leave the session clean after a failed/aborted restore: Escape any open picker/confirmation (bounded),
# THEN clear the composer line (C-u) so a typed-but-unsubmitted "/model" can't linger or be sent later.
# Safe when nothing is open (Escape on an empty composer is a no-op; C-u only edits the input line and
# never interrupts a turn — restore runs against an idle session).
_cc_dismiss_menus() { # <tmux-pane>
  local pane="$1" i cap
  for i in 1 2 3; do
    cap="$(tmux capture-pane -t "$pane" -p 2>/dev/null)" || break
    printf '%s\n' "$cap" | grep -qE 'use this session only|Select model|Switch model\?|Yes, switch to|No, go back' || break
    tmux send-keys -t "$pane" Escape 2>/dev/null || break
    sleep 1
  done
  tmux send-keys -t "$pane" C-u 2>/dev/null || true   # wipe any leftover composer text (e.g. a queued /model)
}
