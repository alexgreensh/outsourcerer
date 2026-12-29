# lib/devin-mcp.sh: Devin jobs stop leaking MCP servers (D8).
#
# Every `devin -p` starts every MCP server it can find under $HOME, and those servers outlive the
# run as ppid-1 orphans (hundreds of WhatsApp servers on one box). So each job gets a lean HOME:
# 1. Lean config HOME per Devin job: a private HOME overlay that symlinks the real HOME (auth,
#    skills, git config, tools all still work) but shadows every file devin reads MCP servers from.
#    The job gets only the servers it declares (`--with mcp=a,b`), none by default.
#    `OSRC_SESSION_MCP=full` keeps today's behaviour (no overlay).
# Not here yet: reaping children a job leaves running (see research/mcp-reap.md).

# Files (relative to HOME) the installed devin reads MCP servers from. Checked against devin
# 3000.17.16 with `HOME=<probe> devin mcp list`: each of these produced a server; .gemini/*,
# .vscode/mcp.json, .kiro and Claude Desktop's config did not. OSRC_DEVIN_MCP_SOURCES (newline or
# space separated) replaces the list when a future devin reads more.
_DV_MCP_SOURCES_DEFAULT=".config/devin/mcp_config.json
.config/devin/config.json
.codeium/windsurf/mcp_config.json
.config/opencode/opencode.json
.config/opencode/opencode.jsonc
.cursor/mcp.json
.claude.json
.claude/settings.json
.mcp.json"
DV_STAGED_HOME=""

_dv_mcp_sources() { printf '%s\n' "${OSRC_DEVIN_MCP_SOURCES:-$_DV_MCP_SOURCES_DEFAULT}" | tr ' ' '\n' | grep -v '^$'; }
# _dv_in_list <item> <newline-list> -> rc0 when item is a whole line of the list (no pipe into grep -q).
_dv_in_list() { case "
$2
" in *"
$1
"*) return 0 ;; esac; return 1; }
_dv_jobs_dir() { printf '%s/dv-jobs' "${OSRC_HOME%/}"; }

# _dv_mcp_mode -> sets DV_MCP_MODE=lean|full; dies on an unknown value. Never call it in $(...):
# die there would end only the subshell and the job would launch anyway.
_dv_mcp_mode() {
  case "${OSRC_SESSION_MCP:-lean}" in
    full) DV_MCP_MODE=full ;;
    lean|'') DV_MCP_MODE=lean ;;
    *) die "OSRC_SESSION_MCP must be lean or full (got '${OSRC_SESSION_MCP}')" ;;
  esac
}

