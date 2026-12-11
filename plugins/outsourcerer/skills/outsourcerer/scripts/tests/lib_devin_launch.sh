# lib_devin_launch.sh: drives the REAL headless Devin launch (_osrc_dv_job, lib/devin-mcp.sh ->
# lib/task-perm.sh) against a stub `devin` that records its argv and writes known stdout/stderr.
# Sourced by tests; the source-text anchors in those tests prove where the call lives, this proves
# what it does.
# dv_launch_probe <scratch-dir> <src> <OSRC_SESSION_MCP> -> writes <dir>/argv (one arg per line),
# <dir>/errf (the captured stderr file), <dir>/stderr (what still reached the terminal), <dir>/rc.
dv_launch_probe() {
  local d="$1" src="$2" mode="$3"
  mkdir -p "$d/bin" "$d/home" "$d/osrc"
  cat > "$d/bin/devin" <<'STUB'
#!/bin/bash
for a in "$@"; do printf '%s\n' "$a"; done > "$DV_PROBE_DIR/argv"
echo "stub stdout"
echo "Error: stub stderr line" >&2
exit 7
STUB
  chmod +x "$d/bin/devin"
  : > "$d/errf"
  ( export HOME="$d/home" OSRC_HOME="$d/osrc" PATH="$d/bin:$PATH" DV_PROBE_DIR="$d" OSRC_SESSION_MCP="$mode"
    set --; OSRC_SOURCED=1; . "$src" >/dev/null 2>&1
    MODEL="swe-2-high"; _OSRC_TASK_SHAPE=""
    _osrc_dv_job "$d/errf" accept-edits --sandbox --sandbox-dir "$d/home" -- "the prompt" >"$d/stdout" 2>"$d/stderr"
    echo $? > "$d/rc" )
}
# The argv the pre-lib inline call produced for the same inputs (outsourcerer.sh before the lean
# MCP move): devin --model "$MODEL" --permission-mode "$perm" ${sbx} --respect-workspace-trust false -p "$prompt".
dv_launch_expected() { printf '%s\n' --model swe-2-high --permission-mode accept-edits --sandbox --sandbox-dir "$1" --respect-workspace-trust false -p "the prompt"; }
