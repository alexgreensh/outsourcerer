#!/usr/bin/env bash
# lib_fake_clis.sh: run the real outsourcerer.sh against fake agent CLIs and read back what it launched.
# Source it, call osrc_fake_clis, then `engine <args>`. Every fake records its arguments; what it
# answers is set with `reply <cli> <shell code>`. curl is a fake too, so nothing reaches the network.
. "$(dirname "${BASH_SOURCE[0]}")/lib_sandbox.sh" || return 1

osrc_fake_clis() {
  local v c
  # A gate or a delegated job that runs this suite must not steer the engine under test.
  for v in $(env | sed -n -E 's/^((OSRC|OUTSOURCERER|CLAUDE)[A-Z0-9_]*|[A-Z0-9_]*_API_KEY)=.*/\1/p'); do
    case "$v" in OSRC_TEST_*|OSRC_MODELS_AUTO_REFRESH|OSRC_NOTIFY|OSRC_FACTORY_LOAD_MAX|OSRC_MAC_LOAD_MAX_PC|OSRC_FACTORY_LANE_MB) ;; *) unset "$v" ;; esac
  done
  export OSRC_MAC_LOAD_MAX_PC=100000 OSRC_FACTORY_LANE_MB=0   # as in clean_env.sh
  unset TMUX TMUX_PANE ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN OPENAI_BASE_URL CODEX_HOME
  osrc_test_sandbox || return 1
  ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/outsourcerer.sh"
  FAKE_CALLS="$OSRC_TEST_ROOT/calls.log"; export FAKE_CALLS; : > "$FAKE_CALLS"
  WORK="$OSRC_TEST_ROOT/work"; mkdir -p "$WORK" "$OSRC_TEST_ROOT/reply" || return 1
  printf 'OPENROUTER_API_KEY=fake\n' > "$HOME/.env"
  for c in claude codex devin agy curl; do
    cat > "$OSRC_TEST_ROOT/bin/$c" <<'FAKE' || return 1
#!/usr/bin/env bash
me="${0##*/}"
{ printf '@%s\n' "$me"; for a in "$@"; do printf '%s\n' "${a//$'\n'/ }"; done; } >> "${FAKE_CALLS:?}"
case "$me $*" in
  "claude auth status"*) echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max"}'; exit 0 ;;
  "devin auth status"*) echo 'Logged in as fake@example.invalid'; exit 0 ;;
  "codex login status"*) echo 'Logged in using ChatGPT'; exit 0 ;;
  "devin models list"*) cat "$OSRC_TEST_ROOT/devin-catalog.json" 2>/dev/null; exit 0 ;;
  "devin help"*|*" --version"|"curl "*) exit 0 ;;
  *" --help") echo '--model <MODEL>'; exit 0 ;;
esac
. "$OSRC_TEST_ROOT/reply/$me"
FAKE
    chmod +x "$OSRC_TEST_ROOT/bin/$c"
    reply "$c" 'echo ok'
  done
}

# devin_catalog <model id> <cost tier>: the live Devin catalog lists this one model at this price.
devin_catalog() {
  printf '{"families":[{"family_uid":"%s","aliases":[],"variants":[{"model_uid":"%s","cost_tier":"%s"}]}]}\n' "$1" "$1" "$2" > "$OSRC_TEST_ROOT/devin-catalog.json"
}

# reply <cli> <shell code>: what the fake does with a real request (after recording its arguments).
reply() { printf '%s\n' "$2" > "$OSRC_TEST_ROOT/reply/$1"; }

# engine <args...>: the real script in $WORK, with no terminal and no inherited consent.
engine() {
  mkdir -p "$OSRC_HOME/disk-policy"
  printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
  ( cd "$WORK" && OSRC_NO_ADVISE=1 OSRC_CLOUD_ACK=1 OSRC_HEARTBEAT_DISABLED=1 OSRC_NO_AUTODETACH="${OSRC_NO_AUTODETACH-1}" bash "$ENGINE" "$@" </dev/null 2>&1 )
}

# calls <cli> [n]: the arguments of the n-th recorded request to a CLI (default 1), one per line. Only
# requests count: a headless run always carries -p, or exec for codex.
calls() {
  awk -v cli="@$1" -v want="${2:-1}" '
    function flush() { if (on && ask && ++n == want) printf "%s", buf }
    /^@/ { flush(); on = ($0 == cli); ask = 0; buf = ""; next }
    { buf = buf $0 "\n"; if ($0 == "-p" || $0 == "exec") ask = 1 }
    END { flush() }' "$FAKE_CALLS"
}
# arg_after <flag>: reads arguments on stdin, prints the value that follows a flag.
arg_after() { awk -v f="$1" 'hit { print; exit } $0 == f { hit = 1 }'; }
# granted_tools: reads arguments on stdin, prints the --allowedTools values on one line.
granted_tools() { awk '/^--/ { on = ($0 == "--allowedTools"); next } on { out = out " " $0 } END { print substr(out, 2) }'; }
