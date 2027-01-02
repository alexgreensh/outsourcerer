# shellcheck shell=bash
# Names and provenance travel with the existing registry events. Only the pane id
# is used for input. Display names are never tmux targets or pieces of shell code.

_main_registry_fields() { # called inside _session_registry_append
  local meta
  if [ "$event" = start ]; then
    [[ "$_main_pane" =~ ^%[0-9]+$ ]] && [ -n "$pid_start" ] || return 1
    meta="$(jq -cn --arg name "$_main_launch_name" --arg pane "$_main_pane" \
      --arg opener "$_main_sender" --arg purpose "$_main_purpose" --arg at "$now" \
      --arg socket "$(tmux display-message -p -t "$_main_pane" '#{socket_path}')" \
      '{name:$name,pane:$pane,opener:$opener,purpose:$purpose,opened_at:$at,socket:$socket}')" || return 1
    jq -e '.socket != ""' >/dev/null <<<"$meta" && _main_state opening || return 1
  else
    meta="$(jq -c '.main // empty' <<<"$previous")" || return 1
    [ -n "$meta" ] || return 0
    if [ "$event" = end ]; then
      case "$receipt" in
        fleet-stop) _main_state stopped ;;
        fleet-failed) _main_state failed ;;
        *) _main_reconcile "$meta" ;;
      esac
    fi
  fi
  record="$(jq -c --argjson m "$meta" '.main=$m' <<<"$record")"
}

_main_state() {
  meta="$(jq -c --arg next "$1" '.state=$next' <<<"$meta")"
}

_main_reconcile() {
  if [ "$(jq -r .state <<<"$1")" = opening ]; then
    _main_state failed
  else
    _main_state gone
  fi
}

_main_rows() {
  _state_jsonl_read "$OSRC_SESSION_REGISTRY" | jq -cs '
    reduce .[] as $r ({}; .[$r.session_id]=$r) | map(select(.main != null))'
}

_main_bind() { # one registry event or a proved independent peer
  IFS=$'\037' read -r _mid _pane _pid _birth _socket _peer _peer_birth <<EOF
$(jq -r '[.session_id,.main.pane,.harness_pid,.pid_start,.main.socket,.peer_pid,.peer_birth]
  | map(. // "" | tostring) | join("\u001f")' <<<"$1")
EOF
  [[ "$_mid" =~ ^(main-[0-9a-f]{32}|peer-[a-zA-Z0-9_-]+)$ && "$_pane" =~ ^%[0-9]+$ ]] &&
    [[ "$_pid" =~ ^[0-9]+$ ]] && [ -n "$_birth" ] && [ -n "$_socket" ]
}

_main_live() {
  local info
  info="$(tmux display-message -p -t "$_pane" '#{pane_id} #{pane_dead} #{pane_pid} #{socket_path}' 2>/dev/null)" &&
    [ "$info" = "$_pane 0 $_pid $_socket" ] &&
    [ "$(_pid_start_identity "$_pid")" = "$_birth" ] || return 1
  if [ -n "$_peer" ]; then
    _main_peer_proof "$_peer" "$_peer_birth" "$_pid" "$_pane"
  else
    [ "$(tmux display-message -p -t "$_pane" '#{session_name}')" = "$_mid" ]
  fi
}

_main_solo() {
  _main_live && [ "$(tmux list-panes -s -t "=$_mid" -F '#{pane_id}')" = "$_pane" ]
}

_main_ready() {
  local busy top
  # Claude can leave an empty composer on screen while a tool is running.
  busy="$(_osrc_hub_cc_rows | awk -F'|' -v p="${_peer:-$_pid}" '
    $5==p && ($3~/^(working|busy|running|permission-waiting|permission-blocked|blocked)$/ || $7!="") {print $3; exit}')"
  if [ -n "$busy" ]; then
    _osrc_scr_set working "Claude reports $busy"; return 1
  fi
  _osrc_keys_ok "$_pane" cc && [ "$OSRC_SCR_COMPOSER_FOUND" = 1 ] &&
    [ -z "$OSRC_SCR_COMPOSER" ] || return 1
  # A real draft can spell the placeholder. Only accept a dim hint or a bare prompt.
  top=$((OSRC_SCR_HIST_END + 2))
  [ "${_SCR_D[$top]:-0}" = 1 ] || [ "$(_osrc_scr_trim "${_SCR_L[$top]:-}")" = "❯" ] || return 1
  case "$OSRC_SCR_STATE" in idle|composer) return 0 ;; question) [ "${1:-}" != stop ] ;; *) return 1 ;; esac
}

