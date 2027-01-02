#!/bin/bash
# Exercise the account selector and the actual background/interactive poll boundary.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu
cd "$(dirname "$0")/.."
root="$(mktemp -d "${TMPDIR%/}/.budgets.XXXXXX")"
trap 'rm -rf "$root"' EXIT
export HOME="$root" OSRC_HOME="$root/state" OSRC_NOW=10000 OSRC_JOBS_FORCE=1
mkdir -p "$HOME/.claude" "$HOME/other" "$OSRC_HOME/remote" "$root/bin"
printf 'other\t%s\n' "$HOME/other" > "$OSRC_HOME/claude-accounts"
die() { echo "$*" >&2; exit 1; }
have() { [ "$1" != hats ] && command -v "$1" >/dev/null; }
. lib/accounts.sh
. lib/remote.sh
_osrc_limit_threshold() { echo 95; }
_osrc_cap_specs_for() { echo "${cap_spec:-}"; }
_osrc_cap_valid() { [ -n "$1" ]; }
_osrc_cap_window() { echo claude7d; }
_osrc_account_billing() {
  if [ "$1" = "$HOME/paid" ]; then echo metered; else echo subscription; fi
}
_osrc_account_usage() {
  case "$1" in
    "$HOME/.claude") echo "$main_usage" ;;
    "$HOME/other") echo "$other_usage" ;;
    *) echo '1|1' ;;
  esac
}
expect() {
  local actual
  actual="$(_osrc_accounts | _osrc_account_choose)" || actual=none
  [ "$actual" = "$1" ] || die "$2: expected $1, got $actual"
  echo "PASS $2"
}
if [ "${1:-}" != github ]; then
  main_usage='5|5'; other_usage='20|20'
  cmd_accounts protect default >/dev/null
  [[ "$(cmd_accounts)" == *"Protected account: default"* ]] || false
  expect other 'healthy reserve goes last'
  other_usage='90|20'; main_usage='84.9|10'
  expect default '10 percent left in tighter window'
  mkdir "$HOME/third"
  printf 'third\t%s\n' "$HOME/third" >> "$OSRC_HOME/claude-accounts"
  expect third 'every other subscription must be low'
  mv "$HOME/third" "$HOME/inactive"
  other_usage='89.9|20'
  expect other 'over 10 percent still available'
  main_usage='85|5'; other_usage='20|95'
  expect other '15 percent is not above 15'
  main_usage='|'
  expect other 'unknown reserve cannot claim headroom'
  other_usage='|'; main_usage='10|10'
  expect other 'unknown usage cannot prove exhaustion'
  cap_spec='weekly<=80'
  expect default 'only account under cap'
  main_usage='|'
  expect none 'unknown usage cannot meet a cap'
  cap_spec=''; main_usage='5|5'; other_usage='20|20'
  ( OSRC_ACCOUNT=default; _osrc_account_select; [ "$OSRC_ACCOUNT" = default ] )
  echo 'PASS explicit selection'
  if (cmd_accounts protect missing) 2>/dev/null; then die "unknown name accepted"; fi
  expect other 'unknown name preserves current choice'
  mkdir "$HOME/paid"
  printf 'paid\t%s\n' "$HOME/paid" >> "$OSRC_HOME/claude-accounts"
  OSRC_SPEND_OK=1
  expect other 'even approved payment cannot displace another subscription'
  main_usage='97|97'; other_usage='96|96'
  expect paid 'spent plans give way to approved payment'
  main_usage='92|5'; other_usage='96|96'
  expect other 'a reserve with room is not used up when the rest are spent'
  main_usage='5|5'; other_usage='20|20'
  mv "$HOME/other" "$HOME/away"
  expect default 'sole subscription before paid route'
  mv "$HOME/away" "$HOME/other"
  cmd_accounts protect other >/dev/null
  mv "$HOME/other" "$HOME/away"
  expect default 'missing reserve ignored'
  mv "$HOME/away" "$HOME/other"
  _mkdir_private() { mkdir -p "$1"; }
  cmd_accounts rm other >/dev/null
  [ "$(_osrc_reserve_read)" = off ]
  echo 'PASS removal clears reserve'
  cmd_accounts protect default >/dev/null
  cmd_accounts protect off >/dev/null
  [ "$(_osrc_reserve_read)" = off ]
  echo 'PASS protection disabled'
fi
if [ "${1:-}" != accounts ]; then
  cat > "$root/bin/gh" <<'STUB'
