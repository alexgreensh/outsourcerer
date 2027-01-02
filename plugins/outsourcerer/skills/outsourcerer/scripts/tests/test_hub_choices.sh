#!/usr/bin/env bash
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
cd "$(dirname "$0")"
HOME="$(mktemp -d "${TMPDIR%/}/hub-choices.XXXXXX")"
trap 'rm -rf "$HOME"' EXIT
export HOME OSRC_HOME="$HOME"
python3 -I -B hub_choices_server.py
python3 -I -B hub_choices_recovery.py
node hub_choices_dom.js
python3 -I -B hub_choices_live.py
