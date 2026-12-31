# Claude interactive launch shared by session start and winpty.
#
# Lean by default (lane osrc-l5): a local lane loads ONLY the MCP servers the brief or task
# declares (--with mcp=a,b, or OSRC_LEAN_MCP_CONFIG=<file>), else none. Each full MCP set cost about
# 17 helper processes and 0.85 GB per lane. OSRC_SESSION_MCP=full opts back in to the user's whole
# set. The engine's own flags do the work: --strict-mcp-config --mcp-config <json|file>.
_session_launch_cc() {
  have claude || die "claude not on PATH (needed for a claude session)"
  [ "$MODEL_EXPLICIT" = "1" ] && _session_assert_model_pinnable cc claude --help
  SESSION_LAUNCH=("env" "-u" "CLAUDECODE" "-u" "CLAUDE_CODE_ENTRYPOINT" "-u" "CLAUDE_CODE_SESSION_ID" "-u" "CLAUDE_CODE_CHILD_SESSION" "-u" "CLAUDE_CODE_EXECPATH")
  if [ -n "${OSRC_ACCOUNT_DIR:-${CLAUDE_CONFIG_DIR:-}}" ]; then
    SESSION_LAUNCH+=("CLAUDE_CONFIG_DIR=${OSRC_ACCOUNT_DIR:-$CLAUDE_CONFIG_DIR}")
  else
    SESSION_LAUNCH+=("-u" "CLAUDE_CONFIG_DIR")
  fi
  [ -n "$EFFORT" ] && SESSION_LAUNCH+=("MAX_THINKING_TOKENS=$(_effort_thinking_tokens "$EFFORT")")
  SESSION_LAUNCH+=("claude")
  if [ -n "${_main_launch_name:-}" ]; then
    SESSION_LAUNCH+=(-n "$_main_launch_name" --permission-mode default)
  fi
  [ "$MODEL_EXPLICIT" = "1" ] && SESSION_LAUNCH+=("--model" "$MODEL")
  local _ccflag; _ccflag="$(_cc_effort_flag "${EFFORT:-}")"
  if [ -n "$_ccflag" ] && _session_cc_effort_supported; then SESSION_LAUNCH+=("--effort" "$_ccflag"); fi
  _session_cc_mcp_flags
}

