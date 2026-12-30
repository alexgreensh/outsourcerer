#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_cloud_claim.sh: one cloud start per lane id at a time, and a start that dies while launching is
# reported instead of forgotten. Offline: the launch itself is a stand-in.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-cloud-claim.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/state" OSRC_HEARTBEAT_DISABLED=1; mkdir -p "$HOME" "$OSRC_HOME/remote" "$OSRC_HOME/cloud"
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
# starter <mode> <id>: `cloud start` with a stand-in body.
#   ok: launches and registers. refuse: a gate says no. slow: waits before launching. hang: waits after launching.
cat > "$TMP/starter.sh" <<'EOS'
mode="$1" id="$2"; OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1; shift $#
_cloudrun_start() {
  _cloudrun_claim_settled "$1" && die "already registered"
  [ "$mode" != refuse ] || die "a gate said no"
  [ "$mode" != slow ] || { : > "$TMP/$1.held"; while [ ! -e "$TMP/$1.go" ]; do sleep 0.1; done; }
  _cloudrun_claim_launch "$1" || die "taken over"
  echo x >> "$TMP/$1.launches"; echo "https://claude.ai/code/session_abcdef123" > "$OSRC_HOME/cloud/$1.launch.log"
  [ "$mode" != hang ] || { : > "$TMP/$1.held"; exec sleep 60; }
  echo '{}' > "$OSRC_HOME/remote/$1.json"
}
cmd_cloud start "$id" --brief x
EOS
export SRC TMP
start() { bash "$TMP/starter.sh" "$@" 2>&1; }
held() { local i; for ((i=0; i<300; i++)); do [ -e "$TMP/$1.held" ] && return 0; sleep 0.1; done; return 1; }
left() { ls "$OSRC_HOME/cloud/$1.starting" 2>/dev/null; }
count() { grep -c x "$TMP/$1.launches" 2>/dev/null; }
lost() { OSRC_SOURCED=1 bash -c '. "$SRC" >/dev/null 2>&1; _cloudrun_orphans' 2>&1; }

out="$(start ok a)"; rc=$?
[ "$rc" = 0 ] && [ "$(count a)" = 1 ] && [ -z "$(left a)" ] && ok "a start launches once and gives the id back" || bad "start: rc=$rc $out"
out="$(start ok a)"; rc=$?
[ "$rc" != 0 ] && grep -q 'already registered' <<<"$out" && [ "$(count a)" = 1 ] && ok "a registered id is refused" || bad "registered: rc=$rc $out"
out="$(start refuse b)"; rc=$?
[ "$rc" != 0 ] && [ -z "$(left b)" ] && ok "a refused start gives the id back" || bad "refused: rc=$rc $out"

# Two at once: the second is refused while the first is still in its gates.
start slow c > "$TMP/c.out" & p=$!
held c; out="$(start ok c)"; rc=$?
[ "$rc" != 0 ] && grep -q 'being started by another command' <<<"$out" && ok "a second start of the same id is refused" || bad "second start: rc=$rc $out"
: > "$TMP/c.go"; wait "$p"; rc=$?
[ "$rc" = 0 ] && [ "$(count c)" = 1 ] && ok "the first one launches, once" || bad "first start: rc=$rc launches=$(count c) $(cat "$TMP/c.out")"

# Many at once: exactly one launch.
pids=""; for i in 1 2 3 4 5 6; do start ok many > "$TMP/many.$i" & pids="$pids $!"; done; wait $pids
[ "$(count many)" = 1 ] && ok "six starts together launch one session" || bad "six starts launched $(count many)"

# Killed before the launch: nothing ran, so a retry may go on. The dead starter's own leftover may not launch.
bash "$TMP/starter.sh" slow d > "$TMP/d.out" 2>&1 & p=$!
held d; kill -9 "$p"; wait "$p" 2>/dev/null
! grep -q 'cloud d:' <<<"$(lost)" && ok "a start killed before launching raises no warning" || bad "warning: $(lost)"
out="$(start ok d)"; rc=$?
[ "$rc" = 0 ] && [ "$(count d)" = 1 ] && ok "and its id can be used again" || bad "retry after kill: rc=$rc $out"
: > "$TMP/d.go"; for ((i=0; i<100; i++)); do grep -q 'taken over' "$TMP/d.out" && break; sleep 0.1; done
[ "$(count d)" = 1 ] && grep -q 'taken over' "$TMP/d.out" && ok "what the killed start left running does not launch a second one" || bad "leftover: launches=$(count d) $(cat "$TMP/d.out")"

# Killed after the launch: a session may run. Say so, with its link, and keep the id closed.
bash "$TMP/starter.sh" hang e > "$TMP/e.out" 2>&1 & p=$!
held e; kid="$(pgrep -P "$p" | head -1)"; kill -9 "$p"; wait "$p" 2>/dev/null; [ -z "$kid" ] || kill -9 "$kid" 2>/dev/null
out="$(lost)"
grep -q 'cloud e:.*session_abcdef123' <<<"$out" && ok "a start killed while launching is reported with its link" || bad "no warning: $out"
out="$(start ok e)"; rc=$?
[ "$rc" != 0 ] && [ "$(count e)" = 1 ] && grep -q 'untracked session may exist' <<<"$out" && ok "and its id stays closed" || bad "retry: rc=$rc $out"
rm -f "$OSRC_HOME/cloud/e.starting"; out="$(start ok e)"; rc=$?
[ "$rc" = 0 ] && ok "until a person clears it" || bad "after clearing: rc=$rc $out"

# Only the launching half is killed: the command itself reports it.
bash "$TMP/starter.sh" hang f > "$TMP/f.out" 2>&1 & p=$!
held f; kid="$(pgrep -P "$p" | head -1)"; kill -9 "$kid"; wait "$p"; rc=$?
[ "$rc" != 0 ] && grep -q 'untracked session may exist' "$TMP/f.out" && [ -n "$(left f)" ] && ok "a launch that dies under the command is reported by it" || bad "half killed: rc=$rc $(cat "$TMP/f.out")"

printf 'garbage\n' > "$OSRC_HOME/cloud/g.starting"; out="$(start ok g)"; rc=$?
[ "$rc" != 0 ] && [ -z "$(count g)" ] && grep -q 'cloud g:' <<<"$(lost)" && ok "a damaged reservation is reported, never taken" || bad "damaged: rc=$rc $out"
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
