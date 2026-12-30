#!/usr/bin/env bash
# sealed-run-requires: network
# Loopback only. The Python suite substitutes the browser before dispatch.
set -eu
here="$(cd "$(dirname "$0")" && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
work="$(mktemp -d "${TMPDIR%/}/drive-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" OSRC_HOME="$work/state" TMPDIR="$work"
mkdir -p "$HOME" "$OSRC_HOME"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE TMUX OUTSOURCERER_TMUX OSRC_LANE
python3 -I -B "$here/drive_offline.py"
