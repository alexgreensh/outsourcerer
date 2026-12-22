#!/usr/bin/env bash
# sealed-run-requires: process-inspection
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_hub_slow.sh -- Mission Control on a loaded machine: exports that are slow or crowded out are not
# failures and do not run back to back, and sessions on two versions share one hub.
#   refresh  a refresh that loses its turn answers 200 with the last good copy, marked busy;
#   inline   a page request never starts an export that cannot finish inside it;
#   rest     a slow export rests before the next one;
#   record   serve.json comes back when another hub took it away;
#   caller   the server hands its pid to the export, so its children end with it;
#   version  only a strictly newer engine replaces a hub, and the 2-minute limit comes before any stop.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"; LIB="$HERE/../lib"
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq required"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-slow.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
PIDS=""
trap 'for p in $PIDS; do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass+1)); }
no() { echo "FAIL: $1"; fail=$((fail+1)); }
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" OSRC_HEARTBEAT_DISABLED=1 OSRC_HUB_NO_OPEN=1 OSRC_MC_AUTO_OPEN=0
unset CLAUDE_CODE_SESSION_ID OSRC_HUB_FAST OSRC_HUB_PORT OSRC_HUB_EXPORT_WAIT OSRC_HUB_EXPORT_MAX OSRC_HUB_CALLER_PID TMUX
mkdir -p "$HOME" "$OSRC_HOME/hub" "$OSRC_HOME/jobs"
lib() { ( set +u; unset OUTSOURCERER_DEPTH; OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; "$@" ); }

if ! python3 -I -c 'import socket; socket.socket().bind(("127.0.0.1", 0))' 2>/dev/null; then
  ok "loopback denied by the sandbox: the server checks need a direct host run"
else
# srv <engine-body> [name=value ...]: a real hub_server.py with a stand-in engine; sets PORT, H (its home), PID.
# The engine logs one line per export to $H/runs; $1 is what it does then.
N=0; TOK=0123456789abcdef0123456789abcdef
srv() {
  local body="$1" i; shift; N=$((N + 1)); H="$TMP/srv$N"; mkdir -p "$H/hub/projects" "$H/jobs"; chmod 700 "$H/hub"
  printf '#!/bin/sh\n[ "$2" = export ] || { echo "{\\"limits\\":[]}"; exit 0; }\necho "$$ ${OSRC_HUB_CALLER_PID:-none}" >> "%s/runs"\nn=$(grep -c . "%s/runs")\n%s\n' "$H" "$H" "$body" > "$H/engine"; chmod +x "$H/engine"
  env "$@" OSRC_HUB_TOKEN="$TOK" python3 -I "$LIB/hub_server.py" --port 0 --page "$LIB/hub.html" --engine "$H/engine" --state-home "$H" --no-open > "$H/out" 2> "$H/err" &
  PID=$!; PIDS="$PIDS $PID"; PORT=""
  for i in $(seq 1 120); do PORT="$(sed -n 's|.*http://127\.0\.0\.1:\([0-9]*\)/.*|\1|p' "$H/out" 2>/dev/null | head -1)"; [ -n "$PORT" ] && break; sleep 0.25; done
  [ -n "$PORT" ] || { no "server did not start: $(cat "$H/err")"; return 1; }
}
runs() { grep -c . "$H/runs" 2>/dev/null || true; }
get() { curl -s -m 60 -H "X-Hub-Token: $TOK" "http://127.0.0.1:$PORT$1"; }
post() { curl -s -m 60 -w '\n%{http_code}' -X POST -H "X-Hub-Token: $TOK" "http://127.0.0.1:$PORT$1"; }
until_runs() { local i; for i in $(seq 1 240); do [ "$(runs)" -ge "$1" ] && return 0; sleep 0.25; done; return 1; }
started() { local i; for i in $(seq 1 240); do grep -q 'startup export done' "$H/err" && return 0; sleep 0.25; done; return 1; }
DOC='echo "{\"generated_at\":$n,\"projects\":[{\"id\":\"p$n\",\"name\":\"P\",\"lanes\":[]}],\"limits\":[]}"'

