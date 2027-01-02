#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1
exec bash "$(dirname "$0")/test_choice_inbox.sh" sandbox
