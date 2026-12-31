#!/usr/bin/env bash
# Offline. Exercise the hub dispatcher, page handler and card UI with a private state home.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -eu
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -I -B "$here/hub_cards_test.py"
node "$here/hub_cards_dom.js"