echo "=== refresh: losing the turn is not a failure ==="
srv '[ "$n" = 1 ] || { echo "another export is still running" >&2; exit 75; }; '"$DOC" OSRC_HUB_REFRESH_SECS=600 && started
for q in "" "?plans"; do
  r="$(post "/api/refresh$q")"
  [ "${r##*$'\n'}" = 200 ] && jq -e '.busy == true and .projects[0].id == "p1"' >/dev/null 2>&1 <<<"${r%$'\n'*}" \
    && ok "refresh$q while another export runs: 200 with the last good copy, marked busy" || no "refresh$q: $r"
done
get /api/projects | jq -e '(.export_error == null) and (.busy == null) and .projects[0].id == "p1"' >/dev/null \
  && ok "and the page is not told that exports fail" || no "projects: $(get /api/projects)"
srv 'echo broken >&2; exit 1' OSRC_HUB_REFRESH_SECS=600 && started
r="$(post /api/refresh)"; [ "${r##*$'\n'}" = 500 ] && grep -q broken <<<"$r" && ok "a failing export still answers 500 with its reason" || no "failing refresh: $r"
srv 'exit 75' OSRC_HUB_REFRESH_SECS=600 && started
r="$(post /api/refresh)"; [ "${r##*$'\n'}" = 503 ] && ok "crowded out with nothing to show yet: 503, never an empty page" || no "busy without a copy: $r"

echo "=== caller: the export knows whose it is ==="
[ "$(awk 'NR == 1 { print $2 }' "$H/runs")" = "$PID" ] && ok "the export is told the server's pid" || no "caller pid: $(cat "$H/runs") want $PID"

echo "=== inline: no export inside a request that cannot wait for it ==="
srv '[ "$n" = 1 ] && sleep 4; '"$DOC" OSRC_HUB_REFRESH_SECS=600 OSRC_HUB_SNAP_SECS=2 && started
touch "$H/rate-limits.json"; echo '{}' > "$H/hub/projects/other.json"   # a change no single project explains: a full export
t0="$(date +%s)"; j="$(get /api/projects)"
[ "$(runs)" = 1 ] && jq -e '.projects[0].id == "p1"' >/dev/null <<<"$j" && ok "full exports take longer than a request waits: the saved copy answers, nothing is started" || no "inline: runs=$(runs) $(( $(date +%s) - t0 ))s $j"
srv "$DOC" OSRC_HUB_REFRESH_SECS=600 OSRC_HUB_SNAP_SECS=20 && started
touch "$H/rate-limits.json"; echo '{}' > "$H/hub/projects/other.json"
get /api/projects | jq -e '.projects[0].id == "p2"' >/dev/null && ok "where exports are quick, a change still shows on the next poll" || no "quick inline: runs=$(runs)"
srv '[ "$n" = 1 ] || sleep 30; '"$DOC" OSRC_HUB_REFRESH_SECS=600 OSRC_HUB_SNAP_SECS=1 && started
echo '{}' > "$H/hub/projects/p1.json"
get /api/projects >/dev/null; a="$(runs)"; echo '{"x":1}' > "$H/hub/projects/p1.json"; get /api/projects >/dev/null; get /api/projects >/dev/null
[ "$a" = 2 ] && [ "$(runs)" = 2 ] && ok "a one-project export that ran out of time is not tried again on every poll" || no "repeat inline: first $a then $(runs)"

