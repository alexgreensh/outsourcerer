#!/usr/bin/env bash
# test_cloudrun_winpty.sh: #92, `cloud start --vehicle claude` on Git Bash (no tmux).
# claude --cloud refuses to run without a terminal. On Git Bash the launcher must route claude
# through the REAL winpty broker (scripts/outsourcerer-winpty-broker.sh, the one `session start`
# uses). Windows cannot run here, so the platform is faked: OSRC_PLATFORM=windows, tmux hidden,
# and a fake `winpty` on PATH that records its argv and cwd, marks the child as having a terminal
# (FAKE_TTY=1), and execs it. The stub claude refuses --cloud without FAKE_TTY, exactly like the
# real one refuses without a TTY. OFFLINE ONLY; every path is a scratch mktemp dir.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }

TMP="$(mktemp -d)"
export HOME="$TMP/home"; mkdir -p "$HOME"
export OSRC_HOME="$TMP/osrc-home"; mkdir -p "$OSRC_HOME"
cleanup() {
  local p
  for p in $(cat "$TMP"/pids 2>/dev/null); do kill "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT

. "$SRC" >/dev/null 2>&1
SCRIPTS="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPT_DIR="$SCRIPTS"   # outsourcerer.sh resolves the broker from SCRIPT_DIR (session start does too)

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

STUB="$TMP/bin"; mkdir -p "$STUB"
export WP_LOG="$TMP/winpty.argv"; export CL_MODE="$TMP/claude.mode"
cat > "$STUB/winpty" <<'EOF'
#!/usr/bin/env bash
# fake winpty: record argv + cwd, drop -X flags, give the child a "terminal", run it.
{ echo "=== winpty"; echo "cwd=$PWD"; printf '<%s>\n' "$@"; } >> "$WP_LOG"
while [ $# -gt 0 ]; do case "$1" in -X*) shift ;; *) break ;; esac; done
export FAKE_TTY=1
exec "$@"
EOF
cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  auth) echo '{"loggedIn": true}'; exit 0 ;;
  --help|-h|help) echo "Usage: claude [options]"; echo "  --cloud [description]"; exit 0 ;;
  --cloud)
    if [ "${FAKE_TTY:-}" != 1 ]; then
      echo "Error: --cloud requires an interactive terminal."; exit 1
    fi
    echo "$$" >> "$(dirname "$CL_MODE")/pids"
    case "$(cat "$CL_MODE" 2>/dev/null)" in
      fail) echo "Error: something broke before a session existed"; exit 1 ;;
      hang) echo "Preparing cloud session..."; sleep 60; exit 0 ;;
    esac
    echo "Claude session started: https://claude.ai/code/session_winpty92"; sleep 3; exit 0 ;;
esac
exit 0
EOF
chmod +x "$STUB"/*
export PATH="$STUB:$PATH"
CLI="$STUB/claude"

# Faked Git Bash: tmux is absent whatever this host has. winpty presence follows PATH (the stub),
# unless NO_WINPTY=1 hides it.
gitbash() {
  OSRC_PLATFORM=windows
  have() {
    case "$1" in
      tmux) return 1 ;;
      winpty) [ "${NO_WINPTY:-0}" != 1 ] && command -v winpty >/dev/null 2>&1 ;;
      *) command -v "$1" >/dev/null 2>&1 ;;
    esac
  }
}
unset OSRC_CLOUD_ASSUME_TTY

# ---------------------------- route + vehicle check ----------------------------
r="$( gitbash; _cloudrun_tty_route 2>/dev/null )"
[ "$r" = winpty ] && ok "Git Bash, no tmux, winpty + broker present -> winpty route" || bad "route was '$r'"

r="$( gitbash; OSRC_PLATFORM=linux; _cloudrun_tty_route 2>/dev/null )"; rc=$?
[ $rc -ne 0 ] && [ -z "$r" ] && ok "winpty off Git Bash is not used (broker is Windows-only)" || bad "non-windows route '$r' rc=$rc"

out="$( gitbash; _cloudrun_vehicle_ok claude "" "$CLI" 2>&1 )"; rc=$?
[ $rc -eq 0 ] && ok "claude vehicle usable on Git Bash through winpty" || bad "claude vehicle refused on Git Bash with winpty (rc=$rc): $out"

v="$( gitbash; _cloudrun_pick_vehicle auto env-1 "$CLI" 2>/dev/null )"
[ "$v" = claude ] && ok "auto picks claude on Git Bash with winpty" || bad "auto picked '$v'"

out="$( gitbash; NO_WINPTY=1; _cloudrun_vehicle_ok claude "" "$CLI" 2>&1 )"; rc=$?
if [ $rc -ne 0 ] && grep -q 'needs a terminal' <<<"$out" && grep -q 'winpty' <<<"$out"; then
  ok "neither tmux nor winpty -> refused up front, reason names winpty"
else bad "no-winpty not refused properly (rc=$rc): $out"; fi

out="$( gitbash; SCRIPT_DIR="$TMP/empty"; _cloudrun_vehicle_ok claude "" "$CLI" 2>&1 )"; rc=$?
if [ $rc -ne 0 ] && grep -q 'broker is missing' <<<"$out"; then
  ok "winpty but no broker file -> refused, reason names the missing broker"
else bad "missing broker not refused (rc=$rc): $out"; fi

out="$( gitbash; OSRC_PLATFORM=linux; _cloudrun_vehicle_ok claude "" "$CLI" 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'tmux' <<<"$out" && ok "Linux/mac without tmux: still refused, names tmux" || bad "non-windows no-tmux (rc=$rc): $out"

# ---------------------------- launch through the broker ----------------------------
ROOT="$TMP/repo"; mkdir -p "$ROOT"; CD="$TMP/cloud"; mkdir -p "$CD"
: > "$WP_LOG"; : > "$CL_MODE"
lo="$( gitbash; OSRC_CLOUD_LAUNCH_WAIT=10 _cloudrun_launch claude /dev/null "do the brief" "$CD/a.log" "$CD/a.pid" "$ROOT" main "" "" "opus" "$CLI" )"; rc=$?
ref="$(sed -n 2p <<<"$lo")"
[ $rc -eq 0 ] && [ "$ref" = "url:https://claude.ai/code/session_winpty92" ] \
  && ok "launch on Git Bash returns the session link (claude got a terminal)" || bad "launch rc=$rc out='$lo' log=$(cat "$CD/a.log" 2>/dev/null)"
exp="$(printf '<%s>\n' -Xallow-non-tty -Xplain python3 -I "$_KEYCARD_PY" claude opus "" "$_KEYCARD_CONFIG" "$CLI" --cloud "do the brief" --model opus)"
got="$(sed -n '/^</p' "$WP_LOG")"
[ "$got" = "$exp" ] && ok "broker ran: winpty -Xallow-non-tty -Xplain <environment filter> <claude> --cloud <pack> --model opus" \
  || bad "winpty argv: got [$got] want [$exp]"
grep -qx "cwd=$ROOT" "$WP_LOG" && ok "claude runs in the repo root" || bad "winpty cwd: $(grep cwd= "$WP_LOG")"
grep -q 'session_winpty92' "$CD/a.log" && ok "claude's output is copied into the launch log" || bad "launch log: $(cat "$CD/a.log")"
pid="$(cat "$CD/a.pid" 2>/dev/null)"; [ -n "$pid" ] && echo "$pid" >> "$TMP/pids"
ls "$CD"/a.log.*/tty/launch.bash >/dev/null 2>&1 && ok "broker state dir holds launch.bash (declare -p LAUNCH, session's format)" || bad "no launch.bash"

