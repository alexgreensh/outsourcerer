#!/usr/bin/env bash
# Offline. Exercise the hub dispatcher, page handler and card UI with a private state home.
set -eu
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -I -B "$here/hub_cards_test.py"
node "$here/hub_cards_dom.js"