# _dv_overlay_populate <real-dir> <staged-dir> <hidden-relpaths> -> symlink every entry of real-dir
# into staged-dir except the hidden ones; a dir that leads to a hidden path is materialized and
# populated the same way, one level down.
_dv_overlay_populate() {
  local real="$1" staged="$2" hidden="$3" e b sub
  mkdir -p "$staged" || return 1
  chmod 700 "$staged" 2>/dev/null || true
  [ -d "$real" ] || return 0
  for e in "$real"/.[!.]* "$real"/..?* "$real"/*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    b="$(basename "$e")"
    _dv_in_list "$b" "$hidden" && continue
    sub="$(printf '%s\n' "$hidden" | sed -n "s#^$(printf '%s' "$b" | sed 's/[.[\*^$#]/\\&/g')/##p")"
    if [ -n "$sub" ] && [ -d "$e" ]; then
      _dv_overlay_populate "$e" "$staged/$b" "$sub" || return 1
    else
      ln -s "$e" "$staged/$b" 2>/dev/null || true
    fi
  done
}

# _dv_strip_mcp <src> <dest> -> copy a JSON config without any MCP server table (mode 600).
# A file jq cannot parse is left out entirely: a missing config beats a leaking one.
_dv_strip_mcp() {
  local src="$1" dest="$2"
  [ -f "$src" ] || return 0
  have jq || return 0
  ( umask 077; jq 'if type == "object" then del(.mcpServers, .mcp)
      | (if (.projects | type) == "object" then .projects |= map_values(if type == "object" then del(.mcpServers) else . end) else . end)
      else . end' "$src" > "$dest" 2>/dev/null ) || rm -f "$dest"
}

# _dv_declared_mcp <dest> <names> -> write {"mcpServers":{...}} holding exactly the named servers,
# resolved from the real HOME's sources (devin's own config wins on a name clash). Fails loud when
# any name does not resolve: a delegate must never run with a grant silently absent.
_dv_declared_mcp() {
  local dest="$1" names="$2" rel f files=() miss="" n
  have jq || { echo "ERROR: --with mcp=$names needs jq to build the Devin job's MCP config; refusing to launch with the grant silently absent." >&2; return 1; }
  while IFS= read -r rel; do
    case "$rel" in *opencode*) continue ;; esac   # opencode's table has a different shape
    f="$HOME/$rel"; [ -f "$f" ] && jq -e 'type == "object"' "$f" >/dev/null 2>&1 && files=("$f" ${files[@]+"${files[@]}"})
  done < <(_dv_mcp_sources)
  ( umask 077; jq -s --arg names "$names" '
      ($names | split(",") | map(gsub("^\\s+|\\s+$"; ""))) as $want
      | {mcpServers: (reduce .[] as $c ({}; . + (($c.mcpServers // {}) | with_entries(select(.key as $k | $want | index($k) != null))))) }
    ' ${files[@]+"${files[@]}"} </dev/null > "$dest" 2>/dev/null ) || { rm -f "$dest"; echo "ERROR: --with mcp=$names: could not build the Devin job's MCP config" >&2; return 1; }
  while IFS= read -r n; do
    n="$(printf '%s' "$n" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"; [ -n "$n" ] || continue
    jq -e --arg k "$n" '.mcpServers | has($k)' "$dest" >/dev/null 2>&1 || miss="$miss $n"
  done < <(printf '%s\n' "$names" | tr ',' '\n')
  if [ -n "$miss" ]; then
    rm -f "$dest"
    echo "ERROR: --with mcp=$names: server(s) not found in any Devin MCP source under ~ (~/.config/devin/mcp_config.json, ~/.codeium/windsurf, ~/.cursor, ~/.claude.json, ...):$miss. Refusing to launch with a partial MCP grant." >&2
    return 1
  fi
}

# _dv_lean_home_build -> sets DV_STAGED_HOME to a fresh overlay under $OSRC_HOME (rc!=0 on failure,
# nothing left behind). Prints which MCP set the job gets.
_dv_lean_home_build() {
  DV_STAGED_HOME=""
  local hidden staged rel names=""
  hidden="$(_dv_mcp_sources)"
  mkdir -p "$(_dv_jobs_dir)" 2>/dev/null || return 1
  staged="$(umask 077; mktemp -d "$(_dv_jobs_dir)/home.XXXXXX")" || return 1
  # Own it before populating: a sibling launch's sweep treats a pid-less overlay as dead.
  _dv_job_register "$staged"
  if ! _dv_overlay_populate "$HOME" "$staged" "$hidden"; then _dv_lean_home_cleanup "$staged"; rm -f "$staged.pid"; return 1; fi
  while IFS= read -r rel; do
    mkdir -p "$(dirname "$staged/$rel")" 2>/dev/null
    [ "$rel" = ".config/devin/mcp_config.json" ] && continue
    _dv_strip_mcp "$HOME/$rel" "$staged/$rel"
    [ -f "$staged/$rel" ] && printf '%s\t%s\n' "$rel" "$(cksum < "$staged/$rel")" >> "$staged.manifest"
  done <<_DV_SRC
$hidden
_DV_SRC
  if type _with_mcp_requested >/dev/null 2>&1 && _with_mcp_requested; then names="$(_with_mcp_names)"; fi
  if [ -n "$names" ]; then
    _dv_declared_mcp "$staged/.config/devin/mcp_config.json" "$names" || { _dv_lean_home_cleanup "$staged"; rm -f "$staged.pid"; return 1; }
    echo "[outsourcerer] Devin MCP servers: lean, only those declared with --with mcp=$names" >&2
  else
    ( umask 077; printf '{"mcpServers":{}}\n' > "$staged/.config/devin/mcp_config.json" ) || { _dv_lean_home_cleanup "$staged"; rm -f "$staged.pid"; return 1; }
    echo "[outsourcerer] Devin MCP servers: none (lean default). A task that needs one: --with mcp=<names>, or OSRC_SESSION_MCP=full" >&2
  fi
  DV_STAGED_HOME="$staged"
}

# Harvest rules (torture H12): the overlay's <home>.pid is written before populate, so its mtime is
# the job's start. A job write goes back only onto a real path nobody changed since then; a symlink
# in the real HOME is written through, never replaced; a stripped config the job changed (Devin's
# token refresh) is merged back with the real file's MCP tables. Anything else is a conflict: the
# job's version moves to $OSRC_HOME/dv-jobs/kept/<home>/<relpath> and is reported, never dropped.

# _dv_changed_since_start <real-path> <overlay-root> -> rc0 when <real-path> (or a symlink's target)
# was modified after the job started, or when the start is unknown (no pid file: assume changed).
_dv_changed_since_start() {
  [ -f "$2.pid" ] || return 0
  [ -n "$(find -H "$1" -prune -newer "$2.pid" 2>/dev/null)" ]
}

# A sibling sweep can win between the glob, the move and the fallback.
# Treat a failed lookup under an unsearchable directory as inconclusive.
_dv_gone() {
  local path="$1"
  [ ! -e "$path" ] && [ ! -L "$path" ] || return 1
  while [[ "$path" == */* ]]; do
    path="${path%/*}"
    if [ -e "$path" ] || [ -L "$path" ]; then
      [ -d "$path" ] && [ -x "$path" ]; return
    fi
  done
  return 1
}

