#!/usr/bin/env bash
# lib/tmp_sweep.sh -- remove per-run temp files whose run is gone. Each run deletes its own at exit; one
# that was killed outright cannot. These files can hold credentials (an MCP server's env, an auth header).

# _osrc_tmp_sweep -> drop $OSRC_HOME/with-mcp-<pid>.json and .hdr.<pid>.* when no process has that pid.
# An `exec`ed agent keeps its launcher's pid, so a config still in use is never touched.
_osrc_tmp_sweep() {
  local f p
  [ -n "${OSRC_HOME:-}" ] || return 0
  for f in "$OSRC_HOME"/with-mcp-*.json "$OSRC_HOME"/.hdr.*; do
    [ -f "$f" ] || [ -L "$f" ] || continue
    p="${f##*/}"
    case "$p" in with-mcp-*) p="${p#with-mcp-}"; p="${p%.json}" ;; *) p="${p#.hdr.}"; p="${p%%.*}" ;; esac
    case "$p" in ''|*[!0-9]*) continue ;; esac
    _devin_pid_gone "$p" && rm -f "$f" 2>/dev/null
  done
  return 0
}
