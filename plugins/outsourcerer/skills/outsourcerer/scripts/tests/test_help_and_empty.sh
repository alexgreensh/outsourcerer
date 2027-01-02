#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
set -eu
cd "$(dirname "$0")/.."
T="$(mktemp -d "${TMPDIR%/}/help-empty.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export HOME="$T" OSRC_HOME="$T/state" OSRC_CLAUDE_SESSIONS_DIR="$T/peers"
python3 -I -c '
import os, signal, subprocess
p = subprocess.Popen(["bash", "-eu"], start_new_session=True)
try:
    raise SystemExit(p.wait(timeout=300))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait()
    raise
' <<'BASH'
OSRC_SOURCED=1 . ./outsourcerer.sh
OSRC_MARK=fixture
osrc_hub_beat_cmd() { :; }
_blind_turn_guard() { :; }
_warn_unwatched() { :; }
trap 'echo "FAIL $args (line $LINENO, rc=$rc)"; cat "$HOME/out" "$HOME/err"' ERR
check() {
  echo "Checking $*"
  rc=0
  ( main "$@" ) </dev/null >"$HOME/out" 2>"$HOME/err" || rc=$?
}
_fleet_snapshot_collect() { echo scan >>"$HOME/probes"; return 1; }
for args in report mark; do
  check proof "$args" --help
  test "$rc" = 0
  case "$args" in report) grep -F -- --days "$HOME/out" ;; mark) grep -F false-alarm "$HOME/out" ;; esac
done
claude() { echo claude >>"$HOME/probes"; return 1; }
tmux() { echo tmux >>"$HOME/probes"; return 1; }
for args in machine 'machine ls' 'machine jobs' 'rules ls' fleet 'fleet open' 'fleet tell' 'fleet sent' 'fleet adopt' 'fleet stop' 'fleet show' 'fleet ls' 'fleet name' lane proof review hub loop 'guards list' 'guards ls'; do
  for flag in -h --help; do
    check $args "$flag"
    test "$rc" = 0
    [[ "$(<"$HOME/out")" == *"outsourcerer ${args%% *}"* ]] || false
    test ! -s "$HOME/err"
    test ! -e "$OSRC_HOME"
    test ! -e "$HOME/probes"
  done
done
for args in add review resolve; do
  check choice "$args" --help
  test "$rc" = 0
  grep -q "usage: choice $args" "$HOME/out"
  test ! -s "$HOME/err"
  test ! -e "$OSRC_HOME"
done
for args in fleet machine rules lane proof review hub loop guards; do
  check "$args" bogus --help
  test "$rc" != 0
done
# Observe the original argv at dispatch without consulting providers or merging.
cmd_estimate() { echo "estimate $*"; }
cmd_advise() { echo "advise $*"; }
cmd_land() { echo "land $*"; }
for args in 'estimate compare --help options' 'advise fix --help output' 'land --check -h t1'; do
  check $args
  test "$rc" = 0
  grep -Fxq "$args" "$HOME/out"
done
_fleet_snapshot_collect() { echo '{"schema_version":"1","items":[]}'; }
for args in 'machine ls' 'machine jobs' 'rules ls' 'fleet sent' 'fleet ls' 'hub door ls' 'lease list' 'lease ls' 'team budget ls' 'team budget --list'; do
  check $args
  test "$rc" = 0
  test ! -s "$HOME/out"
  grep -q 'outsourcerer ' "$HOME/err"
  test "$(wc -l < "$HOME/err")" -eq 1
  case "$args" in machine*|rules*|'fleet sent')
    check $args --json
    test "$rc" = 0
    jq -se '. == [[]]' "$HOME/out" >/dev/null ;;
  esac
done
echo 'PASS help, dispatch and empty lists'
BASH