_dv_harvest_warn() {
  if [ "$1" = parked ]; then
    printf '[outsourcerer] WARN: Devin job left ~/%s alone (%s); the job'"'"'s version is at %s\n' "$2" "$3" "$4" >&2
  else
    printf '[outsourcerer] WARN: Devin overlay cleanup kept %s (%s; could not park it)\n' "$2" "$3" >&2
  fi
  return 1
}

# _dv_keep <staged-entry> <overlay-root> <why> -> rc1 only for a real or unresolved conflict.
_dv_keep() {
  local e="$1" root="$2" rel dest
  _dv_gone "$e" && return 0
  rel="${e#"$root"/}"; dest="$(_dv_jobs_dir)/kept/$(basename "$root")/$rel"
  if mkdir -p "$(dirname "$dest")" 2>/dev/null && [ ! -e "$dest" ] && [ ! -L "$dest" ] &&
     mv -n "$e" "$dest" 2>/dev/null && _dv_gone "$e"; then
    _dv_harvest_warn parked "$rel" "$3" "$dest"; return
  fi
  _dv_gone "$e" || _dv_harvest_warn retained "$e" "$3"
}

# _dv_put <src-file> <dst> -> replace dst with src's content; a symlink dst is written through.
_dv_put() {
  if [ -L "$2" ]; then cat < "$1" > "$2" && rm -f "$1"; else mv -f "$1" "$2"; fi
}

# _dv_harvest_file <staged-file> <real-path> <overlay-root>
_dv_harvest_file() {
  local e="$1" dst="$2" root="$3"
  if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
    mkdir -p "$(dirname "$dst")" 2>/dev/null && mv -n "$e" "$dst" 2>/dev/null && _dv_gone "$e" && return 0
    _dv_keep "$e" "$root" "could not move it back"; return
  fi
  [ -f "$dst" ] || { _dv_keep "$e" "$root" "the real path is not a regular file"; return; }
  _dv_changed_since_start "$dst" "$root" && { _dv_keep "$e" "$root" "it changed in your HOME while the job ran"; return; }
  _dv_put "$e" "$dst" 2>/dev/null || _dv_keep "$e" "$root" "write-back failed"
}

