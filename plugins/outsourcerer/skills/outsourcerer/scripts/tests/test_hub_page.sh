#!/usr/bin/env bash
# Isolated page with synthetic projects and all requests intercepted.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -eu
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
node "$here/hub_page_dom.js"
