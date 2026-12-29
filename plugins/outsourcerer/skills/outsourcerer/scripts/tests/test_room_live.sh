#!/usr/bin/env bash
# Offline only. Separate state homes, no GUI or model credentials.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
if ! command -v node >/dev/null 2>&1 || ! node -e 'process.exit(+process.versions.node.split(".")[0] >= 22 ? 0 : 1)'; then
  echo 'SKIP: live rooms require Node.js 22 or later.'
  exit 0
fi
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
ROOT="$(mktemp -d "${TMPDIR%/}/.test-room.XXXXXXXX")"
export HOME="$ROOT" OSRC_HOME="$ROOT/one" OSRC_MODELS_AUTO_REFRESH=0 OSRC_NOTIFY=0
export OSRC_CODEX_MODELS_CACHE="$ROOT/no-cache"
room() { bash "$HERE/../outsourcerer.sh" room "$@"; }
cleanup() {
  if [ -f "$ROOT/started" ]; then room close demo >/dev/null 2>&1 || true; fi
  rm -rf "$ROOT"
}
trap cleanup EXIT
node "$HERE/room_live.mjs" "$ROOT"
touch "$ROOT/started"
one="$(room open demo --as ash --no-open)"
case "$one" in http://127.0.0.1:*/#*) ;; *) echo 'FAIL: expected private page link'; exit 1 ;; esac
link="$(room invite)"
two="$(OSRC_HOME="$ROOT/two" room join "$link" --as sky --no-open)"
case "$two" in http://127.0.0.1:*/#*) ;; *) echo 'FAIL: expected second page link'; exit 1 ;; esac
[ "$one" != "$two" ]
[ "$(OSRC_HOME="$ROOT/two" room ls)" = 'demo as sky' ]
if room forget >/dev/null 2>&1; then exit 1; fi
if room forget demo extra >/dev/null 2>&1; then exit 1; fi
if refusal="$(room forget demo 2>&1)"; then echo 'FAIL: forgot a live room'; exit 1; fi
case "$refusal" in *'use room close demo'*) ;; *) echo 'FAIL: missing close advice'; exit 1 ;; esac
[ "$(room ls)" = 'demo as ash (owner)' ]
node - "$ROOT"/{one,two}/rooms/*.json <<'NODE'
const assert = require('node:assert/strict')
const [owner, guest] = process.argv.slice(2).map(file => JSON.parse(require('node:fs').readFileSync(file)))
assert.ok(Number.isInteger(owner.hostPid) && owner.hostPid > 0)
assert.equal(owner.hostPid, guest.hostPid)
process.kill(owner.hostPid, 0)
NODE
echo 'PASS: forget requires one name, protects the live room and records the host PID for both members'
if OSRC_HOME="$ROOT/two" room close >/dev/null 2>&1; then exit 1; fi
if room listen --agent arbitrary --share "$ROOT" >/dev/null 2>&1; then exit 1; fi
OSRC_HOME="$ROOT/two" room leave
room close
for record in "$ROOT"/{one,two}/rooms/*.json*; do
  if [ -e "$record" ]; then echo 'FAIL: ended room retained credentials'; exit 1; fi
done
[ "$(room ls)" = 'No live rooms.' ]
echo 'PASS: CLI, two homes, owner controls, refusal and shutdown'
