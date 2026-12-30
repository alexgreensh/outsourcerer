#!/usr/bin/env bash
# hub-limits.sh — `hub limits`: only the plans card, without rebuilding every project.
# A full `hub export` takes 10-30 s on a busy machine, so plans read through it moved about once a
# minute. `hub serve` calls this every OSRC_HUB_LIMITS_SECS (15) while a tab is watching and splices
# the rows into the served document. Probes still refresh on their own clocks (lib/plan-probe.sh);
# this only serves what they last read, kicking a detached refresh when a reading has aged out.
# Sourced by outsourcerer.sh; defines functions only.

cmd_hub_limits() {
  have jq || die "hub limits: jq is required"
  local limits
  if type _osrc_hub_limits_cached >/dev/null 2>&1; then limits="$(_osrc_hub_limits_cached)"; else limits="$(_osrc_hub_limits 2>/dev/null)"; fi
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"$limits" || limits='[]'
  type _osrc_hub_limits_fresh >/dev/null 2>&1 && limits="$(_osrc_hub_limits_fresh <<<"$limits")"
  jq -cn --argjson now "$(date +%s)" --argjson ls "$limits" '{generated_at: $now, limits: $ls}' \
    | python3 -I -B "$(dirname "${BASH_SOURCE[0]}")/hub_facts.py" "$OSRC_HOME"
}
