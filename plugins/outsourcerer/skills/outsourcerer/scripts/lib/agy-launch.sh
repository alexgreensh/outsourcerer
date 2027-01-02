# lib/agy-launch.sh: Antigravity (agy) trust settings and lean MCP launch isolation.
#
# 1. Workspace trust: headless `agy -p` hangs on "Trust this folder?" for fresh clones/worktrees.
#    agy accepts `--settings <json>` (session-only, never saved) with `trustedWorkspaces: string[]`.
#    Pre-trusting the logical and physical cwd via `--settings` avoids mutating the user's real
#    `~/.gemini/antigravity-cli/settings.json`.
# 2. Lean MCP launch: agy loads global MCP servers from `$HOME/.gemini/config/mcp_config.json` and
#    has no CLI flag to override that path. By default (lean), we stage a private per-run HOME
#    overlay that symlinks the user's home entries and `~/.gemini/antigravity-cli` (auth, settings,
#    state) while replacing only `~/.gemini/config/mcp_config.json` with `{}` (or only the servers
#    declared via `--with mcp=<names>` / `OSRC_LEAN_MCP_CONFIG`). `OSRC_SESSION_MCP=full` or
#    `OSRC_AGY_USER_CONFIG=1` opts back in to the user's full MCP set.

AGY_TRUST_FLAGS=()
AGY_ENV_ARGS=()
AGY_STAGED_HOME=""
_AGY_ACTIVE_ERR=""

# _agy_json_escape <string> -> JSON-escaped string (without surrounding quotes), jq-free fallback.
_agy_json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# _agy_trust_settings_json [dir] -> compact JSON object `{"trustedWorkspaces":[...]}` for agy
# `--settings`, naming only `dir` by its logical and physical paths (covers macOS /var -> /private/var
# and symlinked worktrees). agy applies --settings to this session only and never writes it back, so
# the user's saved trust list stays as it is. The list is kept to this one folder on purpose: the
# session launch types the whole command into a shell, and copying a long saved list made it
# many kilobytes long, so the engine never started.
_agy_trust_settings_json() {
  local dir="${1:-$PWD}" phys="" ed ep
  if [ -d "$dir" ]; then
    phys="$(cd "$dir" 2>/dev/null && pwd -P)"
  fi
  ed="$(_agy_json_escape "$dir")"
  if [ -n "$phys" ] && [ "$phys" != "$dir" ]; then
    ep="$(_agy_json_escape "$phys")"
    printf '{"trustedWorkspaces":["%s","%s"]}' "$ed" "$ep"
  else
    printf '{"trustedWorkspaces":["%s"]}' "$ed"
  fi
}

# _agy_trust_flags [dir] -> populates AGY_TRUST_FLAGS with `--settings <json>` unless disabled via
# OSRC_AGY_NO_TRUST=1.
_agy_trust_flags() {
  AGY_TRUST_FLAGS=()
  [ "${OSRC_AGY_NO_TRUST:-0}" = "1" ] && return 0
  local json; json="$(_agy_trust_settings_json "${1:-$PWD}")" || return 1
  [ -n "$json" ] || return 1
  AGY_TRUST_FLAGS=(--settings "$json")
}

# _session_agy_home_dir -> private per-session staged HOME path for interactive agy sessions.
_session_agy_home_dir() {
  printf '%s/sessions/agy-home-%s' "$OSRC_HOME" "${SESSION_NAME:-$$}"
}

# _agy_move_back <src> <dst> -> safely move a non-symlink entry created under the staged HOME back
# into the real HOME. Returns 0 only when <src> has been preserved at <dst>; returns 1 (refusing
# to delete <src>) on any conflict or write failure.
_agy_move_back() {
  local src="$1" dst="$2" parent
  [ -n "$dst" ] || return 1
  parent="$(dirname "$dst")"
  mkdir -p "$parent" 2>/dev/null || return 1
  if [ -d "$src" ] && [ ! -L "$src" ]; then
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
      mv "$src" "$dst" 2>/dev/null
      return $?
    elif [ -d "$dst" ] && [ ! -L "$dst" ]; then
      ( cd "$src" && cp -Rp . "$dst/" ) 2>/dev/null || return 1
      rm -rf "$src" 2>/dev/null
      return $?
    fi
    return 1
  fi
  [ -d "$dst" ] && [ ! -L "$dst" ] && return 1
  mv -f "$src" "$dst" 2>/dev/null
}

