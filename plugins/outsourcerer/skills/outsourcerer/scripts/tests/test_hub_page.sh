#!/usr/bin/env bash
# Isolated page with synthetic projects and all requests intercepted.
set -eu
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
node "$here/hub_page_dom.js"