#!/bin/bash
case "$*" in
  config*) echo "${STUB_USER:-sample-login}" ;;
  *rate_limit*)
    echo probe >> "$OSRC_HOME/probes"
    if [ -f "$OSRC_HOME/hang" ]; then
      echo "$$" > "$OSRC_HOME/probe.pid"
      exec sleep 30
    fi
    if [ -f "$OSRC_HOME/rate" ]; then cat "$OSRC_HOME/rate"
    else echo '{"rate":{"remaining":1,"limit":5000,"reset":11000}}'; fi ;;
  *commits*)
    echo poll >> "$OSRC_HOME/calls"
    if [ -f "$OSRC_HOME/limited" ]; then echo "HTTP 429 $GH_TOKEN" >&2; exit 1; fi
    if [ -f "$OSRC_HOME/pair" ]; then echo '{"sha":"def","files":[{"filename":"one.RESULT"}]}'
    elif [ -f "$OSRC_HOME/ready" ]; then echo '{"sha":"def","commit":{"message":"READY"}}'
    else echo '{"sha":"abc"}'; fi ;;
  *git/trees*)
    if [ -f "$OSRC_HOME/tree-error" ]; then echo 'HTTP 500' >&2; exit 1; fi
    printf 'one.READY\none.RESULT\n' ;;
  *contents*) echo result >> "$OSRC_HOME/calls"
    if [ -s "$OSRC_HOME/read-error" ]; then cat "$OSRC_HOME/read-error" >&2; exit 1; fi
    printf 'RESULT\nrc=1\n' ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$root/bin/gh"
  export PATH="$root/bin:$PATH" GH_TOKEN=fixture-only GH_HOST=github.com
  unset GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
  echo '{"transport":"gh","url":"o/r","branch":"main","head":"abc","ready_marker":"READY"}' > "$OSRC_HOME/remote/one.json"
  _osrc_lane_poll one
  [ ! -e "$OSRC_HOME/calls" ] || die "background poll spent the last call"
  cmd_lane poll one
  [ "$(cat "$OSRC_HOME/calls")" = poll ] || die "typed poll blocked"
  echo 'PASS interactive reserve'
  touch "$OSRC_HOME/ready"
  echo '{"rate":{"remaining":51,"limit":5000,"reset":11100}}' > "$OSRC_HOME/rate"
  OSRC_NOW=11000
  _osrc_lane_poll one
  jq -e '.head=="abc" and .last_poll_ts==10000 and .err_count==0' "$OSRC_HOME/remote/one.json" >/dev/null
  [ "$(cat "$OSRC_HOME/calls")" = $'poll\npoll' ]
  echo 'PASS partial poll cannot publish an unchecked head'
  echo '{"rate":{"remaining":5000,"limit":5000,"reset":14700}}' > "$OSRC_HOME/rate"
  OSRC_NOW=11100
  _osrc_lane_poll one
  jq -e '.head=="def" and .head_ready==false and .result_rc=="1"' "$OSRC_HOME/remote/one.json" >/dev/null
  [ "$(cat "$OSRC_HOME/calls")" = $'poll\npoll\npoll\nresult' ]
  echo 'PASS deferred RESULT rechecked after reset'
  (
    lane="$OSRC_HOME/remote/one.json"
    _osrc_lane_check_and_enqueue() { touch "$root/queued"; }
    _osrc_review_item_exists_for_lane() { return 0; }
    OSRC_REVIEW_REREVIEW_ANY=1
    _osrc_jq_set "$lane" '.head="abc" | .result_rc=""'
    for error in 'HTTP 500' 'timed out' 'HTTP 422'; do
      echo "$error" > "$OSRC_HOME/read-error"
      _osrc_lane_poll one force
      jq -e '.head=="abc" and .err_count>0' "$lane" >/dev/null
      [ ! -e "$root/queued" ]
    done
    touch "$OSRC_HOME/pair" "$OSRC_HOME/tree-error"
    _osrc_lane_poll one force
    jq -e '.head=="abc" and .err_count>0' "$lane" >/dev/null
    rm "$OSRC_HOME/tree-error"
    echo 'HTTP 404' > "$OSRC_HOME/read-error"
    _osrc_lane_poll one force
    jq -e '.head=="abc" and .err_count>0' "$lane" >/dev/null
    [ ! -e "$root/queued" ]
    : > "$OSRC_HOME/read-error"
    _osrc_lane_poll one force
    jq -e '.head=="def" and .result_rc=="1" and .err_count==0' "$lane" >/dev/null
    [ ! -e "$root/queued" ]
    rm "$OSRC_HOME/pair"
    _osrc_jq_set "$lane" '.head="abc"'
    echo 'HTTP 404' > "$OSRC_HOME/read-error"
    _osrc_lane_poll one force
    [ -e "$root/queued" ]
    jq -e '.head=="def" and .head_ready' "$lane" >/dev/null
  )
  echo 'PASS unreadable results retry, only an absent result permits review'
  # shellcheck disable=SC2218  # the real git; the stand-in comes later on purpose
  (
    . lib/handin_local.sh
    lane="$OSRC_HOME/remote/local.json"
    git init -q -b work "$root/repo"
    printf 'RESULT\nrc=2\n' > "$root/repo/local.RESULT"
    git -C "$root/repo" add local.RESULT
    git -C "$root/repo" -c user.name=test -c user.email=t@example.org commit -qm READY
    jq -cn --arg repo "$root/repo" '{repo:$repo,url:"unused",transport:"git",branch:"work",
      poll_branch:"old",ready_marker:"READY",head:"old"}' > "$lane"
    _osrc_net() { if [ "$2" = ls-remote ]; then return 0; fi; "$@"; }
    _osrc_lane_check_and_enqueue() { die "unreadable local result queued"; }
    git() { if [ "$2" = show ]; then return 1; fi; command git "$@"; }
    _osrc_lane_poll local force
    jq -e '.head=="old" and .err_msg=="cannot read RESULT"' "$lane" >/dev/null
    unset -f git
    _osrc_lane_poll local force
    jq -e '.head_src=="local" and .poll_branch=="work" and .result_rc=="2"' "$lane" >/dev/null
  )
  echo 'PASS local hand-in fetches the pending branch and retries an unreadable result'
  touch "$OSRC_HOME/limited"
  OSRC_NOW=11160
  _osrc_lane_poll one
  jq -e '.err_kind=="rate" and .err_msg=="HTTP 429"' "$OSRC_HOME/remote/one.json" >/dev/null
  jq '.last_poll_ts=0 | .err_count=0' "$OSRC_HOME/remote/one.json" > "$OSRC_HOME/remote/two.json"
  _osrc_lane_poll two
  jq -e '.last_poll_ts==0 and .err_count==0' "$OSRC_HOME/remote/two.json" >/dev/null
  if grep -r -q -F "$GH_TOKEN" "$OSRC_HOME"; then die 'credential in persisted state'; fi
  echo 'PASS shared rate-limit cooldown and private diagnostics'
  python3 -I tests/github_budget.py
fi
