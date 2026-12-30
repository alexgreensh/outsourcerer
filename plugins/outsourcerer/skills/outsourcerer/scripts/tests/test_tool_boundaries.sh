#!/usr/bin/env bash
# Offline regressions for project-local imports, login answers, UTF-8 and retention.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
python3 -I "$HERE/tool_boundaries.py" || exit 1
echo "PASS shipped scripts and hooks"
python3 -I - "$HERE" <<'PY' || { echo "FAIL awk names" >&2; exit 1; }
import sys
sys.path.insert(0, sys.argv[1])
from tool_boundaries import violations
assert list(violations("lib/x.sh", "awk -F: -v load=1 '{}'"))
assert not list(violations("lib/x.sh", "awk -v load_max=1 '{}'"))
assert list(violations("lib/x.mjs", "fetch(u, { signal: AbortSignal.any([a, b]) })"))
PY
echo "PASS names GNU awk reserves and combined abort signals are reported"

T="$(mktemp -d "${TMPDIR%/}/.tool-boundaries.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" OSRC_HOME="$T/state" OSRC_SOURCED=1 OSRC_HEARTBEAT_DISABLED=1
export CODEX_HOME="$HOME/.codex" OSRC_MODELS_AUTO_REFRESH=0
unset OPENAI_BASE_URL OPENAI_API_KEY CODEX_API_KEY OSRC_ACCOUNT OSRC_SELF
mkdir -p "$HOME" "$OSRC_HOME/sessions" "$T/work" || exit 1
set --
. "$HERE/../outsourcerer.sh" || exit 1
fail() { echo "FAIL $*" >&2; exit 1; }

cd "$T/work" || exit 1
for module in json signal subprocess; do
  echo 'raise RuntimeError("loaded a project module")' > "$module.py"
done
_osrc_net /usr/bin/true && _osrc_run_timeout 2 "$PWD" true || fail "local module imported"
echo "PASS tool Python ignores the caller's module names"

# Even a timeout with affirmative output is inconclusive. Exercise stderr too.
_timeout() { printf '%s\n' "$answer" >&2; return "$result"; }
devin() { echo --cloud; }
codex() { echo --env; }
_osrc_billing_key() { return 1; }
_osrc_codex_custom_provider() { return 1; }
result=0
for answer in 'Logged in' 'Logged in (via Devin).' '✓ Logged in as user' 'Signed in'; do
  logged_in && _cloudrun_vehicle_ok devin && _osrc_harness_detected devin || fail "$answer"
done
answer='Logged in using ChatGPT'
_cloudrun_vehicle_ok codex example && [ "$(osrc_lane_billing cx)" = subscription ] || fail "plan"
answer='Logged in using an API key - example'
[ "$(osrc_lane_billing cx)" = metered ] || fail "API key"
for answer in '' 'Not logged in' 'Signed out' 'No longer logged in' 'Never logged in' \
    'Logged in status unknown' 'Not logged in using ChatGPT' $'Logged in\nNot signed in'; do
  if logged_in || _cloudrun_vehicle_ok devin 2>/dev/null || _osrc_harness_detected devin ||
      _cloudrun_vehicle_ok codex example 2>/dev/null; then fail "accepted [$answer]"; fi
  [ "$(osrc_lane_billing cx)" = unknown ] || fail "billing accepted [$answer]"
done
answer='Logged in using ChatGPT'
mkdir -p "$CODEX_HOME"
printf '%s\n' '{"tokens":{"access_token":"old"}}' > "$CODEX_HOME/auth.json"
result=1
if logged_in || _osrc_harness_detected codex || _cloudrun_vehicle_ok codex example 2>/dev/null; then fail "accepted exit 1"; fi
[ "$(osrc_lane_billing cx)" = unknown ] || fail "billing accepted exit 1"
# A busy computer is not a sign-out: the stored plan login stands, a stored key still bills.
result=124
if logged_in || _cloudrun_vehicle_ok codex example 2>/dev/null; then fail "accepted a timeout"; fi
_osrc_harness_detected codex && [ "$(osrc_lane_billing cx)" = subscription ] || fail "timeout dropped a stored plan login"
printf '%s\n' '{"OPENAI_API_KEY":"example","tokens":{"access_token":"old"}}' > "$CODEX_HOME/auth.json"
[ "$(osrc_lane_billing cx)" = metered ] || fail "timeout hid a stored key"
rm "$CODEX_HOME/auth.json"
if _osrc_harness_detected codex || [ "$(osrc_lane_billing cx)" != unknown ]; then fail "timeout with no stored login"; fi
echo "PASS login answers, billing and bounded failure"