_main_status() {
  printf 'fleet: %s (%s). Attach with tmux attach -t %s\n' \
    "${OSRC_SCR_STATE:-unknown}" "${OSRC_SCR_EVIDENCE:-cannot verify idle prompt}" "$_mid" >&2
}

_main_owner() {
  local sid
  sid="$(_owner_sid)"
  case "$sid" in ''|.*) printf 'fleet-%s' "${_main_sender:-terminal}" ;; *) printf '%s' "$sid" ;; esac
}

_main_abort() {
  if _main_bind "$1"; then
    if _main_live; then
      _main_solo && tmux kill-session -t "=$_mid" || return 1
    fi
    SESSION_NAME="$_mid" _session_registry_end fleet-failed || return 1
    _main_unown "$_mid"
  fi
}

_main_unown() {
  local marker
  for marker in "$OSRC_HOME"/owners/*/"$1"; do
    [ ! -f "$marker" ] || rm -f "$marker" || return 1
  done
}

_main_sweep() {
  local row all
  all="$(_main_rows)" || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    # One damaged record must not take every other session down with it.
    _main_bind "$row" || { echo "fleet: skipped a main session record that cannot be read" >&2; continue; }
    # A different tmux server cannot decide that this pane has disappeared.
    _main_local_socket || continue
    if [ "$(jq -r .main.state <<<"$row")" = opening ]; then
      _main_abort "$row" || echo "fleet: could not clean up $_mid, inspect it by hand" >&2
    elif ! _main_live; then
      SESSION_NAME="$_mid" _session_registry_end crash-reap && _main_unown "$_mid" ||
        echo "fleet: could not record that $_mid is gone" >&2
    fi
  done < <(jq -c '.[] | select(.event!="end")' <<<"$all")
  case "$action" in tick|sent|reconcile) _main_drain || return 1 ;; esac
  [ "$action" != tick ] || _main_prune
}

_main_local_socket() {
  # "Gone" needs proof. A sandbox that blocks tmux or ps looks just like a dead session,
  # and a crashed server leaves its socket file behind.
  if [ "$(tmux display-message -p '#{socket_path}' 2>/dev/null)" = "$_socket" ]; then
    _pid_start_identity "$$" >/dev/null
  else
    case "$(LC_ALL=C tmux -S "$_socket" list-sessions 2>&1 >/dev/null)" in
      'no server running'*|*'(No such file or directory)'*) return 0 ;;
      *) return 1 ;;
    esac
  fi
}

_main_open() {
  local _main_launch_name="$name" _main_purpose="${words%%$'\n'*}" _main_pane="" row meta i
  local SESSION_NAME OUTSOURCERER_TMUX PROVIDER=cc PROVIDER_EXPLICIT=1 OSRC_PROVIDER_ARG=0
  local OSRC_SESSION_MCP=full OSRC_LEAN_LAUNCH=0 OSRC_PERM_PROFILE=default CLAUDE_CODE_SESSION_ID
  local args=()
  local OSRC_SPEND_NEXT=""
  # Only the refusal text shows the command for a person to authorize.
  if [ "${_OSRC_USER_ARGV+set}" = set ]; then
    OSRC_SPEND_NEXT="$(_session_shell_command "$0" --spend-ok "${_OSRC_USER_ARGV[@]}")"
  fi
  SESSION_NAME="main-$(python3 -I -c 'import uuid; print(uuid.uuid4().hex)')" || return 1
  OUTSOURCERER_TMUX="$SESSION_NAME"
  CLAUDE_CODE_SESSION_ID="$_owner"
  [ -z "$model" ] || args=(-m "$model")
  cd -P -- "$dir" || return 1
  # session owns the vector, keycard, consent and limit gates, supervision and ownership.
  if ! (session start ${args[@]+"${args[@]}"}) >/dev/null; then
    _main_unown "$SESSION_NAME"
    return 1
  fi
  row="$(_session_registry_last_event "$SESSION_NAME")" || return 1
  _main_bind "$row" || { echo "fleet open: missing pane identity" >&2; return 1; }
  printf 'Waiting for Claude. To review any startup prompt, run tmux attach -t %s\n' "$SESSION_NAME" >&2
  for ((i=0; i<80; i++)); do
    _main_live || break
    _main_ready && break
    # A startup question waits for a person. More polling cannot answer it.
    [ "$OSRC_SCR_STATE" != approval ] || break
    sleep 0.25
  done
  if ! _main_live || ! _main_queue "$row" brief; then
    _main_status
    _main_abort "$row" || echo "fleet open: could not clean up the original pane, inspect $SESSION_NAME" >&2
    action=reconcile _main_flush "$OSRC_HOME/sendq/.fleet/$SESSION_NAME"
    echo "fleet open: brief delivery unconfirmed, opening cancelled" >&2
    return 1
  fi
  meta="$(jq -c .main <<<"$row")" && _main_state open &&
    _main_live && _main_commit_open "$meta" || {
      _main_abort "$row"; return 1
    }
  if [ "$_result" = queued ]; then
    printf '%s opened by %s. The brief is waiting (%s) and goes in once the screen is free. Attach with tmux attach -t %s\n' \
      "$name" "$_main_sender" "${OSRC_SCR_EVIDENCE:-still starting}" "$SESSION_NAME"
  else
    printf '%s opened by %s. Brief landed. Attach with tmux attach -t %s\n' "$name" "$_main_sender" "$SESSION_NAME"
  fi
}

_main_commit_open() {
  local content rc=0
  _state_lock_acquire "$OSRC_SESSION_REGISTRY" || return 1
  content="$(_state_jsonl_read "$OSRC_SESSION_REGISTRY" | jq -cs --arg id "$SESSION_NAME" --argjson m "$1" '
    (map(.session_id==$id) | rindex(true)) as $i |
    if $i!=null and .[$i].event=="start" and .[$i].main.state=="opening"
    then .[$i].main=$m | .[] else error("opening ended before delivery") end')" || rc=1
  [ "$rc" != 0 ] || _state_file_rewrite_locked "$OSRC_SESSION_REGISTRY" "$content" || rc=1
  _state_lock_release "$OSRC_SESSION_REGISTRY"
  return "$rc"
}

_main_stop() {
  _main_solo || { echo "fleet stop: cannot prove a single owned pane" >&2; return 1; }
  if [ "$force" = 1 ]; then
    [ -z "$door${CLAUDE_CODE_SESSION_ID:-}" ] && _rules_terminal ||
      { echo "fleet stop --force needs a person in a terminal, never a door" >&2; return 1; }
  fi
  if _main_ready stop; then
    _session_control_exit "$_pane" cc fleet || {
      [ "$force" = 1 ] || { echo "fleet stop: exit not confirmed, left the pane alone" >&2; return 1; }
    }
  elif [ "$force" != 1 ]; then
    _main_status; return 1
  fi
  if tmux has-session -t "=$_mid" 2>/dev/null; then
    if [ "$force" = 1 ] && _main_solo; then :
    elif [ "$(tmux list-panes -s -t "=$_mid" -F '#{pane_id} #{pane_dead} #{socket_path}')" != "$_pane 1 $_socket" ]; then
      echo "fleet stop: original pane did not exit alone" >&2; return 1
    fi
    tmux kill-session -t "=$_mid" || return 1
  fi
  SESSION_NAME="$_mid" _session_registry_end fleet-stop || return 1
  _main_unown "$_mid" && _main_flush "$OSRC_HOME/sendq/.fleet/$_mid" || return 1
  printf '%s stopped\n' "$name"
}

_main_adopt() {
  local f old="" _adopt_only="$_mid"
  for f in "$OSRC_HOME"/owners/*/"$_mid"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    [ -z "$old" ] || { echo "fleet adopt: multiple owners" >&2; return 1; }
    old="${f%/*}"; old="${old##*/}"
  done
  [ -n "$old" ] || { echo "fleet adopt: no recorded owner" >&2; return 1; }
  CLAUDE_CODE_SESSION_ID="$_owner" cmd_adopt "$old" && [ -f "$OSRC_HOME/owners/$_owner/$_mid" ]
}

