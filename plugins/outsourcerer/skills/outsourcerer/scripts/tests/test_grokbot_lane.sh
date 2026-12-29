#!/usr/bin/env bash
# sealed-run-requires: network
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_grokbot_lane.sh — the Grok Bot lane posts the task to a routine webhook (Bearer key, JSON),
# then waits for the bot to push a branch to origin and prints OUTSOURCERER_RESULT.md from it.
# A local HTTP server plays the bot: it checks the key, records the payload, and pushes the branch
# to a local bare "origin". Nothing leaves this machine.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"; SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }
command -v python3 >/dev/null || { echo "SKIP: python3 missing"; exit 0; }
for t in jq git curl; do command -v "$t" >/dev/null || { echo "FAIL: $t is required"; exit 1; }; done
TMP="$(mktemp -d "${TMPDIR%/}/osrc-gb.XXXXXX")"; SRV=""
trap '[ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$TMP"' EXIT
export OSRC_HOME="$TMP/home"; mkdir -p "$OSRC_HOME"
# Lift the launch and pause disk floors for this fake home only (the host's free disk must not decide this test).
mkdir -p "$OSRC_HOME/disk-policy" && printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
export HOME="$TMP/fakehome"; mkdir -p "$HOME"
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }

# origin + working clone
git init -q --bare "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/work" 2>/dev/null
( cd "$TMP/work" && git config user.email t@t && git config user.name t && echo hi > a.txt && git add a.txt && git commit -qm init && git push -q origin HEAD:main 2>/dev/null && git branch -q -u origin/main 2>/dev/null )
git -C "$TMP/work" checkout -q -B main origin/main 2>/dev/null

# the fake bot
cat > "$TMP/bot.py" <<'PY'
import http.server, json, os, subprocess, sys, threading, tempfile
TMP, KEY, MODE = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get('Content-Length', 0)); body = self.rfile.read(n)
        if self.headers.get('Authorization') != 'Bearer ' + KEY:
            self.send_response(401); self.end_headers(); self.wfile.write(b'bad key'); return
        open(os.path.join(TMP, 'payload.json'), 'wb').write(body)
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
        if MODE == 'push':
            p = json.loads(body)
            def work():
                d = tempfile.mkdtemp(dir=TMP)
                subprocess.run(['git', 'clone', '-q', p['repo'], d], check=True)
                g = lambda *a: subprocess.run(['git', '-C', d] + list(a), check=True, capture_output=True)
                g('config', 'user.email', 'bot@x'); g('config', 'user.name', 'bot')
                g('checkout', '-q', p['base']); g('checkout', '-q', '-b', p['branch'])
                open(os.path.join(d, 'OUTSOURCERER_RESULT.md'), 'w').write('BOT_RESULT_OK\n')
                g('add', '.'); g('commit', '-qm', 'grok bot result'); g('push', '-q', 'origin', p['branch'])
            threading.Timer(1.0, work).start()
import socket; socket.getfqdn = lambda *a: "localhost"   # a reverse lookup can hang for half a minute on a macOS runner
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(os.path.join(TMP, 'port'), 'w').write(str(s.server_port))
s.serve_forever()
PY
# A cold python3 on a CI runner can take several seconds to start, so wait up to 30s, and keep the
# bot's own errors so a crash shows up in the log instead of as a missing port.
start_bot() { rm -f "$TMP/port"; python3 "$TMP/bot.py" "$TMP" "$1" "$2" 2>"$TMP/bot.err" & SRV=$!
  for _ in $(seq 1 300); do [ -s "$TMP/port" ] && return 0; kill -0 "$SRV" 2>/dev/null || break; sleep 0.1; done
  echo "FAIL: the fake bot did not start: $(tail -5 "$TMP/bot.err" 2>/dev/null)"; fail=$((fail+1)); }
stop_bot() { kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=""; }
gb() { ( cd "$TMP/work" && OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 OSRC_GROKBOT_POLL=1 OSRC_GROKBOT_TIMEOUT="${TO:-30}" \
         GROKBOT_WEBHOOK_URL="http://127.0.0.1:$(cat "$TMP/port")/hook" GROKBOT_WEBHOOK_KEY="${KEYUSE:-crsr_test}" \
         "$SRC" --provider grokbot --spend-ok "$@" 2>"$TMP/err" ); }

echo "=== registration ==="
( export OSRC_SOURCED=1; source "$SRC" >/dev/null 2>&1; [ "$(_lane_field grokbot dispatch)" = "delegate_grokbot" ] ) \
  && ok "grokbot is a registered lane" || no "grokbot lane not registered"
