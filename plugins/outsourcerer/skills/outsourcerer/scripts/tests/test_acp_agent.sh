#!/usr/bin/env bash
# Scripted ACP client with an isolated fake job engine.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -eu
exec python3 -I "$(dirname "$0")/acp_client.py"
