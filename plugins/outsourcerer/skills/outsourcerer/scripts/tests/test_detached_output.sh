#!/bin/bash
# A detached block must not keep its caller's output open. Bash keeps a saved copy of a redirected
# descriptor (`f >/dev/null` inside `$(...)`), a background child inherits it, and the caller then
# waits for the child to end.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/.." && pwd)"
W="$(mktemp -d "${TMPDIR%/}/osrc-detached.XXXXXX")" || exit 1
export HOME="$W/home"; mkdir -p "$HOME"
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); printf 'PASS: %s\n' "$1"; }
bad() { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }

# 1. Every detached block in the product closes the copies.
if out="$(python3 -I "$HERE/detached_output.py" "$ROOT")"; then ok "$out"; else bad "$out"; fi
mkdir -p "$W/bad/lib"; printf 'f() {\n  ( slow_work\n    more ) </dev/null >/dev/null 2>&1 &\n}\n' > "$W/bad/lib/x.sh"
if python3 -I "$HERE/detached_output.py" "$W/bad" >/dev/null; then bad "the check misses a block that keeps the output"; else ok "the check finds a block that keeps the output"; fi

# 2. A captured caller returns while the detached work still runs. Order, not seconds: the work
# waits for a file that only the returned caller creates.
cat > "$W/run.sh" <<'S'
. "$1/lib/disk_status.sh"; . "$1/lib/model-catalog.sh"
OSRC_HOME="$2"; OSRC_MODELS_JSON="$2/models.json"; OSRC_MODELS_AUTO_REFRESH=1 OSRC_ADVISE_NET=1 OSRC_ADVISE_AUTO_REFRESH=1
have() { :; }; _osrc_atomic_mkdir() { mkdir "$1"; }
refresh_models() { local i=0; while [ ! -e "$OSRC_HOME/returned" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i+1)); done
  [ -e "$OSRC_HOME/returned" ] && echo after > "$OSRC_HOME/order" || echo waited > "$OSRC_HOME/order"; }
x="$(_models_refresh_if_stale bootstrap >/dev/null 2>&1 || true)"
: > "$OSRC_HOME/returned"
i=0; while [ ! -s "$OSRC_HOME/order" ] && [ "$i" -lt 150 ]; do sleep 0.2; i=$((i+1)); done
cat "$OSRC_HOME/order"
S
mkdir -p "$W/state"
got="$("${BASH:-/bin/bash}" "$W/run.sh" "$ROOT" "$W/state" 2>&1)"
[ "$got" = after ] && ok "a captured caller returns before the catalog refresh ends" || bad "a captured caller waited for the catalog refresh ($got)"
printf 'test_detached_output: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
