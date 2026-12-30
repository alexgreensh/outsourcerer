#!/usr/bin/env bash
# Mission Control's plan tanks and folds (lib/hub-assets/hub-plans.js, hub-queue.js) and the one agent count.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; A="$HERE/../lib/hub-assets"
export HOME="$(mktemp -d "${TMPDIR%/}/.test-hub-tanks.XXXXXX")"; trap 'rm -rf "$HOME"' EXIT
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
rc=0; node "$HERE/hub_tanks.js" "$A" || rc=1
node "$HERE/hub_rv_dom.js" "$HERE/../lib" agents || rc=1
exit "$rc"