# Use the composer queue's private publication and ordering. Keep the final
# receipt instead of deleting the file. Never replay an interrupted attempt.
_main_receipt() {
  local tmp
  msg="$(jq -c --arg s "$1" --arg why "${2:-}" '.state=$s | .reason=$why' <<<"$msg")" || return 1
  [ -n "${file:-}" ] || return 0
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  printf '%s\n' "$msg" > "$tmp" && mv -f "$tmp" "$file" || return 1
  case "$1" in landed|undelivered) mv "$file" "$file.sent" || return 1 ;; esac
}

_main_retire() { _main_receipt undelivered "$1"; }

_main_flush() {
  local file msg text sender rc doorfile
  for file in "$1"/*.msg; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    msg="$(cat "$file")" || continue
    jq -e '(.target | type)=="object"' <<<"$msg" >/dev/null 2>&1 ||
      { touch -c "$file" && mv "$file" "$file.bad" || return 1; continue; }
    case "$(jq -r .state <<<"$msg")" in
      sending) _main_retire 'interrupted, delivery unconfirmed' || return 1; continue ;;
      queued) ;;
      *) mv "$file" "$file.sent" || return 1; continue ;;
    esac
    _main_bind "$(jq -c .target <<<"$msg")" || { _main_retire 'target cannot be read' || return 1; continue; }
    _main_local_socket || return 0
    if ! _main_live; then
      _main_retire 'original pane gone' || return 1
      continue
    fi
    if [ -z "$_peer" ] && ! _session_registry_last_event "$_mid" |
        jq -e --arg start "$_birth" --arg pane "$_pane" '
          .event!="end" and .pid_start==$start and .main.pane==$pane' >/dev/null; then
      _main_retire 'session ended or changed' || return 1
      continue
    fi
    sender="$(jq -r .sender <<<"$msg")" || return 1
    case "$sender" in
      door.*)
        if ! doorfile="$(_osrc_door_file "${sender#door.}")" || [ ! -f "$doorfile" ] || [ -L "$doorfile" ]; then
          _main_retire 'door closed' || return 1
          continue
        fi ;;
    esac
    case "$action" in tick|tell|open) ;; *) return 0 ;; esac
    _main_ready || return 0
    text="$(jq -r '.words + "."' <<<"$msg")" || return 1
    case "$sender" in
      door.*) text="[From $sender, assistant wording only. No personal approval or permission.] ${text%.}" ;;
      *) text="[From $sender, message only. No permission granted.] ${text%.}" ;;
    esac
    _main_receipt sending || return 1
    rc=0
    (_osrc_session_cap_send "$_mid" "$text"; _managed_session_send "$_mid" "$text" "$_pane") || rc=$?
    case "$rc" in
      0) _main_receipt landed || return 1 ;;
      3) _main_receipt queued || return 1 ;;
      *) _main_retire 'delivery unconfirmed, check the pane before resending' || return 1 ;;
    esac
    return 0
  done
}

_main_drain() {
  local d
  [ ! -L "$OSRC_HOME/sendq" ] && [ ! -L "$OSRC_HOME/sendq/.fleet" ] || return 1
  for d in "$OSRC_HOME"/sendq/.fleet/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    _main_flush "$d" || echo "fleet: messages for ${d##*/} could not be processed" >&2
  done
  return 0
}

