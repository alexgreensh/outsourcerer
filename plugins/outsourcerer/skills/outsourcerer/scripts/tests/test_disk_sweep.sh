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
grep -q 'Dry run. Disk sweep is off' <<<"$(_osrc_disk_dispatch sweep)"
if _osrc_disk_dispatch sweep on </dev/null || _osrc_disk_dispatch sweep _tick; then
  echo "FAIL: accepted unattended opt-in or private tick" >&2
  exit 1
fi
_osrc_disk_dispatch sweep off
python3 -I "$scripts/tests/disk_sweep_cases.py" "$PWD"
