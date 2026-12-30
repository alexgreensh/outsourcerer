#!/usr/bin/env bash
# lib/tmp_sweep.sh -- remove per-run temp files whose run is gone. Each run deletes its own at exit; one
# that was killed outright cannot. These files can hold credentials (an MCP server's env, an auth header).

# Only sweep recognized scratch names when the owner is provably gone.
# An `exec`ed agent keeps its launcher's pid, so a config still in use is never touched.
_osrc_tmp_sweep() {
  local f p
  [ -n "${OSRC_HOME:-}" ] || return 0
  for f in "$OSRC_HOME"/with-mcp-*.json "$OSRC_HOME"/.hdr.* "$OSRC_HOME"/.bound.*.* \
      "$OSRC_HOME"/.{ccnative,claudex}.*.json "$OSRC_HOME"/.{lerr,dverr,fbcap,failover.signal,mode,rl.tmp}.* \
      "$OSRC_HOME"/.par-{lim,res,cat,bill,hist}.* "$OSRC_HOME"/.lane-probe.*.*.out; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    p="${f##*/}"
    case "$p" in
      with-mcp-*) p="${p#with-mcp-}"; p="${p%.json}" ;;
      .hdr.*) p="${p#.hdr.}"; p="${p%%.*}" ;;
      .bound.*) [[ "$p" =~ ^\.bound\.([0-9]+)\.[[:alnum:]]{6}(\.expired)?$ ]] || continue; p="${BASH_REMATCH[1]}" ;;
      .ccnative.*|.claudex.*) p="${p%.json}"; p="${p#.*.}" ;;
      .fbcap.*) p="${p#.fbcap.}"; p="${p%.rc}" ;;
      .failover.signal.*) p="${p#.failover.signal.}" ;;
      .rl.tmp.*) p="${p#.rl.tmp.}" ;;
      .lane-probe.*) [[ "$p" =~ ^\.lane-probe\.[a-zA-Z0-9_-]+\.([0-9]+)\.out$ ]] || continue; p="${BASH_REMATCH[1]}" ;;
      *) p="${p#.*.}" ;;
    esac
    case "$p" in ''|*[!0-9]*) continue ;; esac
    _devin_pid_gone "$p" && rm -f "$f" 2>/dev/null
  done
  return 0
}