# A claude that dies before printing a link: launch fails and its own words reach the log.
: > "$WP_LOG"; echo fail > "$CL_MODE"
( gitbash; OSRC_CLOUD_LAUNCH_WAIT=10 _cloudrun_launch claude /dev/null "p" "$CD/b.log" "$CD/b.pid" "$ROOT" main "" "" "" "$CLI" ) >/dev/null; rc=$?
[ $rc -ne 0 ] && grep -q 'something broke' "$CD/b.log" \
  && ok "failed claude under winpty -> launch fails, its error is in the log" || bad "failed launch rc=$rc log=$(cat "$CD/b.log")"

# A claude that never prints a link: launch fails after the wait and stops winpty + claude.
: > "$WP_LOG"; echo hang > "$CL_MODE"; : > "$TMP/pids.before"; cp "$TMP/pids" "$TMP/pids.before" 2>/dev/null
( gitbash; OSRC_CLOUD_LAUNCH_WAIT=3 _cloudrun_launch claude /dev/null "p" "$CD/c.log" "$CD/c.pid" "$ROOT" main "" "" "" "$CLI" ) >/dev/null; rc=$?
cpid="$(tail -1 "$TMP/pids" 2>/dev/null)"; bpid="$(cat "$CD/c.pid" 2>/dev/null)"
sleep 2
if [ $rc -ne 0 ] && [ -n "$cpid" ] && ! kill -0 "$cpid" 2>/dev/null && ! kill -0 "$bpid" 2>/dev/null; then
  ok "link-less claude: launch fails and the broker + claude are stopped"
else bad "hang cleanup: rc=$rc claude=$cpid alive=$(kill -0 "$cpid" 2>/dev/null && echo y) broker alive=$(kill -0 "$bpid" 2>/dev/null && echo y)"; fi

# Off Git Bash without tmux nothing changes: no winpty call (the nohup path, refused up front in start).
: > "$WP_LOG"; : > "$CL_MODE"
( gitbash; OSRC_PLATFORM=linux; OSRC_CLOUD_LAUNCH_WAIT=2 _cloudrun_launch claude /dev/null "p" "$CD/d.log" "$CD/d.pid" "$ROOT" main "" "" "" "$CLI" ) >/dev/null
[ ! -s "$WP_LOG" ] && ok "non-windows host never routes through winpty" || bad "winpty called off windows: $(cat "$WP_LOG")"

# ---------------------------- doctor ----------------------------
out="$( gitbash; _cloudrun_doctor_tty 2>&1 )"
grep -q 'cloud: claude vehicle: ready via the winpty broker' <<<"$out" && ok "doctor: Git Bash + winpty -> claude vehicle ready via winpty" || bad "doctor ready: $out"
out="$( gitbash; NO_WINPTY=1; _cloudrun_doctor_tty 2>&1 )"
grep -q 'cloud: claude vehicle: unavailable (Git Bash has no tmux, and winpty' <<<"$out" && ok "doctor: no winpty -> unavailable, says why" || bad "doctor unavailable: $out"
grep -q '^  tmux: not installed' <<<"$out" && ok "doctor keeps its tmux line" || bad "doctor tmux line: $out"
grep -q '_cloudrun_doctor_tty' "$SRC" && ok "doctor calls the cloud vehicle line" || bad "doctor does not call _cloudrun_doctor_tty"

echo
echo "=== $pass passed, $fail failed ==="
[ $fail -eq 0 ]
