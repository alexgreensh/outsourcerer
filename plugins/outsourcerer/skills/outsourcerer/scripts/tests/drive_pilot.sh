#!/usr/bin/env bash
# Manual only. Use the committed checkout and an installed browser on the pilot machine.
set -eu
here="$(cd "$(dirname "$0")" && pwd -P)"
exec python3 -I -B "$here/drive_pilot.py"