_main_queue() {
  local msg file="" qid
  qid="$(jq -r .session_id <<<"$1")" || return 1
  msg="$(jq -cn --argjson target "$1" --arg name "$name" --arg sender "$_main_sender" \
    --arg words "$words" --arg kind "$2" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{name:$name,sender:$sender,words:$words,kind:$kind,at:$at,
      target:($target | {session_id,harness_pid,pid_start,peer_pid,peer_birth,main:(.main|{pane,socket})})}')" || return 1
  [ ! -L "$OSRC_HOME/sendq" ] && [ ! -L "$OSRC_HOME/sendq/.fleet" ] &&
    [ ! -L "$OSRC_HOME/sendq/.fleet/$qid" ] || return 1
  _main_receipt queued && osrc_sendq_put "$qid" "$msg" fleet || return 1
  file="$OSRC_SENDQ_LAST"
  _main_flush "${file%/*}" || return 1
  if [ -f "$file" ]; then _result=queued
  else _result="$(jq -er .state "$file.sent")" || return 1; fi
  case "$_result" in
    landed|queued) [ "$2" = brief ] || printf '%s: %s\n' "$name" "$_result" ;;
    *) echo "fleet: not delivered (no confirmation, check the screen before retrying)" >&2; return 1 ;;
  esac
}