# Registry compaction keeps the latest event, including effort changes.
_session_account_record() {
  if [ "$event" = start ]; then
    local dir="${OSRC_ACCOUNT_DIR:-${CLAUDE_CONFIG_DIR:-}}"
    case "$dir" in ""|/*|[a-zA-Z]:[\\/]*) ;; *) dir="$PWD/$dir" ;; esac
    record="$(jq -c --arg name "${OSRC_ACCOUNT:-default}" \
      --arg dir "$dir" \
      '.cc_account={name:$name,dir:$dir}' <<<"$record")" || return 1
  else
    record="$(jq -c --argjson prior "$previous" \
      '.cc_account=$prior.cc_account | .mcp_mode=$prior.mcp_mode' <<<"$record")" || return 1
  fi
}

_session_account_restore() {
  local saved dir
  saved="$(_session_registry_last_event "$1" | jq -ce 'select(.event=="start" or .event=="effort")
    | .cc_account')" || {
    # A session older than this record: safe only when there is a single account it can belong to.
    [ -n "$(_session_registry_last_event "$1")" ] && [ "$(_osrc_accounts | grep -c .)" = 1 ] || return 1
    OSRC_ACCOUNT=default; OSRC_ACCOUNT_DIR="${CLAUDE_CONFIG_DIR:-}"; return 0
  }
  OSRC_ACCOUNT="$(jq -er '.name | strings' <<<"$saved")" || return 1
  _osrc_account_name_valid "$OSRC_ACCOUNT" || return 1
  OSRC_ACCOUNT_DIR="$(jq -er '.dir | strings | select(test("[[:cntrl:]]") | not)' <<<"$saved")" || return 1
  if [ "$OSRC_ACCOUNT" = default ] && [ -z "$OSRC_ACCOUNT_DIR" ]; then return 0; fi
  [ -d "$OSRC_ACCOUNT_DIR" ] || return 1
  # Default can inherit a caller-supplied config. A named account must still resolve there.
  if [ "$OSRC_ACCOUNT" != default ]; then
    dir="$(_osrc_account_dir "$OSRC_ACCOUNT")" && [ "$dir" = "$OSRC_ACCOUNT_DIR" ] || return 1
  fi
}

# _session_mcp_mode -> lean|full, the mode this shell's environment asks for (as _session_cc_mcp_flags
# reads it). Session start records it; relaunch restores the recorded one (_session_mcp_restore).
_session_mcp_mode() {
  if [ "${OSRC_LEAN_LAUNCH:-0}" = 1 ]; then printf lean
  elif [ "${OSRC_CLAUDE_USER_CONFIG:-0}" = 1 ] || [ "${OSRC_SESSION_MCP:-lean}" = full ]; then printf full
  else printf lean; fi
}
# _session_mcp_restore <session-id>: the MCP mode the session started with wins over the relaunching
# shell's environment (registry start record, field 6). Records without it keep the environment's.
_session_mcp_restore() {
  case "$(_session_record "$1" 2>/dev/null | cut -f6)" in
    full) OSRC_SESSION_MCP=full; OSRC_LEAN_LAUNCH=0 ;;
    lean) OSRC_SESSION_MCP=lean; OSRC_CLAUDE_USER_CONFIG=0 ;;
  esac
}

# _session_mcp_copy -> the private per-session copy of the declared MCP config. It can hold server env
# tokens, so _session_registry_end (every stop, exit and failed launch) removes it.
_session_mcp_copy() { printf '%s/sessions/mcp-%s.json' "$OSRC_HOME" "${SESSION_NAME:-$$}"; }

# _session_cc_mcp_flags -> append the MCP isolation flags for an interactive Claude lane.
# OSRC_CLAUDE_USER_CONFIG=1 (the headless lanes' escape hatch) means OSRC_SESSION_MCP=full here too.
# OSRC_LEAN_LAUNCH=1 always means lean, even when OSRC_SESSION_MCP=full is set elsewhere.
_session_cc_mcp_flags() {
  local mode="${OSRC_SESSION_MCP:-lean}"
  [ "${OSRC_CLAUDE_USER_CONFIG:-0}" != 1 ] || mode=full
  case "$mode" in
    full) [ "${OSRC_LEAN_LAUNCH:-0}" = 1 ] || { echo "[outsourcerer] MCP servers: full (your configured set)" >&2; return 0; }
      [ "${OSRC_CLAUDE_USER_CONFIG:-0}" != 1 ] || die "lean launch requires strict MCP isolation; unset OSRC_CLAUDE_USER_CONFIG or OSRC_LEAN_LAUNCH" ;;
    lean|'') ;;
    *) die "OSRC_SESSION_MCP must be lean or full (got '${OSRC_SESSION_MCP}')" ;;
  esac
  if [ -n "${OSRC_LEAN_MCP_CONFIG:-}" ]; then
    [ -f "$OSRC_LEAN_MCP_CONFIG" ] && jq -e '.mcpServers | type == "object"' "$OSRC_LEAN_MCP_CONFIG" >/dev/null 2>&1 || die "lean launch: invalid MCP config"
    SESSION_LAUNCH+=(--strict-mcp-config --mcp-config "$OSRC_LEAN_MCP_CONFIG")
    echo "[outsourcerer] MCP servers: lean, from OSRC_LEAN_MCP_CONFIG" >&2
    return 0
  fi
  # Declared servers (--with mcp=a,b): reuse the headless lanes' filter, then keep a private copy that
  # outlives this process (the pane starts claude after session start exits and removes its temp file).
  if type _with_mcp_requested >/dev/null 2>&1 && _with_mcp_requested; then
    local cfg; cfg="$(_session_mcp_copy)"
    build_mcp_flags_cc && [ -f "${CC_MCP_FLAGS[2]:-}" ] || die "lean launch: could not build the declared MCP config"
    _mkdir_private "$OSRC_HOME/sessions" 2>/dev/null || mkdir -p "$OSRC_HOME/sessions" || die "lean launch: cannot write $OSRC_HOME/sessions"
    ( umask 077; cp "${CC_MCP_FLAGS[2]}" "$cfg" ) || die "lean launch: cannot write $cfg"
    SESSION_LAUNCH+=(--strict-mcp-config --mcp-config "$cfg")
    echo "[outsourcerer] MCP servers: lean, only those declared with --with mcp=" >&2
    return 0
  fi
  SESSION_LAUNCH+=(--strict-mcp-config --mcp-config '{"mcpServers":{}}')
  echo "[outsourcerer] MCP servers: none (lean default). A brief that needs a connector: --with mcp=<names>, or OSRC_SESSION_MCP=full" >&2
}

# _session_launch_short <command> -> the command, or a short one that runs it. A new pane may still have canonical terminal
# input enabled, which cuts a typed line near 1,000 bytes, and tmux itself takes no command above 16 KB ("command too
# long"), while Claude's safe permission list alone is 35 KB. So a long one goes into a private file, which removes itself.
_session_launch_short() {
  local f
  [ "${#1}" -gt 900 ] || { printf '%s' "$1"; return 0; }
  # A launch that never ran leaves its file behind; a day later it is of no use.
  find "$OSRC_HOME/sessions" -maxdepth 1 -type f -name 'launch.??????' -mmin +1440 -exec rm -f {} + 2>/dev/null || :
  _mkdir_private "$OSRC_HOME/sessions" && f="$(mktemp "$OSRC_HOME/sessions/launch.XXXXXX")" || return 1
  printf 'rm -f "$0"\nexec %s\n' "$1" > "$f" 2>/dev/null || { rm -f "$f"; return 1; }
  printf 'bash '; _osrc_q "$f"
}
_session_create_pane() {
  local args=(new-session -d -s "$SESSION_NAME" -x 200 -y 50 -c "$PWD")
  pane_command="$(_session_launch_short "$pane_command")" && [ -n "$pane_command" ] || return 1
  # Keep Claude as the pane process. A later keystroke can never reach a leftover shell.
  if [ -n "${_main_launch_name:-}" ]; then
    _main_pane="$(tmux "${args[@]}" -P -F '#{pane_id}' bash -c "export PATH=\"\$HOME/.local/bin:\$PATH\"; $(_cloud_pane_env) exec $pane_command")"
    return
  fi
  tmux "${args[@]}"
}

# Text given to `session start` is the session's first message. Once the prompt box is ready it goes through
# `session send`, with that command's checks and proof of delivery. rc 1 = the session is open, the task is not in it.
# A task that send kept for later, or may have typed, is never offered for sending again: it would run twice.
_session_start_task() { # <task words>
  local text="$*" i st out
  [ -n "$text" ] || return 0
  for ((i = 0; i < ${OSRC_SESSION_READY_TRIES:-90}; i++)); do
    st="$(osrc_screen_state "$SESSION_NAME" 2>/dev/null | head -1)"
    case "$st" in composer|idle|approval|question|dead) break ;; esac
    sleep 0.5
  done
  case "$st" in
    composer|idle) out="$(OUTSOURCERER_TMUX="$SESSION_NAME" bash "$SCRIPT_PATH" session send "$text" 2>&1)" && { printf 'Task %s\n' "${out##*$'\n'}"; return 0; }
      case "$out" in
        *"message queued"*) printf 'QUEUED: a menu is open. The task goes in by itself once it closes, do not send it again.\nAnswer the menu with: OUTSOURCERER_TMUX=%s %s session answer\n' "$SESSION_NAME" "$0" >&2; return 0 ;;
        *"may or may not have landed"*) printf 'UNSURE: sending was interrupted, so the task may already be in the session. Look before sending it again: OUTSOURCERER_TMUX=%s %s session read\n' "$SESSION_NAME" "$0" >&2; return 1 ;;
      esac ;;
    approval|question) out="a start-up question is open. Look with: session read, answer with: session answer, then send the task" ;;
    *) out="the screen shows: ${st:-nothing yet}" ;;
  esac
  _session_unsent_text "$text"; printf 'Reason: %s\n' "$out" >&2
  return 1
}
_session_unsent_text() { # <task words>
  local text="$*"
  [ -n "$text" ] || return 0
  [ "${#text}" -le 100 ] || text="${text:0:100}..."
  printf 'NOT SENT: the session is open, but this task is not in it: %s\nSend it with: OUTSOURCERER_TMUX=%s %s session send "<task>"\n' "$text" "$SESSION_NAME" "$0" >&2
}

# Creates the pane, and on failure says which of the two causes it was: the name is taken, or tmux refused.
_session_create_pane_or_explain() {
  local err="$OSRC_HOME/sessions/.pane-error.$$" why
  _mkdir_private "$OSRC_HOME/sessions" || return 1
  _session_create_pane 2>"$err" && { rm -f "$err"; return 0; }
  why="$(head -c 300 "$err" 2>/dev/null)"; rm -f "$err"
  if tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    echo "Session '$SESSION_NAME' was created concurrently (name derives from \$PWD + Claude session; a parallel 'session start' in this same context won the race). Reattach with 'tmux attach -t $SESSION_NAME', or set OUTSOURCERER_TMUX=<name> to run a second isolated session here." >&2
  else
    echo "ERROR: session start: tmux could not create '$SESSION_NAME': ${why:-no reason given}. Nothing was started." >&2
  fi
  return 1
}

# The delegate engine below the tmux pane shell. pane_pid is that shell, so it outlives the engine; the engine is its
# non-shell child, or the outsourcerer.sh wrapper of an auto-detached run. A shell that is still reading its startup
# files has children too, so on a terminal only the leader of the foreground process group counts.
_session_engine_pid() { # <pane> <harness-pid>
  local pane="$1" harness_pid="$2" pid ppid pgid tpgid command processes
  case "$harness_pid" in ''|*[!0-9]*) return 1 ;; esac
  processes="$(ps -axo pid=,ppid=,pgid=,tpgid=,command= 2>/dev/null)" || return 2
  while read -r pid ppid pgid tpgid command; do
    case "$pid:$ppid:$pgid" in *[!0-9:]*|:*|*::*|*:) continue ;; esac
    [ "$ppid" = "$harness_pid" ] || continue
    case "$tpgid" in ''|0|-*|*[!0-9]*) ;; *) [ "$pid" = "$tpgid" ] || continue ;; esac
    _session_command_is_shell "$command" && ! _session_command_is_osrc_wrapper "$command" && continue
    printf '%s\n' "$pid"
    return 0
  done <<< "$processes"
  return 1
}

# <engine-name> <pid>: rc 0 when the process is that CLI itself: its program name, or the script a runtime was
# started with (node .../codex), or a version file inside the CLI's own folder. A name in other arguments is not it.
_session_pid_runs() {
  local executable command runtime script rest
  executable="$(ps -o comm= -p "$2" 2>/dev/null)" && [ -n "$executable" ] || return 2
  case "$executable" in
    "$1"|*/"$1"|*/"$1".js|*/"$1".mjs|*/"$1"/versions/*|*/"$1"-code/cli.js) return 0 ;;
  esac
  case "${executable##*/}" in
    node|bun|deno|python|python3|bash|sh|env) ;;
    *) [ "${#executable}" -lt 15 ] || return 2; return 1 ;;
  esac
  # A flattened command line cannot disprove a script path with spaces.
  command="$(ps -o command= -p "$2" 2>/dev/null)" && [ -n "$command" ] || return 2
  read -r runtime script rest <<<"$command"
  [ "${runtime##*/}" = "${executable##*/}" ] || return 2
  case "$script" in "$1"|*/"$1"|*/"$1".js|*/"$1".mjs|*/"$1"/versions/*|*/"$1"-code/cli.js) return 0 ;; esac
  [ -z "$rest" ] || return 2
  return 1
}

