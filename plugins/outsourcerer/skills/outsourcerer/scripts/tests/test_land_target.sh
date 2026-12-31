#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
exec bash "$(dirname "$0")/test_factory_land.sh" guards target