# _agy_harvest_dir <staged_dir> <real_dir> [skip_name] -> unlink symlinks and move any non-symlink
# entries back to <real_dir>. Never deletes a non-symlink entry that cannot be moved back.
_agy_harvest_dir() {
  local sdir="$1" rdir="$2" skip="${3:-}" kept=0 e b
  [ -d "$sdir" ] && [ ! -L "$sdir" ] || return 0
  for e in "$sdir"/.[!.]* "$sdir"/..?* "$sdir"/*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    b="$(basename "$e")"
    [ -n "$skip" ] && [ "$b" = "$skip" ] && continue
    if [ -L "$e" ]; then
      rm -f "$e" 2>/dev/null || true
    elif [ -n "$rdir" ] && _agy_move_back "$e" "$rdir/$b"; then
      :
    else
      kept=1
      printf '[outsourcerer] WARN: agy overlay cleanup refusing to delete %s (could not move back to %s)\n' "$e" "${rdir:-<no-HOME>}/$b" >&2
    fi
  done
  return "$kept"
}

# _agy_lean_home_cleanup <dir> -> harvest writes back to real HOME, delete ONLY the staged
# mcp_config.json and symlinks, and rmdir the overlay. Refuses to delete any non-symlink entry
# that cannot be moved back.
_agy_lean_home_cleanup() {
  local d="${1:-}" kept=0 real_home=""
  [ -n "$d" ] || return 0
  [ -n "${OSRC_HOME:-}" ] || return 0
  [ "$d" = "$HOME" ] && return 0
  case "$d" in
    "${OSRC_HOME%/}"/*) ;;
    *) return 0 ;;
  esac
  if [ ! -d "$d" ]; then
    rm -f "${d}.pid" 2>/dev/null || true
    return 0
  fi
  if [ -n "${HOME:-}" ] && [ -d "$HOME" ] && [ "$HOME" != "$d" ]; then
    real_home="$HOME"
  fi
  if [ -d "$d/.gemini/config" ] && [ ! -L "$d/.gemini/config" ]; then
    rm -f "$d/.gemini/config/mcp_config.json" 2>/dev/null || true
    _agy_harvest_dir "$d/.gemini/config" "${real_home:+$real_home/.gemini/config}" "" || kept=1
    rmdir "$d/.gemini/config" 2>/dev/null || kept=1
  fi
  if [ -d "$d/.gemini" ] && [ ! -L "$d/.gemini" ]; then
    _agy_harvest_dir "$d/.gemini" "${real_home:+$real_home/.gemini}" "config" || kept=1
    if [ ! -e "$d/.gemini/config" ]; then
      rmdir "$d/.gemini" 2>/dev/null || kept=1
    else
      kept=1
    fi
  fi
  _agy_harvest_dir "$d" "$real_home" ".gemini" || kept=1
  if [ ! -e "$d/.gemini" ]; then
    rmdir "$d" 2>/dev/null || kept=1
  else
    kept=1
  fi
  rm -f "${d}.pid" 2>/dev/null || true
  return "$kept"
}

# _agy_sweep_stale_homes -> clean up any leaked agy-home.* overlays left by killed processes.
_agy_sweep_stale_homes() {
  [ -n "${OSRC_HOME:-}" ] && [ -d "$OSRC_HOME" ] || return 0
  local d pf pid
  for d in "${OSRC_HOME%/}"/agy-home.*; do
    case "$d" in *.pid) continue ;; esac
    [ -d "$d" ] || continue
    pid=""
    [ -f "${d}.pid" ] && pid="$(tr -d '[:space:]' < "${d}.pid" 2>/dev/null)"
    case "$pid" in
      ''|*[!0-9]*)
        if [ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
          _agy_lean_home_cleanup "$d" 2>/dev/null || true
        fi ;;
      *)
        kill -0 "$pid" 2>/dev/null || _agy_lean_home_cleanup "$d" 2>/dev/null || true ;;
    esac
  done
  for pf in "${OSRC_HOME%/}"/agy-home.*.pid; do
    [ -f "$pf" ] || continue
    [ -d "${pf%.pid}" ] || rm -f "$pf" 2>/dev/null || true
  done
}

# _agy_cleanup_job_staged_home <job-dir> -> remove the staged HOME recorded for a supervised job.
_agy_cleanup_job_staged_home() {
  local jd="${1:-}" staged=""
  [ -n "$jd" ] && [ -f "$jd/agy-staged-home" ] || return 0
  staged="$(cat "$jd/agy-staged-home" 2>/dev/null)"
  rm -f "$jd/agy-staged-home" 2>/dev/null || true
  [ -n "$staged" ] && _agy_lean_home_cleanup "$staged" 2>/dev/null || true
}

# _agy_delegate_abort <code> -> signal-trap cleanup for headless delegate_gmnative.
_agy_delegate_abort() {
  local rc="${1:-143}"
  [ -n "${_AGY_ACTIVE_ERR:-}" ] && rm -f "$_AGY_ACTIVE_ERR" 2>/dev/null || true
  [ -z "${_AGY_ACTIVE_PROOF:-}" ] || rm -f "$_AGY_ACTIVE_PROOF" 2>/dev/null || true
  _AGY_ACTIVE_ERR=""
  if [ -n "${AGY_STAGED_HOME:-}" ]; then
    _agy_lean_home_cleanup "$AGY_STAGED_HOME" || true
    AGY_STAGED_HOME=""
  fi
  exit "$rc"
}

# _agy_write_mcp_config <dest-file> -> write the lean/filtered mcp_config.json (mode 600).
# Returns nonzero on any validation/filter error so callers fail closed.
_agy_write_mcp_config() {
  local dest="$1" old_umask
  if [ -n "${OSRC_LEAN_MCP_CONFIG:-}" ]; then
    [ -f "$OSRC_LEAN_MCP_CONFIG" ] && have jq \
      && jq -e '.mcpServers | type == "object"' "$OSRC_LEAN_MCP_CONFIG" >/dev/null 2>&1 \
      || { echo "ERROR: lean launch: invalid MCP config ($OSRC_LEAN_MCP_CONFIG)" >&2; return 1; }
    old_umask="$(umask)"; umask 077
    if ! cp "$OSRC_LEAN_MCP_CONFIG" "$dest" 2>/dev/null; then
      umask "$old_umask"
      echo "ERROR: lean launch: cannot write $dest" >&2
      return 1
    fi
    chmod 600 "$dest" 2>/dev/null || true
    umask "$old_umask"
    echo "[outsourcerer] MCP servers: lean, from OSRC_LEAN_MCP_CONFIG" >&2
    return 0
  fi

  local mspec=""
  if type _with_mcp_requested >/dev/null 2>&1 && _with_mcp_requested; then
    mspec="$(_with_mcp_names)"
  fi
  if [ -n "$mspec" ]; then
    have jq || { echo "ERROR: --with mcp=$mspec needs jq to build the filtered agy MCP config; refusing to launch with the MCP grant silently absent." >&2; return 1; }
    local src="${HOME}/.gemini/config/mcp_config.json"
    [ -f "$src" ] || { echo "ERROR: --with mcp=$mspec: no ~/.gemini/config/mcp_config.json to resolve the named server(s) from; refusing to launch with the MCP grant silently absent." >&2; return 1; }
    old_umask="$(umask)"; umask 077
    if jq -c --arg names "$mspec" '
      (.mcpServers // {}) as $all
      | {mcpServers: ($all | with_entries(select(.key as $k | ($names|split(",")|index($k)) != null)))}
    ' "$src" > "$dest" 2>/dev/null; then
      chmod 600 "$dest" 2>/dev/null || true
      umask "$old_umask"
      local _sn _miss=""
      while IFS= read -r _sn; do
        [ -n "$_sn" ] || continue
        jq -e --arg k "$_sn" '.mcpServers | has($k)' "$dest" >/dev/null 2>&1 || _miss="$_miss $_sn"
      done <<_OSRC_AGY_MCP_NAMES
$(printf '%s' "$mspec" | tr ',' '\n')
_OSRC_AGY_MCP_NAMES
      if [ -n "$_miss" ]; then
        rm -f "$dest"
        echo "ERROR: --with mcp=$mspec: server(s) not found in ~/.gemini/config/mcp_config.json:$_miss - refusing to launch with a partial MCP grant." >&2
        return 1
      fi
      echo "[outsourcerer] MCP servers: lean, only those declared with --with mcp=" >&2
      return 0
    fi
    umask "$old_umask"
    echo "ERROR: isolation setup: jq filter of ~/.gemini/config/mcp_config.json failed (--with mcp=$mspec)" >&2
    return 1
  fi

  old_umask="$(umask)"; umask 077
  if ! printf '{"mcpServers":{}}\n' > "$dest" 2>/dev/null; then
    umask "$old_umask"
    echo "ERROR: isolation setup: cannot write empty MCP config to $dest" >&2
    return 1
  fi
  chmod 600 "$dest" 2>/dev/null || true
  umask "$old_umask"
  echo "[outsourcerer] MCP servers: none (lean default). A brief that needs a connector: --with mcp=<names>, or OSRC_SESSION_MCP=full" >&2
  return 0
}

# _agy_populate_staged_home <staged-dir> -> symlink user HOME entries into <staged-dir>, keeping
# .gemini/config/mcp_config.json isolated while preserving auth, settings, skills, and tools.
_agy_populate_staged_home() {
  local staged="$1" e b
  mkdir -p "$staged/.gemini/config" || return 1
  chmod 700 "$staged" "$staged/.gemini" "$staged/.gemini/config" 2>/dev/null || true
  if [ -d "$HOME" ]; then
    for e in "$HOME"/.[!.]* "$HOME"/..?* "$HOME"/*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      b="$(basename "$e")"
      [ "$b" = ".gemini" ] && continue
      ln -s "$e" "$staged/$b" 2>/dev/null || true
    done
  fi
  if [ -d "$HOME/.gemini" ]; then
    for e in "$HOME/.gemini"/.[!.]* "$HOME/.gemini"/..?* "$HOME/.gemini"/*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      b="$(basename "$e")"
      [ "$b" = "config" ] && continue
      ln -s "$e" "$staged/.gemini/$b" 2>/dev/null || true
    done
  fi
  if [ -d "$HOME/.gemini/config" ]; then
    for e in "$HOME/.gemini/config"/.[!.]* "$HOME/.gemini/config"/..?* "$HOME/.gemini/config"/*; do
      [ -e "$e" ] || [ -L "$e" ] || continue
      b="$(basename "$e")"
      [ "$b" = "mcp_config.json" ] && continue
      ln -s "$e" "$staged/.gemini/config/$b" 2>/dev/null || true
    done
  fi
  return 0
}

# _agy_launch_prepare [headless|session] -> populates AGY_ENV_ARGS, AGY_TRUST_FLAGS, AGY_STAGED_HOME.
# Honors OSRC_SESSION_MCP=full, OSRC_AGY_USER_CONFIG=1, OSRC_LEAN_LAUNCH=1, OSRC_LEAN_MCP_CONFIG,
# and --with mcp=<names> with the same precedence as Claude's leanlaunch.sh.
_agy_launch_prepare() {
  local scope="${1:-headless}"
  AGY_ENV_ARGS=(-u GEMINI_API_KEY -u GOOGLE_API_KEY)
  AGY_TRUST_FLAGS=()
  AGY_STAGED_HOME=""
  _agy_trust_flags "$PWD" || die "agy launch: failed to build workspace trust settings"
  # A job keeps its own log: agy explains a refused tool there and nowhere else. Older builds lack the flag.
  if [ "$scope" = headless ] && [ -n "${OSRC_JOB_DIR:-}" ] && [ -d "$OSRC_JOB_DIR" ] \
    && _timeout 5 agy --help 2>/dev/null < /dev/null | grep -e --log-file > /dev/null; then
    ( umask 077; : > "$OSRC_JOB_DIR/agy.log" ) 2>/dev/null && AGY_TRUST_FLAGS+=(--log-file "$OSRC_JOB_DIR/agy.log")
  fi

  local mode="${OSRC_SESSION_MCP:-lean}"
  [ "${OSRC_AGY_USER_CONFIG:-0}" != 1 ] || mode=full
  case "$mode" in
    full)
      if [ "${OSRC_LEAN_LAUNCH:-0}" != 1 ]; then
        echo "[outsourcerer] MCP servers: full (your configured set)" >&2
        return 0
      fi
      [ "${OSRC_AGY_USER_CONFIG:-0}" != 1 ] || die "lean launch requires strict MCP isolation; unset OSRC_AGY_USER_CONFIG or OSRC_LEAN_LAUNCH"
      ;;
    lean|'') ;;
    *) die "OSRC_SESSION_MCP must be lean or full (got '${OSRC_SESSION_MCP}')" ;;
  esac

  _mkdir_private "$OSRC_HOME" 2>/dev/null || mkdir -p "$OSRC_HOME" || die "lean launch: cannot write $OSRC_HOME"
  local staged=""
  if [ "$scope" = "session" ]; then
    _mkdir_private "$OSRC_HOME/sessions" 2>/dev/null || mkdir -p "$OSRC_HOME/sessions" || die "lean launch: cannot write $OSRC_HOME/sessions"
    staged="$(_session_agy_home_dir)"
    # A live session of this name owns that HOME: the caller's has-session check refuses the start
    # right after this, so leave it intact. Rebuilding it here pulled the HOME out from under a
    # running agy, and its next keychain write raised macOS's "Keychain Not Found" dialog.
    if [ -d "$staged" ] && have tmux && tmux has-session -t "=${SESSION_NAME:-}" 2>/dev/null; then
      AGY_ENV_ARGS+=("HOME=$staged")
      return 0
    fi
    _agy_lean_home_cleanup "$staged"
    ( umask 077; mkdir -p "$staged" ) || die "lean launch: cannot create $staged"
  else
    _agy_sweep_stale_homes
    staged="$(umask 077; mktemp -d "${OSRC_HOME%/}/agy-home.XXXXXX")" || die "lean launch: cannot create staged HOME"
    # Record the pid of the shell that runs the delegate and outlives it, so a sweep from another
    # launch sees the overlay as live. The command substitution execs sh, whose parent is this shell
    # (subshells included); bash 3.2 has no BASHPID. Falls back to $$.
    local _owner; _owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"
    case "$_owner" in ''|*[!0-9]*) _owner="$$" ;; esac
    ( umask 077; printf '%s\n' "$_owner" > "${staged}.pid" ) 2>/dev/null || true
    if [ -n "${OSRC_JOB_DIR:-}" ] && [ -d "${OSRC_JOB_DIR:-}" ]; then
      printf '%s\n' "$staged" > "${OSRC_JOB_DIR}/agy-staged-home" 2>/dev/null || true
    fi
  fi

  if ! _agy_populate_staged_home "$staged" || ! _agy_write_mcp_config "$staged/.gemini/config/mcp_config.json"; then
    _agy_lean_home_cleanup "$staged"
    die "lean launch: agy MCP isolation setup failed"
  fi
  # AGY_STAGED_HOME is what the engine's EXIT trap deletes, so only a headless run (which ends with
  # this process) may set it. A session's agy outlives `session start`; its HOME is removed by
  # session stop / failed-launch cleanup (_session_registry_end), never by the starter's exit.
  [ "$scope" = "session" ] || AGY_STAGED_HOME="$staged"
  AGY_ENV_ARGS+=("HOME=$staged")
  return 0
}

# _session_launch_gm -> interactive Antigravity (agy) session launch.
# Dynamic scope: reads MODEL/MODEL_EXPLICIT from the session-start caller.
_session_launch_gm() {
  local gveh="${OSRC_GEMINI_VEHICLE:-}"
  if [ -z "$gveh" ]; then gveh=agy; elif [ "$gveh" = "gemini" ]; then
    die "gemini-cli is retired — Antigravity 'agy' replaced it. Unset OSRC_GEMINI_VEHICLE (or set it to agy); the Gemini API-key image lane is unaffected."
  fi
  have "$gveh" || die "OSRC_GEMINI_VEHICLE=$gveh but '$gveh' not on PATH"
  [ "$MODEL_EXPLICIT" = "1" ] && _session_assert_model_pinnable gemini "$gveh" --help
  SESSION_LAUNCH_ENGINE="$gveh"
  _agy_launch_prepare session
  SESSION_LAUNCH=(env "${AGY_ENV_ARGS[@]}" "$gveh" ${AGY_TRUST_FLAGS[@]+"${AGY_TRUST_FLAGS[@]}"})
  if [ "$MODEL_EXPLICIT" = "1" ]; then SESSION_LAUNCH+=(--model "$MODEL"); fi
}

# _agy_refused <job-dir> -> one sentence naming the tool agy refused, or nothing. Headless agy cannot ask
# anyone, so it refuses the tool, ends the turn without an answer and still exits 0.
_agy_refused() {
  local tool
  [ -f "$1/agy.log" ] && [ ! -L "$1/agy.log" ] || return 0
  tool="$(LC_ALL=C sed -n 's/.*soft-denying tool confirmation "\([A-Za-z0-9_.-]\{1,64\}\)".*/\1/p' "$1/agy.log" 2>/dev/null | tail -n 1)"
  [ -z "$tool" ] || printf 'Gemini asked to use %s, was refused and stopped without an answer. Keep it to files in its folder, or paste what it needs into the brief.\n' "$tool"
}

# How long `agy -p` waits for its answer. Someone at a terminal gets five minutes; a supervised job has its own
# watchdog and long reviews need more, so it gets thirty.
_agy_print_wait() {
  if [ -n "${OSRC_AGY_PRINT_TIMEOUT:-}" ]; then printf '%s\n' "$OSRC_AGY_PRINT_TIMEOUT"
  elif [ -n "${OSRC_JOB_DIR:-}" ]; then printf '30m\n'
  else printf '5m\n'; fi
}