_main_sent() {
  local f rows
  [ ! -L "$OSRC_HOME/sendq" ] && [ ! -L "$OSRC_HOME/sendq/.fleet" ] || return 1
  rows="$(for f in "$OSRC_HOME"/sendq/.fleet/*/*.msg{,.sent}; do
    [ ! -L "${f%/*}" ] && [ -f "$f" ] && [ ! -L "$f" ] || continue
    jq -c . "$f" 2>/dev/null || :
  done | jq -sc --arg n "$name" 'sort_by(.at) | map(select($n=="" or .name==$n) |
    {at,name,sender,state,kind,words,reason})')" || return 1
  [ "$rows" != '[]' ] || echo 'No matching messages. Try outsourcerer fleet tell --help.' >&2
  if [ "$sent_json" = 1 ]; then printf '%s\n' "$rows"
  else jq -r '.[] | [.at,.name,.sender,(if .state=="undelivered" then "not delivered" else .state end),
     .kind,.words,.reason] | @tsv' <<<"$rows"; fi
}

_main_peer_proof() {
  local live fg
  [[ "$1" =~ ^[0-9]+$ ]] && [ -n "$2" ] || return 1
  live="$(TZ=UTC _pid_start_identity "$1")" || return 1
  [ "$live" = "$2" ] || return 1
  # Even a descendant must own the foreground process group of this exact tty.
  fg="$(LC_ALL=C ps -p "$1" -o pgid= -o tpgid= -o tty= -o comm= 2>/dev/null |
    awk '$1==$2 && $1>1 && $4 ~ /(^|\/)(claude|node)(-[0-9.]+)?$/ {print $3}')" || return 1
  case "$fg" in s[0-9]*) fg="tty$fg" ;; esac
  [ -n "$fg" ] && [ "/dev/$fg" = "$(tmux display-message -p -t "$4" '#{pane_tty}')" ]
}

