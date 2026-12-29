# Sourced by lib_scratch.sh and conformance.sh: the settings of whoever runs the tests never decide a result.
# On Dec 28, 2026 a user's own OSRC_CARD_GUARD=0 failed test_card_who. Kept: what the test runner itself sets,
# and the switches that stop a test from opening a page or popping a notification.
for _ce_v in $(compgen -v | grep -E '^(OSRC|OUTSOURCERER)_'); do
  case "$_ce_v" in
    OSRC_TEST_*|OSRC_CONFORMANCE_*|OSRC_BASH_MODE_*|OSRC_SUITE_TIMEOUT|OSRC_HOME|OSRC_HEARTBEAT_DISABLED) ;;
    OSRC_NOTIFY|OSRC_WATCH_NOTIFY|OSRC_HUB_NO_OPEN|OSRC_MC_AUTO_OPEN) ;;
    OSRC_FACTORY_LOAD_MAX|OSRC_MODELS_AUTO_REFRESH|OSRC_CODEX_MODELS_CACHE) ;;
    *) unset "$_ce_v" ;;
  esac
done
unset _ce_v
# Background jobs wait while the machine is busy, and a busy test machine is not what a suite is about.
# Suites that test the wait set these themselves.
export OSRC_MAC_LOAD_MAX_PC=100000 OSRC_FACTORY_LANE_MB=0