# _dv_harvest_shadow <staged-shadow> <real-path> <overlay-root> -> our generated MCP list is dropped;
# a stripped copy the job left as built is dropped; a changed one is merged back.
_dv_harvest_shadow() {
  local e="$1" dst="$2" root="$3" rel sum tmp
  rel="${e#"$root"/}"
  [ "$rel" = ".config/devin/mcp_config.json" ] && { rm -f "$e"; return 0; }
  sum="$(cksum 2>/dev/null < "$e")" || { _dv_gone "$e" && return 0; }
  if [ -n "$sum" ] && [ -f "$root.manifest" ] && grep -qxF "$rel	$sum" "$root.manifest"; then rm -f "$e"; return 0; fi
  [ -e "$dst" ] || [ -L "$dst" ] || { _dv_harvest_file "$e" "$dst" "$root"; return; }
  [ -f "$dst" ] || { _dv_keep "$e" "$root" "the real path is not a regular file"; return; }
  _dv_changed_since_start "$dst" "$root" && { _dv_keep "$e" "$root" "it changed in your HOME while the job ran"; return; }
  tmp="$e.osrc-merge"
  if have jq && ( umask 077; jq -s '.[0] as $j | .[1] as $r
      | if ($j | type) != "object" or ($r | type) != "object" then error("not objects") else . end
      | reduce ("mcpServers", "mcp") as $k ($j | del(.mcpServers, .mcp); if ($r | has($k)) then .[$k] = $r[$k] else . end)
      | if ($r.projects | type) == "object" then
          reduce ($r.projects | to_entries[] | select((.value | type) == "object" and (.value | has("mcpServers")))) as $p (.;
            if (.projects[$p.key] | type) == "object" then .projects[$p.key].mcpServers = $p.value.mcpServers else . end)
        else . end' "$e" "$dst" > "$tmp" 2>/dev/null ); then
    rm -f "$e"; _dv_put "$tmp" "$dst" 2>/dev/null && return 0
    mv "$tmp" "$e" 2>/dev/null
  fi
  rm -f "$tmp"; _dv_keep "$e" "$root" "could not merge it with your copy"
}

# _dv_overlay_harvest <staged-dir> <real-dir> <shadowed-relpaths> [overlay-root] -> remove our
# symlinks, hand job writes back by the rules above, rmdir. rc1 if anything was parked or kept.
_dv_overlay_harvest() {
  local sdir="$1" rdir="$2" shadow="$3" root="${4:-$1}" e b kept=0 sub
  [ -d "$sdir" ] && [ ! -L "$sdir" ] || return 0
  for e in "$sdir"/.[!.]* "$sdir"/..?* "$sdir"/*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    b="$(basename "$e")"
    if [ -L "$e" ]; then rm -f "$e"; continue; fi
    if _dv_in_list "$b" "$shadow" && [ -f "$e" ]; then _dv_harvest_shadow "$e" "$rdir/$b" "$root" || kept=1; continue; fi
    sub="$(printf '%s\n' "$shadow" | sed -n "s#^$(printf '%s' "$b" | sed 's/[.[\*^$#]/\\&/g')/##p")"
    if [ -n "$sub" ] && [ -d "$e" ]; then
      _dv_overlay_harvest "$e" "$rdir/$b" "$sub" "$root" || kept=1
      continue
    fi
    if [ -f "$e" ]; then _dv_harvest_file "$e" "$rdir/$b" "$root" || kept=1; continue; fi
    if type _agy_move_back >/dev/null 2>&1 && [ -n "$rdir" ] && _agy_move_back "$e" "$rdir/$b"; then :; else
      _dv_keep "$e" "$root" "could not move it back" || kept=1
    fi
  done
  rmdir "$sdir" 2>/dev/null || _dv_gone "$sdir" || kept=1
  return "$kept"
}

# _dv_lean_home_cleanup <dir> -> only ever acts on an overlay under $OSRC_HOME/dv-jobs.
_dv_lean_home_cleanup() {
  local d="${1:-}"
  [ -n "$d" ] && [ -n "${OSRC_HOME:-}" ] && [ "$d" != "$HOME" ] || return 0
  case "$d" in "$(_dv_jobs_dir)"/home.*) ;; *) return 0 ;; esac
  local rc=0
  _dv_overlay_harvest "$d" "$HOME" "$(_dv_mcp_sources)" || rc=1
  rm -f "$d.manifest"
  return "$rc"
}

# _dv_job_register <staged-home> -> <staged-home>.pid holds the pid of the shell that outlives devin,
# so a sweep from a later launch can tell a live overlay from one a killed job left behind.
_dv_job_register() {
  local owner; owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"; case "$owner" in ''|*[!0-9]*) owner="$$" ;; esac
  ( umask 077; printf '%s\n' "$owner" > "$1.pid" ) 2>/dev/null || true
}

# _dv_sweep_dead_homes -> clean overlays whose owner process is gone (a killed job never reached
# its own cleanup).
_dv_sweep_dead_homes() {
  local d owner
  for d in "$(_dv_jobs_dir)"/home.*; do
    case "$d" in *.pid) continue ;; esac
    [ -d "$d" ] || continue
    owner="$(cat "$d.pid" 2>/dev/null)"
    case "$owner" in
      ''|*[!0-9]*) # no owner yet: a launch between mktemp and register; only an old one is dead
        [ -n "$(find "$d" -maxdepth 0 -mmin -"${OSRC_DV_SWEEP_GRACE_MIN:-10}" 2>/dev/null)" ] && continue ;;
      *) kill -0 "$owner" 2>/dev/null && continue ;;
    esac
    _dv_lean_home_cleanup "$d" || true; rm -f "$d.pid"
  done
}

# _osrc_dv_job <stderr-file> <perm> <sandbox-flags...> -- <prompt>
# The headless Devin job, run on a lean MCP HOME (OSRC_SESSION_MCP=full: the real HOME).
_osrc_dv_job() {
  local rc=0 DV_MCP_MODE=""
  # Also reached by in-engine retries that bypass the route loop.
  _swarm_record_route "${MODEL:-}" || true
  _dv_mcp_mode
  DV_STAGED_HOME=""
  if [ "$DV_MCP_MODE" = lean ]; then
    _dv_sweep_dead_homes
    _dv_lean_home_build || die "Devin MCP isolation setup failed; refusing to launch with every configured MCP server (OSRC_SESSION_MCP=full opts in to that)"
  else
    echo "[outsourcerer] Devin MCP servers: full (your configured set, OSRC_SESSION_MCP=full)" >&2
  fi
  (
    [ -n "$DV_STAGED_HOME" ] && export HOME="$DV_STAGED_HOME"
    if declare -F _osrc_dv_headless >/dev/null; then
      _osrc_dv_headless "$@"
    else
      local errf="$1" perm="$2"; shift 2; local sbx=()
      while [ $# -gt 0 ] && [ "$1" != -- ]; do sbx+=("$1"); shift; done; [ "${1:-}" = -- ] && shift
      _run_tee_stderr "$errf" _keycard_exec devin devin --model "$MODEL" --permission-mode "$perm" ${sbx[@]+"${sbx[@]}"} --respect-workspace-trust false -p "${1:-}" </dev/null
    fi
  ) || rc=$?
  if [ -n "$DV_STAGED_HOME" ]; then _dv_lean_home_cleanup "$DV_STAGED_HOME" || true; rm -f "$DV_STAGED_HOME.pid"; fi
  DV_STAGED_HOME=""
  return "$rc"
}
