#!/usr/bin/env bash
# Mission Control's plan tanks and folds (lib/hub-assets/hub-plans.js, hub-queue.js) and the one agent count.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; A="$HERE/../lib/hub-assets"
export HOME="$(mktemp -d "${TMPDIR%/}/.test-hub-tanks.XXXXXX")"; trap 'rm -rf "$HOME"' EXIT
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
rc=0; node "$HERE/hub_tanks.js" "$A" || rc=1
# Home shows sessionsNow, the count. liveLanes is 0 or 1 and read "1 agent working" beside six sessions.
line="$(grep -m1 'const agents = (p) =>' "$A/hub-home.js")"
got="$(node -e "const liveLanes=(p)=>p.lanes||[]; $line
console.log([agents({liveLanes:1,sessionsNow:6}),agents({liveLanes:1,sessionsNow:0}),agents({liveLanes:1}),agents({status:'shipped',sessionsNow:4})].join())")"
if [ "$got" = "6,0,1,0" ]; then echo "PASS: Home counts agents from the same number as the project page"; else echo "FAIL: agent count: $got"; rc=1; fi
exit "$rc"
