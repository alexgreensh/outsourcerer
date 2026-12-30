#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_lane_state_crlf.sh -- a lane's record is read the same on Windows, where jq ends every line
# with CRLF. The trailing field of the record (result_rc) used to carry that CR, so a lane whose
# RESULT says rc=0 read as "RESULT reports a failing rc" and `lane ls` said failed. Same record in
# the stop guard's batch (lib/owner_state.sh).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-lane-crlf.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state" OSRC_HEARTBEAT_DISABLED=1; mkdir -p "$HOME" "$OSRC_HOME/remote"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1

# A finished cloud lane: READY at the head, no check, RESULT rc=0 (so result_rc is empty), nothing sent back.
lane() { printf '{"id":"%s","branch":"claude/%s","repo":"acme/widgets","head":"%s","head_msg":"READY","head_ready":true,"ready_head":"%s","check":null,"proof_back":"","result_rc":"","created_ts":1000,"last_push_ts":1000,"last_poll_ts":1000}\n' "$1" "$1" "$2" "$2" > "$OSRC_HOME/remote/$1.json"; }
crjq() { jq() { command jq "$@" | sed 's/$/\r/'; return "${PIPESTATUS[0]}"; }; "$@"; }

lane plain1 deadbeef
[ "$(osrc_remote_state plain1)" = ready ] && ok "plain jq: a finished lane is ready" || bad "plain jq: state $(osrc_remote_state plain1)"

lane crlf1 deadbeef
[ "$(crjq osrc_remote_state crlf1)" = ready ] && ok "CRLF jq: the same lane is still ready" || bad "CRLF jq: state $(crjq osrc_remote_state crlf1)"

lane crlf2 deadbeef
case "$(crjq _owned_live_states crlf2)" in
  "crlf2 waiting") ok "CRLF jq: the stop guard's batch reads the lane as waiting, not done" ;;
  *) bad "CRLF jq: batch said [$(crjq _owned_live_states crlf2)]" ;;
esac

# A lane whose RESULT really failed must still read failed, CR or not.
lane bad1 deadbeef
jq --arg r 1 '.result_rc=$r' "$OSRC_HOME/remote/bad1.json" > "$TMP/x" && mv "$TMP/x" "$OSRC_HOME/remote/bad1.json"
[ "$(crjq osrc_remote_state bad1)" = failed ] && ok "CRLF jq: a lane whose RESULT failed still reads failed" || bad "CRLF jq: failing lane read $(crjq osrc_remote_state bad1)"

echo "----"
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
