#!/usr/bin/env bash
# Offline. Only the fake engine observes the environment, and writes names only.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
. "$D/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
T="$OSRC_TEST_ROOT"
export XDG_CONFIG_HOME="$HOME/.config" GIT_CEILING_DIRECTORIES="$T"
export HOME OSRC_HOME
mkdir -p "$T/work" "$T/work-two" "$XDG_CONFIG_HOME/outsourcerer" || exit 1
cd "$T/work" || exit 1
export _KEYCARD=unfiltered-environment=yes WITH_SPEC=env=GH_TOKEN OSRC_ALLOW_ENV=GH_TOKEN
. "$D/../outsourcerer.sh" >/dev/null 2>&1 || exit 1
pass=0
ok() { printf 'PASS: %s\n' "$1"; pass=$((pass+1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
python3 -I "$D/keycard_sites.py" || fail "worker launch outside the filter"
ok "class check recognizes direct launches and verifies terminal launch paths"

# Windows cannot replace a process. The worker has to be waited for, its exit code kept.
python3 -I - "$D/../lib/keycard.py" <<'PY' || fail "Windows launch"
import importlib.util, os, sys
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("keycard", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
class Windows:
    name = "nt"
    def __getattr__(self, key):
        if key.startswith("exec"):
            raise AssertionError("exec used")
        return getattr(os, key)
argv = ["keycard", "codex", "", "", "/none", "sh", "-c", 'test "$1" = "a \'b\' \\$c" && exit 7', "_", "a 'b' $c"]
with patch.object(m, "os", Windows()), patch.object(m, "filtered", return_value=dict(os.environ)), patch.object(sys, "argv", argv):
    try:
        m.main()
    except SystemExit as e:
        assert e.code == 7, e.code
    else:
        raise AssertionError("did not exit")
PY
ok "a Windows launch waits for the worker, keeps its arguments and returns its exit code"

cat > "$T/bin/codex" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *test-value-9*) exit 87 ;; esac
compgen -e | sort > "$OSRC_TEST_ROOT/seen"
FAKE
chmod +x "$T/bin/codex"
export GH_TOKEN=test-value-9 AWS_PROFILE=test-value-9 NPM_TOKEN=test-value-9 P_PASSWORD=test-value-9
export SECRET_X=test-value-9 SOME_CREDENTIALS_FILE=test-value-9 SSH_AUTH_SOCK=test-value-9
export KUBECONFIG=test-value-9 DATABASE_URL=test-value-9 RANDOM_KEY_ID=test-value-9
export HTTP_PROXY=http://127.0.0.1:81 PROXY2='https://u:test-value-9@example.invalid'
export OPAQUE=sk-abcdef01234567890123 EMPTYUSER='postgres://:test-value-9@host'
export KEYBOARD_LAYOUT=us TOKENIZERS_PARALLELISM=no TERM=xterm CC=cc LANG=C
export OPENAI_API_KEY=test-value-9 ANTHROPIC_API_KEY=test-value-9 OPENROUTER_API_KEY=test-value-9
export ANTHROPIC_AUTH_TOKEN=test-value-9 OSRC_LOCAL_KEY=test-value-9 TOKENROUTER_API_KEY=test-value-9
export OPENCODE_GO_API_KEY=test-value-9 OPENAI_BASE_URL=https://example.invalid
export DB_PASS=test-value-9 MY_PASSPHRASE=test-value-9 FOO_APIKEY=test-value-9 GITHUBTOKEN=test-value-9
export BITBUCKET_PAT=test-value-9 SESSION_COOKIE=test-value-9 MYSQL_PWD=test-value-9 PLAIN='Bearer test-value-9'
export T3_ACP_MCP_AUTHORIZATION=test-value-9 MAX_THINKING_TOKENS=9 COMPASS=north BUILD_PATH=out
seen() { local k; for k in "$@"; do grep -Fxq "$k" "$T/seen" || fail "missing $k"; done; }
hidden() { local k; for k in "$@"; do if grep -Fxq "$k" "$T/seen"; then fail "unexpected $k"; fi; done; }
run_card() {
  : > "$T/seen"
  _keycard_exec "$1" codex exec harmless 2>"$T/receipt" || fail "$1 launch"
  [ -s "$T/seen" ] || fail "$1 engine did not start"
  if grep -q 'test-value-9' "$T/receipt"; then fail "value in receipt"; fi
}

_run_tee_stderr "$T/errors" _keycard_exec codex codex exec harmless 2>"$T/receipt" || fail "captured engine"
seen OPENAI_API_KEY OPENAI_BASE_URL HTTP_PROXY PATH HOME KEYBOARD_LAYOUT TOKENIZERS_PARALLELISM TERM CC LANG XDG_CONFIG_HOME
hidden GH_TOKEN NPM_TOKEN AWS_PROFILE SSH_AUTH_SOCK P_PASSWORD SECRET_X KUBECONFIG DATABASE_URL \
  PROXY2 OPAQUE EMPTYUSER SOME_CREDENTIALS_FILE RANDOM_KEY_ID ANTHROPIC_API_KEY OPENROUTER_API_KEY \
  DB_PASS MY_PASSPHRASE FOO_APIKEY GITHUBTOKEN BITBUCKET_PAT SESSION_COOKIE MYSQL_PWD PLAIN T3_ACP_MCP_AUTHORIZATION
seen MAX_THINKING_TOKENS COMPASS BUILD_PATH PWD
grep -q 'GH_TOKEN.*--with env=NAME.*unsandboxed' "$T/receipt" || fail "incomplete receipt"
if grep -q test-value-9 "$T/errors" "$T/receipt"; then fail "value in log"; fi
ok "name parts, pointers, value shapes, settings, no inherited consent, names-only receipt"

for pair in claude:ANTHROPIC_API_KEY bridge:ANTHROPIC_AUTH_TOKEN or:OPENROUTER_API_KEY \
            local:OSRC_LOCAL_KEY opencode:OPENCODE_GO_API_KEY cursor:CURSOR_API_KEY \
            warp:WARP_API_KEY droid:FACTORY_API_KEY devin:DEVIN_API_KEY cline:CLINE_API_KEY \
            hermes:HERMES_API_KEY pi:PI_API_KEY shim:OSRC_SHIM_KEY; do
  export "${pair#*:}=test-value-9"
  run_card "${pair%:*}"; seen "${pair#*:}"; hidden GH_TOKEN OPENAI_API_KEY
done
run_card agy; hidden ANTHROPIC_API_KEY GH_TOKEN
MODEL=openrouter/test run_card opencode; seen OPENROUTER_API_KEY; hidden OPENAI_API_KEY
hidden OPENCODE_GO_API_KEY
run_card http; hidden TOKENROUTER_API_KEY OPENROUTER_API_KEY
(
  curl() {
    [ "$1" = -H ] && [ -z "${TOKENROUTER_API_KEY:-}${GH_TOKEN:-}" ] || return 1
    case "$*" in *test-value-9*) return 1 ;; esac
    grep -qx 'Authorization: Bearer test-value-9' "${2#@}"
  }
  _curl_with_auth "$TOKENROUTER_API_KEY" https://example.invalid
) 2>"$T/receipt" || fail "HTTP auth transport"
if grep -q test-value-9 "$T/receipt"; then fail "HTTP key leaked"; fi
ok "lane logins stay scoped and HTTP clients use header files"

_consume_flags --with env=GH_TOKEN,NPM_TOKEN --with env=AWS_PROFILE hello
run_card codex; seen GH_TOKEN NPM_TOKEN AWS_PROFILE; hidden DATABASE_URL
[ "$_KEYCARD" = GH_TOKEN,NPM_TOKEN,AWS_PROFILE ] || fail "multiple grants"
( _fallback_provider_for_lane() { echo codex; }; _fb_rebuild_argv 'alias|id|cx' &&
  _consume_flags "${ARGV[@]}" && [ "$_KEYCARD" = GH_TOKEN,NPM_TOKEN,AWS_PROFILE ] ) || fail "fallback"
( route_delegate() { shift 2; _consume_flags "$@"; [ "$_KEYCARD" = GH_TOKEN,NPM_TOKEN,AWS_PROFILE ]; }
  _so_run first question ) || fail "second opinion"
_consume_flags hello; run_card codex; hidden GH_TOKEN NPM_TOKEN
if ( _consume_flags --with env=GH_TOKEN=test-value-9 hello ) > "$T/error" 2>&1 ||
   grep -q test-value-9 "$T/error"; then fail "invalid grant accepted or echoed"; fi
ok "grant applies to one dispatch, survives fallback and second opinion, never echoes a bad assignment"

parse_model --with env=GH_TOKEN
pane="$(_keycard_pane codex demo 'codex exec hello')" || fail "pane prefix"
bash -c "$pane" 2>"$T/receipt" || fail "session"
seen GH_TOKEN; hidden NPM_TOKEN
_consume_flags --with unfiltered-environment=yes hello
run_card codex; seen GH_TOKEN NPM_TOKEN PROXY2
grep -q 'OFF.*unfiltered-environment=yes' "$T/receipt" || fail "silent opt-out"
_consume_flags hello; run_card codex; hidden GH_TOKEN
ok "session uses the same policy and unfiltered mode ends after one command"

cfg="$XDG_CONFIG_HOME/outsourcerer/keycards.json"
printf '{"user":["NPM_TOKEN"],"repos":{"%s":["GH_TOKEN"]}}\n' "$(pwd -P)" > "$cfg"
chmod 600 "$cfg"
printf '{"user":["AWS_PROFILE"]}\n' > keycards.json
run_card codex; seen NPM_TOKEN GH_TOKEN; hidden AWS_PROFILE
if [ "${OSRC_PLATFORM:-}" != windows ]; then
  chmod 644 "$cfg"; : > "$T/seen"
  if _keycard_exec codex codex 2>"$T/receipt" || [ -s "$T/seen" ]; then fail "public settings"; fi
  chmod 600 "$cfg"
fi
cd "$T/work-two" || exit 1
run_card codex; seen NPM_TOKEN; hidden GH_TOKEN
printf 'broken' > "$cfg"; : > "$T/seen"
if _keycard_exec codex codex exec hello 2>"$T/receipt" || [ -s "$T/seen" ]; then fail "broken config launched"; fi
grep -q keycard "$T/receipt" || fail "silent failure"
printf '{}' > "$cfg"
if _KEYCARD_PY="$T/missing" _keycard_exec codex codex 2>"$T/receipt" || [ -s "$T/seen" ]; then fail "missing filter launched"; fi
ok "only private user settings grant, paths respect boundaries and errors fail closed"

ldir="$T/loop"; mkdir "$ldir"
_loop_meta_write "$ldir" env_grant GH_TOKEN || fail "loop metadata"
_keycard_loop_restore; run_card codex; seen GH_TOKEN; hidden AWS_PROFILE
ok "loop resume restores names"
if command -v jq >/dev/null; then
  bash "$D/../outsourcerer.sh" plan new cards --no-repo >/dev/null || fail "plan"
  bash "$D/../outsourcerer.sh" task add first --with env=GH_TOKEN >/dev/null || fail "task grant"
  bash "$D/../outsourcerer.sh" task add second >/dev/null || fail "sibling task"
  args=(); _keycard_task_args "$(cat "$OSRC_HOME/plans/cards/tasks/t1.json")"
  [ "${args[*]}" = '--with env=GH_TOKEN' ] || fail "task dispatch"
  jq -e 'has("env_grant")|not' "$OSRC_HOME/plans/cards/tasks/t2.json" >/dev/null || fail "leak to sibling"
  jd="$OSRC_JOBS/cards"; mkdir -p "$jd"
  printf '{"id":"cards","env_grant":"GH_TOKEN","verb":"run"}' > "$jd/meta.json"
  echo done > "$jd/status"
  status="$(_status_line cards)"; [[ "$status" = *env=GH_TOKEN* ]] || fail "status"
  _job_json cards | jq -e '.env_grant=="GH_TOKEN"' >/dev/null || fail "JSON status"
  (
    osrc_lane_billing() { echo subscription; }
    export OSRC_CASH_CAP=2 OSRC_JOB_VERB=run OSRC_JOB_LANE=cx
    _osrc_cashcap_arm "$jd" -- launcher run --with env=GH_TOKEN hello || exit 1
    [ "$(tr '\0' ' ' < "$jd/cashcap.argv")" = "--with env=GH_TOKEN hello " ] || exit 1
    _osrc_cashcap_arm "$jd" -- launcher run --with unfiltered-environment=yes hello || exit 1
    [ "$(tr '\0' ' ' < "$jd/cashcap.argv")" = "hello " ] || exit 1
    _state_jsonl_read() { echo '{"event":"start","session_id":"x","env_grant":"NPM_TOKEN"}'; }
    _keycard_restore_session x && [ "$_KEYCARD" = NPM_TOKEN ]
  ) || fail "resume kept the wrong grant"
  ok "cash cap and session replay restore names without reviving an opt-out"
  ok "task records remain independent, status shows the grant"
fi
echo "$pass checks passed"
