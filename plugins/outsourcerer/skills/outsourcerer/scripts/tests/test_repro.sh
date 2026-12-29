#!/usr/bin/env bash
# A local git fixture, fake issue reader, worker and browser. No network or model calls.
set -eu
here="$(cd "$(dirname "$0")" && pwd -P)"
. "$here/lib_scratch.sh"
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_COMMON_DIR TMUX OUTSOURCERER_TMUX OSRC_LANE
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
export GIT_AUTHOR_NAME=Tester GIT_COMMITTER_NAME=Tester
export GIT_AUTHOR_EMAIL=tester@example.invalid GIT_COMMITTER_EMAIL=tester@example.invalid
python3 -I -B "$here/repro_offline.py"