_main_peer() {
  local pid birth cwd sid pane root socket match
  pid="$(jq -r .pid <<<"$1")"; cwd="$(jq -r .cwd <<<"$1")"
  birth="$(jq -r .pid_start <<<"$1" | awk '{$1=$1; print}')"; sid="$(jq -r .session_id <<<"$1")"
  while read -r pane root socket; do
    _main_peer_proof "$pid" "$birth" "$root" "$pane" || continue
    match="$(_fleet_cc_session_for_pane "$root" "$cwd")" || continue
    [ "$match" = "$sid"$'\t'"$pid" ] || continue
    jq -cn --arg id "peer-$sid" --arg pid "$pid" --arg birth "$birth" --arg pane "$pane" \
      --arg socket "$socket" --arg root "$root" --arg start "$(_pid_start_identity "$root")" \
      '{session_id:$id,peer_pid:$pid,peer_birth:$birth,harness_pid:$root,pid_start:$start,main:{pane:$pane,socket:$socket}}'
    return
  done < <(tmux list-panes -a -F '#{pane_id} #{pane_pid} #{socket_path}' 2>/dev/null)
  return 1
}

_main_dispatch() {
  local rows row peers count peer
  # Without the pane backend we can read history, but cannot infer lost sessions.
  if [ "$action" = sent ] && { [ "$OSRC_PLATFORM" = windows ] || ! have tmux; }; then
    _main_sent; return
  fi
  _main_sweep || return 1
  case "$action" in tick|reconcile) return 0 ;; sent) _main_sent; return ;; esac
  rows="$(_main_rows | jq -c --arg n "$name" '[.[] | select(.main.name==$n and .event!="end")]')" || return 1
  count="$(jq length <<<"$rows")"
  [ "$count" -le 1 ] || { echo "fleet: ambiguous main name" >&2; return 1; }
  row="$(jq -c 'first // empty' <<<"$rows")"
  case "$action" in
    adopt|stop)
      [ -n "$row" ] && _main_bind "$row" && _main_live ||
        { echo "fleet $action: only an open main created by fleet open is eligible" >&2; return 1; }
      if [ "$action" = stop ]; then _main_stop "$row"; else _main_adopt; fi
      return ;;
  esac
  peers="$(_fleet_cc_peer_observations | jq -c --arg n "$name" --argjson ours "$rows" '
    [.[] | select(.alive and (.task_summary==$n or .display_name==$n or .session_id==$n))
      | . as $p | select(all($ours[]; .cc_session_id!=$p.session_id and (.harness_pid|tostring)!=($p.pid|tostring)))]')" || return 1
  # Old peer files can outlive their process. A reused pid does not reserve a name.
  peers="$(while IFS= read -r peer; do
    local birth live
    birth="$(jq -r '.pid_start // ""' <<<"$peer" | awk '{$1=$1; print}')"
    live="$(TZ=UTC _pid_start_identity "$(jq -r .pid <<<"$peer")")" || live=""
    if [ -z "$birth" ] || [ -z "$live" ] || [ "$live" = "$birth" ]; then printf '%s\n' "$peer"; fi
  done < <(jq -c '.[]' <<<"$peers") | jq -cs .)" || return 1
  count=$((count + $(jq length <<<"$peers")))
  if [ "$action" = open ]; then
    [ "$count" = 0 ] || { echo "fleet open: $name is already open" >&2; return 1; }
    _main_open; return
  fi
  [ "$count" -le 1 ] || { echo "fleet tell: ambiguous name, use a unique session name" >&2; return 1; }
  if [ -z "$row" ] && [ "$count" = 1 ]; then row="$(_main_peer "$(jq -c first <<<"$peers")")" || row=""; fi
  if [ -z "$row" ] || ! _main_bind "$row" || ! _main_live; then
    echo 'fleet tell: not delivered, no verified tmux pane here. Start one with fleet open NAME --dir DIR "brief".' >&2
    return 1
  fi
  _main_queue "$row" message
}