s="$(sed -n 's/^SNAP_EXPORT_SECS = .* or \([0-9]*\)).*/\1/p' "$LIB/hub_server.py")"; p="$(sed -n "s/.*? 645000 : \([0-9]*\)).*/\1/p" "$LIB/hub.html")"
[ "${s:-99}" -gt 0 ] && [ "${s:-99}" -lt "$((${p:-0} / 1000))" ] && ok "an export inside a poll ends ($s s) before the page gives up ($((p / 1000)) s)" || no "a poll may outlast the page: server '$s' s, page '$p' ms"
srv '[ "$n" = 1 ] || sleep 6; '"$DOC" OSRC_HUB_REFRESH_SECS=600 OSRC_HUB_EXPORT_MAX=1 && started   # 31 s in all
( post /api/refresh > "$TMP/r1" ) & R1=$!; until_runs 2; r="$(post /api/refresh)"; wait "$R1"
[ "${r##*$'\n'}" = 200 ] && jq -e '.busy == null and .projects[0].id == "p3"' >/dev/null <<<"${r%$'\n'*}" && ok "a refresh behind another one waits its turn and brings its own export" || no "second refresh: $r"

echo "=== rest: slow exports do not run back to back ==="
srv 'sleep 3; '"$DOC" OSRC_HUB_REFRESH_SECS=1 OSRC_HUB_SNAP_SECS=1 && started
e0="$(date +%s)"; for i in $(seq 1 16); do echo "$i" > "$H/rate-limits.json"; get /api/answers >/dev/null; [ "$(runs)" -ge 2 ] && break; sleep 0.5; done
w=$(( $(date +%s) - e0 )); [ "$(runs)" -ge 2 ] && [ "$w" -ge 4 ] && ok "after a 3 s export the next one waits about 6 s, changes or not (waited $w s)" || no "rest: runs=$(runs) after $w s"

echo "=== record: another hub leaves with serve.json ==="
rm -f "$H/hub/serve.json"; for i in $(seq 1 60); do [ -s "$H/hub/serve.json" ] && break; sleep 0.25; done
[ "$(jq -r .pid "$H/hub/serve.json" 2>/dev/null)" = "$PID" ] && ok "a lost serve.json is written again" || no "serve.json not restored"
echo '{"pid":1,"port":2}' > "$H/hub/serve.json"; sleep 2.5
[ "$(jq -r .pid "$H/hub/serve.json")" = 1 ] && ok "one that names another hub is left alone" || no "overwrote another hub's record"
fi

echo "=== version: a hub makes way for a newer engine only ==="
command -v ps >/dev/null 2>&1 && ps -p $$ -ww -o command= >/dev/null 2>&1 || { echo "SKIP: no ps -o here"; echo "RESULT: $pass passed, $fail failed"; [ "$fail" = 0 ]; exit; }
for c in "0.20.0 0.19.0 0" "0.19.0 0.20.0 1" "0.20.0 0.20.0 1" "0.20.0 0.9.9 0" "0.9.9 0.20.0 1" "1.0.0 0.99.99 0" "0.20.10 0.20.9 0"; do
  set -- $c; lib _osrc_mc_newer "$1" "$2"; [ $? = "$3" ] || no "newer $1 $2: want rc $3"
