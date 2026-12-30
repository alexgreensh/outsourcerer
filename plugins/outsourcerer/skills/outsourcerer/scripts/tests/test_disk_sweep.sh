#!/usr/bin/env bash
# Each destructive case is confined to the fresh physical scratch root.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -euo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d "${TMPDIR%/}/osrc-sweep.XXXXXX")"
cd -P "$scratch"
export HOME="$PWD/home" OSRC_HOME="$PWD/osrc"
mkdir -m 700 "$HOME" "$OSRC_HOME"
[ "$(cd "$OSRC_HOME" && pwd -P)" = "$PWD/osrc" ] && [ "$(cd "$HOME" && pwd -P)" = "$PWD/home" ] || exit 1
_OSRC_FACTORY_DIR="$scripts"
. "$scripts/lib/disk_sweep.sh"
if python3 -I -c 'import os,sys; sys.exit(os.name != "nt")'; then
  grep -q 'Dry run. Disk sweep is off' <<<"$(_osrc_disk_dispatch sweep)"
  echo "SKIP: descriptor-relative removal unavailable on Windows"
  exit 0
fi
grep -q 'Dry run. Disk sweep is own' <<<"$(_osrc_disk_dispatch sweep)"
if _osrc_disk_dispatch sweep on </dev/null || _osrc_disk_dispatch sweep _tick; then
  echo "FAIL: accepted unattended opt-in or private tick" >&2
  exit 1
fi
_osrc_disk_dispatch sweep off
grep -q 'Dry run. Disk sweep is off' <<<"$(_osrc_disk_dispatch sweep)"
(
  set +eu
  OSRC_SOURCED=1 . "$scripts/outsourcerer.sh" || exit 1
  _osrc_disk_heartbeat() { :; }
  _osrc_cleanup_items() { echo "partial list"; sleep 30; }
  du() { sleep 30; }
  start=$SECONDS
  report="$(_osrc_disk_dispatch status)" || exit 1
  [ $(( SECONDS - start )) -le 10 ] && [[ "$report" == *"reclaimable folders unavailable"* ]] &&
    [[ "$report" == *"top under OSRC_HOME unavailable"* ]] && [[ "$report" != *"partial list"* ]] ||
    { echo "FAIL: incomplete disk status: $report"; exit 1; }
)
python3 -I "$scripts/tests/disk_sweep_cases.py" "$PWD"