out="$( cd "$TMP/work" && OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 GROKBOT_WEBHOOK_URL=http://127.0.0.1:9/h GROKBOT_WEBHOOK_KEY=fixture "$SRC" --provider grokbot run 'no consent' 2>&1 )"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'paid-lane:grokbot/.*(unknown)' <<<"$out" \
  && ok "unknown-billing grokbot refuses without spend consent" || no "grokbot did not refuse unknown billing: rc=$rc [$out]"

echo "=== delivery round trip ==="
start_bot crsr_test push
out="$(gb run "summarize the repo")"; rc=$?
[ "$rc" -eq 0 ] && ok "the run succeeds once the bot pushes" || no "rc=$rc err=$(tail -3 "$TMP/err")"
case "$out" in *BOT_RESULT_OK*) ok "the bot's result file is printed" ;; *) no "result missing: [$out]" ;; esac
jq -e '.source=="outsourcerer" and .mode=="read-only" and (.branch|startswith("osrc/grokbot-")) and (.instructions|contains("summarize the repo"))' "$TMP/payload.json" >/dev/null 2>&1 \
  && ok "the payload carries the task, a fresh branch and read-only mode" || no "payload wrong: $(head -c 300 "$TMP/payload.json")"
{ _t3b_pipe="$(jq -r .instructions "$TMP/payload.json")" && grep -q "push osrc/grokbot-" <<<"$_t3b_pipe"; } && ok "the instructions tell the bot how to deliver" || no "delivery instructions missing"
grep -q "delivered on branch osrc/grokbot-" "$TMP/err" && ok "it names the delivered branch" || no "branch not reported"
stop_bot

echo "=== edit mode ==="
start_bot crsr_test push
gb edit "fix the typo" >/dev/null
jq -e '.mode=="edit"' "$TMP/payload.json" >/dev/null 2>&1 && ok "edit posts mode=edit" || no "edit mode not posted"
git -C "$TMP/work" rev-parse -q --verify main >/dev/null && [ "$(git -C "$TMP/work" rev-parse --abbrev-ref HEAD)" = "main" ] \
  && ok "nothing is merged into the local branch" || no "local branch changed"
stop_bot

echo "=== failures are loud ==="
start_bot crsr_right none
out="$(KEYUSE=crsr_wrong gb run "x")"; rc=$?
[ "$rc" -ne 0 ] && grep -q "HTTP 401" "$TMP/err" && ok "a rejected key fails with the HTTP code" || no "bad key rc=$rc err=$(tail -2 "$TMP/err")"
stop_bot
start_bot crsr_test none
out="$(TO=3 gb run "x")"; rc=$?
[ "$rc" -eq 124 ] && grep -q "no branch after" "$TMP/err" && ok "no branch by the deadline returns 124 with a pointer" || no "timeout rc=$rc"
stop_bot
out="$( cd "$TMP/work" && OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 GROKBOT_WEBHOOK_URL= GROKBOT_WEBHOOK_KEY= "$SRC" --provider grokbot --spend-ok run "x" 2>&1 )"; rc=$?
[ "$rc" -ne 0 ] && grep -q "GROKBOT_WEBHOOK_URL" <<<"$out" && ok "missing setup names the two settings" || no "missing setup rc=$rc"
out="$( cd "$TMP/work" && OSRC_CLOUD_ACK=1 OSRC_NO_AUTODETACH=1 GROKBOT_WEBHOOK_URL=http://example.com/h GROKBOT_WEBHOOK_KEY=k "$SRC" --provider grokbot --spend-ok run "x" 2>&1 )"; rc=$?
[ "$rc" -ne 0 ] && grep -q "https://" <<<"$out" && ok "a plain-http webhook is refused (the key would travel in the clear)" || no "http URL accepted"
grok_header_scan() {
  local body rc
  body="$(grep -n -A80 'delegate_grokbot' "$1" 2>/dev/null)"; rc=$?
  [ "$rc" -ne 0 ] && return 2
  grep -q -- '-H "Authorization' <<<"$body"
}
grok_header_scan "$TMP/missing-source"; scan_rc=$?
[ "$scan_rc" -ge 2 ] && ok "authorization scan reports a missing source" || no "authorization scan accepted a missing source (rc=$scan_rc)"
grok_header_scan "$SRC"; scan_rc=$?
if [ "$scan_rc" -ge 2 ]; then
  no "authorization scan failed (rc=$scan_rc)"
elif [ "$scan_rc" -eq 0 ]; then
  no "key may appear in argv"
elif grep -q 'printf .Authorization: Bearer' "$SRC"; then
  ok "the key goes through the header file, never the process list"
else
  no "authorization header file missing or unreadable"
fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