done; lib _osrc_mc_newer 0.20.0 "" && ok "versions compare by number, and no version counts as oldest" || no "newer than an unknown version"
V="$(sed -n 's/^OSRC_VERSION="\([^"]*\)".*/\1/p' "$SRC" | head -1)"
mkdir -p "$TMP/elsewhere"; printf 'OSRC_VERSION="0.0.0"\n' > "$TMP/elsewhere/outsourcerer.sh"
HP=""; fakehub() { # <engine> <ver-json> [home-flag]: a process that looks like a hub of ours, recorded on port 8781
  [ -z "$HP" ] || { kill "$HP" 2>/dev/null; wait "$HP" 2>/dev/null; }
  bash -c "sleep 300; : hub_server.py ${3:---state-home} $OSRC_HOME --engine $1 --scan 0" & HP=$!; PIDS="$PIDS $HP"; sleep 0.3
  printf '{"pid":%s,"port":8781%s}\n' "$HP" "$2" > "$OSRC_HOME/hub/serve.json"; }
stale() { [ "$(lib _osrc_mc_stale_pid 8781)" = "$HP" ]; }
fakehub "$TMP/elsewhere/outsourcerer.sh" ',"ver":"99.0.0"'; lib _osrc_mc_hub_live >/dev/null && ! stale && ok "a newer hub from another install is reused, never stopped" || no "newer hub judged old"
fakehub "$TMP/elsewhere/outsourcerer.sh" ",\"ver\":\"$V\""; ! stale && ok "an equal version from another path is reused too" || no "equal version judged old"
fakehub "$TMP/elsewhere/outsourcerer.sh" ',"ver":"0.0.1"'; stale && ok "an older one makes way" || no "older hub kept"
fakehub "$TMP/elsewhere/outsourcerer.sh" ''; stale && ok "no recorded version: its engine file says which it is" || no "unrecorded old version kept"
fakehub "$TMP/gone/outsourcerer.sh" ',"ver":"99.0.0"'; stale && ok "a hub whose engine file is gone makes way, whatever its version" || no "hub without an engine kept"
fakehub "$SRC" ',"ver":"99.0.0"'; stale && ok "same path, other version (upgraded in place): it makes way" || no "in-place upgrade kept the old hub"
fakehub "$TMP/elsewhere/outsourcerer.sh" ',"ver":"0.0.1"' --osrc-home; stale && ok "a hub started by 0.19 (--osrc-home) is recognised" || no "0.19 hub not recognised"

echo "=== version: the 2-minute limit comes before any stop ==="
mkdir -p "$TMP/eng" "$TMP/bin"; printf '#!/usr/bin/env bash\necho "$*" >> "%s/started"\n' "$TMP" > "$TMP/eng/outsourcerer.sh"
printf '#!/bin/sh\necho "$1" >> "%s/opened"\n' "$TMP" > "$TMP/bin/open-rec"; chmod +x "$TMP/bin/open-rec"; echo "$TOK" > "$OSRC_HOME/hub/token"
auto() { ( set +u; export CI= OSRC_MC_AUTO_OPEN=1 OSRC_HUB_NO_OPEN=0 OSRC_MC_OPEN_CMD="$TMP/bin/open-rec" OSRC_MC_ASSUME_DESKTOP=1; unset OUTSOURCERER_DEPTH; OSRC_SOURCED=1; . "$SRC" >/dev/null 2>&1; _OSRC_FACTORY_DIR="$TMP/eng"; osrc_mc_auto_open ) 2>/dev/null; }
fakehub "$TMP/elsewhere/outsourcerer.sh" ',"ver":"0.0.1"'
: > "$OSRC_HOME/hub/autostart"; auto; sleep 0.5
kill -0 "$HP" 2>/dev/null && [ ! -e "$TMP/started" ] && [ ! -e "$TMP/opened" ] && ok "started under 2 min ago: the old hub keeps serving, nothing is stopped or opened" || no "stopped a hub inside the limit"
rm -f "$OSRC_HOME/hub/autostart"; auto; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$TMP/started" ] && break; sleep 0.25; done
[ "$(cat "$TMP/started" 2>/dev/null)" = mc ] && [ ! -e "$TMP/opened" ] && ok "after that, one mc is started to replace it, and the old page is not opened" || no "replace: started=$(cat "$TMP/started" 2>/dev/null) opened=$(cat "$TMP/opened" 2>/dev/null)"
e="$(lib _osrc_mc_stale_hub 8781 2>&1)"; rc=$?; sleep 0.3
[ "$rc" = 0 ] && ! kill -0 "$HP" 2>/dev/null && grep -q 'older code' <<<"$e" && [ ! -f "$OSRC_HOME/hub/serve.json" ] && ok "mc stops the old hub and says why" || no "mc stop: rc=$rc [$e]"

echo "RESULT: $pass passed, $fail failed"; [ "$fail" = 0 ]