_main_locked() (
  # Keep the outer lock across registry and obligation writes, which reuse fd 9.
  local action="$1" _mid _pane _pid _birth _socket _peer _peer_birth _result="" _STATE_LOCK_KIND
  set -o pipefail
  local lock="$OSRC_HOME/sessions/fleet-main" _OSRC_LOCK_WAIT=5
  umask 077
  _mkdir_private "$OSRC_SESSIONS" || return 1
  [ "$action" != tick ] || _OSRC_LOCK_WAIT=1
  _state_lock_acquire "$lock" || {
    if [ "$action" = tick ] && [ "${_STATE_LOCK_KIND:-}" = busy ]; then return 75; fi
    echo "fleet: another main operation is in progress" >&2; return 1
  }
  trap '_state_lock_release "$OSRC_HOME/sessions/fleet-main"' EXIT
  (_main_dispatch) 9>&-
)

_main_worker() {
  local _OL_SELF="" _OL_SELF_KIND="" _mid _pane _pid _birth _socket _peer _peer_birth row
  [ "${OUTSOURCERER_DEPTH:-0}" = 0 ] &&
    [ -z "${OSRC_JOB_DIR:-}${OSRC_JOB_TOKEN:-}${OSRC_LANE:-}${OSRC_TEAM_JOB:-}${OSRC_WORKER:-}${CI:-}" ] || return 0
  if _osrc_lane_self && [ "$_OL_SELF_KIND" = lane ]; then
    # The ordinary lane detector also sees registered mains. Only exempt
    # a caller whose actual ancestor and pane match an open main.
    row="$(_session_registry_last_event "$_OL_SELF")" || return 0
    _main_bind "$row" && [ "$_pane" = "${TMUX_PANE:-}" ] && _main_live &&
      [ "$(jq -r .main.state <<<"$row")" = open ] && return 1
    return 0
  fi
  _osrc_proof_in_lane
}

_main_command() (
  local action="$1" name="${2:-}" dir="" words="" brief="" model="" door="${OSRC_DOOR:-}" force=0
  local _main_sender _owner
  shift; [ "$#" = 0 ] || shift
  if [ "$action" = sent ]; then
    local sent_json=0
    if [ "$name" = --json ]; then sent_json=1; name=""
    elif [ "${1:-}" = --json ]; then sent_json=1; shift; fi
    [ "$#" = 0 ] || die 'usage: fleet sent [NAME] [--json]'
    _main_locked sent; return
  fi
  [ "$OSRC_PLATFORM" != windows ] && have tmux ||
    { echo "fleet $action requires tmux. The Windows winpty broker cannot prove a main pane." >&2; return 1; }
  _team_boundary session start
  if _main_worker; then
    die 'fleet: workers and jobs cannot control main sessions'
  fi
  [[ "$name" != -* && "$name" =~ [^[:space:]] && ! "$name" =~ [[:cntrl:]] && ${#name} -le 120 ]] ||
    die 'fleet needs a printable NAME (up to 120 characters)'
  while [ "$#" -gt 0 ]; do
    case "$action:$1" in
      open:--dir) [ -n "${2:-}" ] && [ -z "$dir" ] || die 'fleet open needs one --dir DIR'; dir="$2"; shift ;;
      open:--brief) [ -n "${2:-}" ] && [ -z "$brief$words" ] || die 'give one brief'; brief="$2"; shift ;;
      open:-m) [ -n "${2:-}" ] && [ -z "$model" ] || die 'give one Claude model'; model="$2"; shift ;;
      open:--as|tell:--as) [ -n "${2:-}" ] && [ "${door:-$2}" = "$2" ] || die 'give one door'; door="$2"; shift ;;
      stop:--force) force=1 ;;
      open:*|tell:*) [ -z "$brief$words" ] && [[ "$1" != --* ]] || die 'give one quoted message'; words="$1" ;;
      *) die "fleet $action: unexpected argument" ;;
    esac
    shift
  done
  if [ -n "$door" ]; then
    _main_sender="$(OSRC_DOOR="$door" _osrc_answer_sender)" || return 1
  elif [ -n "$(_owner_sid)" ]; then _main_sender="session.$(_owner_sid)"
  elif _rules_terminal; then _main_sender=terminal
  else _main_sender=local; fi
  _owner="$(_main_owner)"
  if [ "$action" = open ]; then
    [ -d "$dir" ] || die 'fleet open needs --dir DIR'
    [ ! -L "$OSRC_HOME/sendq" ] && [ ! -L "$OSRC_HOME/sendq/.fleet" ] &&
      _mkdir_private "$OSRC_HOME/sendq/.fleet" || return 1
    if [ -n "$brief" ]; then
      [ -f "$brief" ] && [ -r "$brief" ] || die 'fleet open: unreadable brief'
      jq -Rse 'length<=24000 and (explode|index(0)==null)' < "$brief" >/dev/null || die 'fleet open needs a text brief up to 24000 characters'
      words="$(cat -- "$brief" && printf .)" || return 1
      words="${words%.}"
    fi
  fi
  case "$action" in open|tell)
    [[ "$words" =~ [^[:space:]] ]] && [ "${#words}" -le 24000 ] &&
      ! LC_ALL=C grep -q '[[:cntrl:]]' <<<"$words" || die 'use 1 to 24000 characters without terminal controls'
    [ "$action" != open ] || [ "$(printf '%s' "${words%%$'\n'*}" | wc -c)" -le 4096 ] ||
      die 'use a first line up to 4096 bytes'
    _rules_scan "$words" && _rules_scan "$name" || return 1 ;;
  esac
  _main_locked "$action"
)