# A startup command can also hold the terminal longer than the launch waits, and is then on record as the engine.
# Within ten minutes of the session's start, when that program has ended and the pane now runs the provider's own
# CLI, that CLI is the engine: put it on record, so a healthy session is not closed. The record is read, judged and
# written under one lock, so a session stopped meanwhile stays stopped.
# A failed probe or a busy registry leaves the question open.
_session_engine_stopped() { # <session> <endpoint> <harness pid and start> <engine pid and start>
  _session_engine_alive "$2" "$3" "$4" "$5" "$6" && return 1
  _session_engine_renew "$@" && return 1
  [ "$?" -eq 1 ]
}

# Both readers use the first launch of this harness, even after several compactions.
_SESSION_LAUNCH_JQ='
  def launch_time:
    last as $live | [.[] |
      select((.harness_pid|tostring)==($live.harness_pid|tostring) and (.pid_start // "")==($live.pid_start // "")) |
      .launch_ts // (select(.event=="start" and (.renewed // false | not)) | .ts)
    ] | first;'

_session_compact_rows() {
  jq -cs "$_SESSION_LAUNCH_JQ"'
    to_entries | group_by(.value.session_id) | map(
      sort_by(.value.ts // "", .key) | last.key as $last
      | (map(.value) | launch_time) as $launch
      | .[] | select(.key==$last or .value.event=="end")
      | if .key==$last and .value.event!="end" and $launch then .value.launch_ts=$launch else . end
      | [.key,.key==$last,.value]) | sort[] | .[1:]'
}

# Return 1 for no replacement, 2 when the check must be retried.
_session_engine_renew() { # <session> <endpoint> <harness-pid> <harness-start> [observed engine pid and start]
  local rc=0
  case "$2" in tmux:*) ;; *) return 1 ;; esac
  _state_lock_acquire "$OSRC_SESSION_REGISTRY" || return 2
  _session_engine_renew_locked "$@" || rc=$?
  _state_lock_release "$OSRC_SESSION_REGISTRY"
  return "$rc"
}
_session_engine_renew_locked() {
  local rec pid start name rows tail_byte
  rows="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" 2>/dev/null)" || return 2
  # A subsequent renewal or end must not append to a torn record.
  tail_byte="$(tail -c 1 "$OSRC_SESSION_REGISTRY")" || return 2
  if [ -n "$tail_byte" ]; then
    _state_file_rewrite_locked "$OSRC_SESSION_REGISTRY" "$rows" || return 2
  fi
  rec="$(jq -cs --arg id "$1" --arg pid "$3" --arg ps "$4" --arg engine "${5:-}" --arg started "${6:-}" --arg count "$#" "$_SESSION_LAUNCH_JQ"'
    [.[] | select(.session_id == $id)] | sort_by(.ts // "")
    | launch_time as $launch | last
    | if . == null or .event == "end" or ((.harness_pid // "")|tostring) != $pid or (.pid_start // "") != $ps
         or ($count=="6" and (((.engine_pid // "")|tostring)!=$engine or (.engine_pid_start // "")!=$started))
      then error("session changed") else . end
    | select($launch != null and (now - ($launch | fromdateiso8601)) < 600)
    | .launch_ts=$launch' <<< "$rows" 2>/dev/null)" || return 2
  [ -n "$rec" ] && _session_harness_alive "$3" "$4" || return 1
  pid="$(_session_engine_pid "${2#tmux:}" "$3")" || return $?
  name="$(jq -r '.provider // ""' <<<"$rec")" || return 2
  case "$name" in cc|claudex) name=claude ;; cx) name=codex ;; dv) name=devin ;; gemini) name=agy ;; cursor) name=cursor-agent ;; '') return 1 ;; esac
  _session_pid_runs "$name" "$pid" || return $?
  start="$(_pid_start_identity "$pid" 2>/dev/null)" && [ -n "$start" ] || return 2
  rec="$(jq -c --arg p "$pid" --arg s "$start" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.engine_pid=$p | .engine_pid_start=$s | .ts=$ts | .renewed=true' <<<"$rec")" || return 2
  _state_append_locked "$OSRC_SESSION_REGISTRY" "$rec" || return 2
}

# zsh gives its startup commands the foreground too, so the recorded engine can be one that has just ended. While the
# pane still runs something, record what runs there now and look again, before a healthy session is torn down.
_session_endpoint_settle() { # <session> <provider> <model> <effort> <generation>
  local sess="$1" tries=0 shell_pid
  until _managed_endpoint_live "$sess" "$sess"; do
    tries=$((tries + 1)); [ "$tries" -le "${OSRC_SESSION_SETTLE_TRIES:-10}" ] || return 1
    shell_pid="$(tmux display-message -p -t "$sess" '#{pane_pid}' 2>/dev/null)" && [ -n "$shell_pid" ] || return 1
    _session_pane_descendant "$shell_pid" || [ "$tries" -le 3 ] || return 1
    sleep 1
    _session_engine_pid "$sess" "$shell_pid" >/dev/null || continue
    SESSION_NAME="$sess" _session_registry_append start "$2" "$3" "$4" started launch "" "$5" || return 1
  done
}
