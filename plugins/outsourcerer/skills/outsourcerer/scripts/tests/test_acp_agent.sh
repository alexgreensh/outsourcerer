#!/usr/bin/env bash
# Scripted ACP client with an isolated fake job engine.
set -eu
exec python3 -I "$(dirname "$0")/acp_client.py"