_main_paste() {
  local buffer="osrc-fleet-$$-$RANDOM"
  printf '%s' "$1" | tmux load-buffer -b "$buffer" - || return 1
  _main_live && _main_ready && tmux paste-buffer -d -p -r -b "$buffer" -t "$_pane" && return 0
  tmux delete-buffer -b "$buffer" 2>/dev/null
  return 1
}

_main_composed() {
  local i actual expected
  expected="$(printf '%s' "$1" | tr -d ' \n')"
  for ((i=0; i<12; i++)); do
    _main_live && _osrc_keys_ok "$_pane" cc || return 1
    case "$OSRC_SCR_STATE" in
      composer)
        [ "$OSRC_SCR_COMPOSER_FOUND" = 1 ] || return 1
        actual="$(printf '%s' "$OSRC_SCR_COMPOSER" | tr -d ' \n')"
        [ "$actual" != "$expected" ] || return 0
        case "$OSRC_SCR_COMPOSER" in '[Pasted text'*']') [ "$1" != /exit ] && return 0 ;; esac ;;
      idle|question) ;;
      *) return 1 ;;
    esac
    sleep 0.1
  done
  return 1
}

_main_fleet_items() {
  local mains
  mains="$(_main_rows)" || return 1
  # Read as input to avoid the argument size limit.
  { printf '%s\n' "$mains"; cat; } | jq -cs '.[0] as $mains | .[1] |
    reduce ($mains | group_by(.main.name)[] | sort_by(.event!="end",.main.opened_at,.session_id) | last) as $r (.;
      ($r.main | del(.pane,.socket)) as $m |
      ([range(0; length) as $i | select(.[$i].session_id==$r.session_id) | $i] | first) as $i |
      if $i==null then
        . + [{owner:"managed",session_id:$r.session_id,kind:"main",lane:"cc",cwd:$r.cwd,
          state:$m.state,state_label:$m.state,display_name:$m.name,task_summary:$m.purpose,main:$m}]
      else .[$i] += {kind:"main",display_name:$m.name,task_summary:$m.purpose,main:$m} end)'
}

_main_hub_lane() {
  local ev
  ev="$(_session_registry_last_event "$1")" || return 1
  jq -c --argjson ev "${ev:-null}" 'if $ev.main then .short=$ev.main.name |
    .main=($ev.main|del(.pane,.socket)) else . end'
}
