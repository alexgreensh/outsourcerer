#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_cc_plan_slow.sh -- D14: a Claude-plan session must not read 'bills unknown' because
# `claude auth status` was slow under load. A timed-out read is retried with a longer bound, then
# falls back to the last PLAN reading (TTL); an answer of "not a plan" is believed at once.
# OFFLINE ONLY: `claude` is a PATH stub whose delay and answer come from files the test writes.
set -uo pipefail
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX \
  CLAUDE_CODE_USE_FOUNDRY CLAUDE_CONFIG_DIR OSRC_ACCOUNT_DIR OSRC_CC_PLAN_CACHE_TTL OSRC_CC_PLAN_RETRY_TIMEOUT

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/osrc-test-ccslow.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/state" HOME="$TMP/home"; mkdir -p "$OSRC_HOME" "$HOME" "$TMP/bin"
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# Stub: each call appends to calls, sleeps the first line of delays (consumed), prints answer.
cat > "$TMP/bin/claude" <<STUB
#!/bin/sh
echo call >> "$TMP/calls"
d="\$(head -1 "$TMP/delays" 2>/dev/null)"; sed '1d' "$TMP/delays" > "$TMP/delays.n" 2>/dev/null; mv "$TMP/delays.n" "$TMP/delays"
[ -n "\$d" ] && [ "\$d" != 0 ] && sleep "\$d"
cat "$TMP/answer"
STUB
chmod +x "$TMP/bin/claude"
export PATH="$TMP/bin:$PATH"
PLAN='{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","apiKeySource":null,"subscriptionType":"max"}'
APIKEY='{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","apiKeySource":"ANTHROPIC_API_KEY","subscriptionType":"max"}'
export OSRC_BRIEF_TIMEOUT=1 OSRC_CC_PLAN_RETRY_TIMEOUT=2
run() { : > "$TMP/calls"; printf '%s\n' "$@" > "$TMP/delays"; osrc_lane_billing cc 2>"$TMP/err"; }
calls() { wc -l < "$TMP/calls" | tr -d ' '; }

printf '%s' "$PLAN" > "$TMP/answer"
[ "$(run 0)" = subscription ] && [ "$(calls)" = 1 ] && ok "fast plan read: subscription in one call" || bad "fast: $(run 0)"

# 1. Slow first read, the retry answers: still subscription (this was 'unknown' before D14).
[ "$(run 3 0)" = subscription ] && [ "$(calls)" = 2 ] && ok "first read times out, the longer retry answers: subscription" || bad "retry: calls=$(calls)"

# 2. Both reads time out: the recent plan reading is reused, and it says so on stderr.
[ "$(run 3 3)" = subscription ] && grep -q 'did not answer in time; using the plan reading from' "$TMP/err" \
  && ok "both reads time out: the plan reading from moments ago is reused, with a note" || bad "reuse: $(cat "$TMP/err")"

# 3. ...but not past its TTL, and not when reuse is off.
[ "$(OSRC_CC_PLAN_CACHE_TTL=0 run 3 3)" = unknown ] && ok "OSRC_CC_PLAN_CACHE_TTL=0: no reuse, unknown (the gate asks)" || bad "ttl 0"
f="$(_osrc_cc_plan_store)"; echo $(( $(date +%s) - 1000 )) > "$f"
[ "$(run 3 3)" = unknown ] && ok "a reading older than 900s is not reused" || bad "stale reuse"
date +%s > "$f"

# 4. A definite answer is believed at once and clears the stored reading.
printf '%s' "$APIKEY" > "$TMP/answer"
[ "$(run 0)" = unknown ] && [ ! -f "$f" ] && ok "a fast 'not a plan' answer is believed and clears the stored reading" || bad "negative: $(ls "$f" 2>&1)"
printf '%s' "$PLAN" > "$TMP/answer"
[ "$(run 3 3)" = unknown ] && ok "after a 'not a plan' answer, a later timeout is not rescued" || bad "rescued after negative"

# 5. Per-use evidence still wins over a stored plan reading (checked before the probe).
run 0 >/dev/null
[ "$(ANTHROPIC_API_KEY=sk-test run 3 3)" = metered ] && ok "an API key in the env bills metered even with a stored plan reading" || bad "key vs cache"

# 6. The reading is per config dir: another account dir does not inherit it.
[ "$(CLAUDE_CONFIG_DIR="$TMP/other" run 3 3)" = unknown ] && ok "a different CLAUDE_CONFIG_DIR does not reuse this account's reading" || bad "per dir"

# 7. Under load: 12 launches in parallel with a slow CLI all read subscription (the D14 shape).
run 0 >/dev/null
: > "$TMP/delays"; i=0; while [ $i -lt 30 ]; do echo 3 >> "$TMP/delays"; i=$((i + 1)); done
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do ( osrc_lane_billing cc > "$TMP/par.$i" 2>/dev/null ) & done; wait
n="$(cat "$TMP"/par.* | grep -c '^subscription$')"
[ "$n" = 12 ] && ok "12 parallel launches against a slow CLI: all 12 read subscription" || bad "parallel: $n of 12 ($(cat "$TMP"/par.* | sort | uniq -c | tr '\n' ' '))"

echo "cc plan slow read: $pass passed, $fail failed"
[ "$fail" = 0 ]