label="🌱 א'ב \$HOME"
SCRIPT_PATH="$T/$label"
quoted="$(_osrc_self)"
case "$quoted" in *🌱*א*ב*) ;; *) fail "damaged UTF-8" ;; esac
[ "$(bash -c "printf '%s' $quoted")" = "$SCRIPT_PATH" ] || fail "quoted path"
echo "PASS a Unicode path is readable and round trips as one argument"

# Do not attempt delivery or consult tmux. Exercise the locked heartbeat path.
queue="$OSRC_HOME/sendq/.fleet"
mkdir -p "$queue/main-a" "$queue/main-b" "$T/outside" || exit 1
python3 -I - "$queue" <<'PY' || exit 1
import os, sys, time
from pathlib import Path
root = Path(sys.argv[1])
for i in range(202):
    f = root / "main-a" / (str(i) + (".msg.sent" if i % 2 else ".msg.bad"))
    f.touch()
    old = time.time() - 300 + i
    os.utime(f, (old, old))
PY
touch "$queue/main-b/recent.msg.sent"
touch -t 202001010000 "$queue/main-b/old.msg.sent" "$queue/main-b/old.msg.bad" \
  "$queue/main-a/queued.msg" "$queue/main-a/sending.msg" "$T/outside/old.msg.sent"
ln -s "$T/outside" "$queue/peer-link" || exit 1
_main_drain() { :; }
_main_locked tick || fail "heartbeat"
[ "$(find "$queue/main-a" -name '*.msg.*' | wc -l)" -eq 200 ] &&
  [ ! -e "$queue/main-a/0.msg.bad" ] && [ ! -e "$queue/main-a/1.msg.sent" ] &&
  [ -f "$queue/main-a/queued.msg" ] && [ -f "$queue/main-a/sending.msg" ] &&
  [ -f "$queue/main-b/recent.msg.sent" ] && [ ! -e "$queue/main-b/old.msg.sent" ] &&
  [ ! -e "$queue/main-b/old.msg.bad" ] && [ -f "$T/outside/old.msg.sent" ] || fail "receipt retention"
echo "PASS age, per-session count, queue and directory links"

# An older opening ended late. Retaining it alone would roll the name back.
jq -cn 'range(55) as $i |
  {session_id:("main-"+($i|tostring)),event:"end",state:"ended",ts:((100+$i)|tostring),
   main:{name:("n"+($i|tostring)),state:"gone",opened_at:"100"}} |
  if $i==0 then .main += {name:"again",opened_at:"999",state:"failed"}
  elif $i==54 then .main.name="again" else . end' > "$OSRC_SESSION_REGISTRY" || exit 1
jq -cn '"open","opening" | {session_id:.,event:"start",main:{name:.,state:.}}' >> "$OSRC_SESSION_REGISTRY"
echo '{"session_id":"other","event":"start"}' >> "$OSRC_SESSION_REGISTRY"
OSRC_REGISTRY_COMPACT_LINES=200 _session_registry_compact || fail "compact"
jq -se '([.[]|select(.event=="end")]|length)==50 and any(.session_id=="other") and
  any(.main.state=="opening") and any(.main.state=="open") and any(.session_id=="main-53")' \
  "$OSRC_SESSION_REGISTRY" >/dev/null || fail "registry retention"
_main_fleet_items <<<'[]' | jq -e 'any(.main.name=="again" and .main.state=="failed")' >/dev/null ||
  fail "lost last state"
echo "PASS ended history below normal threshold, live rows and latest visible name"

dead="$(osrc_test_dead_pid)" || exit 1
touch "$OSRC_HOME/.dverr.$dead" "$OSRC_HOME/.fbcap.$dead.rc" "$OSRC_HOME/.bound.$dead.abc123" \
  "$OSRC_HOME/.lerr.$$" "$OSRC_HOME/.dverr.$dead.extra"
_osrc_tmp_sweep
[ ! -e "$OSRC_HOME/.dverr.$dead" ] && [ ! -e "$OSRC_HOME/.fbcap.$dead.rc" ] &&
  [ ! -e "$OSRC_HOME/.bound.$dead.abc123" ] && [ -e "$OSRC_HOME/.lerr.$$" ] &&
  [ -e "$OSRC_HOME/.dverr.$dead.extra" ] || fail "scratch owner"
echo "PASS only dead owners lose recognized scratch files"
