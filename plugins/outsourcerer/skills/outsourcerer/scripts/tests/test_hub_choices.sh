#!/usr/bin/env bash
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
cd "$(dirname "$0")"
scratch="$(mktemp -d "${TMPDIR%/}/hub-choices.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch" OSRC_HOME="$scratch"
# Cards show state with a tint and a label, never with a thick stripe down one side.
# (.node::before is the arrow between steps: a triangle drawn with borders.)
stripes="$(grep -nE 'border-(left|right|inline-start|inline-end): *([3-9]|[1-9][0-9])' ../lib/hub.html ../lib/hub-assets/*.css | grep -vF '.node::before' || true)"
[ -z "$stripes" ] || { printf 'FAIL side stripe:\n%s\n' "$stripes"; exit 1; }
python3 -I -B hub_choices_server.py
python3 -I -B hub_choices_recovery.py
node hub_choices_dom.js
python3 -I -B hub_choices_live.py
