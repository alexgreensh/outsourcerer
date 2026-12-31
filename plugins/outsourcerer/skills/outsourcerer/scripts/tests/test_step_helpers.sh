#!/usr/bin/env bash
# A loop step ends with everything it started. On Windows nothing can leave its group, so helpers that
# other work shares (Mission Control, plan driver, disk pass, watcher) must not start inside one.
# Runs on macOS, Linux and Windows Git Bash.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
export HOME="$OSRC_TEST_ROOT/h" OSRC_HOME="$OSRC_TEST_ROOT/o"
mkdir -p "$HOME" "$OSRC_HOME"
LIB="$HERE/../lib"; T="$OSRC_TEST_ROOT"; pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

# 1. A real step: it carries the mark on Windows only, and its leftovers are gone when it returns.
d="$T/loop"; mkdir -p "$d"; echo 1 > "$d/attempt"; echo "$$" > "$d/pid"
cat > "$T/step.sh" <<'EOF'
printf '%s' "${OSRC_STEP_GROUP:-}" > "$1/mark"
sleep 120 & echo $! > "$1/left"
EOF
BASHX="$(command -v bash)"; ARGD="$d"; STEP="$T/step.sh"
if command -v cygpath >/dev/null 2>&1; then BASHX="$(cygpath -w "$BASHX")"; ARGD="$(cygpath -m "$d")"; STEP="$(cygpath -m "$STEP")"; fi
python3 -I "$LIB/loop_guard.py" run "$ARGD" delegate "$$" 0 "$BASHX" "$STEP" "$ARGD" >"$T/step.out" 2>&1 &
wait $! 2>/dev/null   # the guard ends with its own group; the step's result is the file it saved first
rc="$(cat "$d/exit-loop-a1-delegate" 2>/dev/null)"
[ "$rc" = 0 ] && ok "the step ran" || bad "step rc=$rc: $(cat "$T/step.out")"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) want=1 ;; *) want="" ;; esac
[ -f "$d/mark" ] && [ "$(cat "$d/mark")" = "$want" ] && ok "the step's mark is '$want' on this system" || bad "mark: '$(cat "$d/mark" 2>&1)', wanted '$want'"
left="$(cat "$d/left" 2>/dev/null)"; i=0
while [ -n "$left" ] && kill -0 "$left" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
[ -n "$left" ] && ! kill -0 "$left" 2>/dev/null && ok "what the step left running stopped with it" || bad "left running: '$left'"

# 2. Each shared helper starts normally, and stays unstarted under the mark. `nohup` only leaves a note.
mkdir -p "$T/bin"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/started"\n' "$T" > "$T/bin/nohup"; chmod +x "$T/bin/nohup"
try() { # <mark> <function...>
  rm -f "$T/started"
  ( export PATH="$T/bin:$PATH" OSRC_STEP_GROUP="$1"; shift
    OSRC_SOURCED=1; . "$HERE/../outsourcerer.sh" >/dev/null 2>&1
    setup; "$@" ) >"$T/out" 2>&1
  i=0; while [ ! -s "$T/started" ] && [ "$i" -lt "${WAIT:-20}" ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$T/started" ]
}
check() { # <name> <function...>
  local n="$1"; shift
  if WAIT=50 try "" "$@"; then ok "$n starts outside a step"; else bad "$n did not start: $(tail -3 "$T/out")"; fi
  if try 1 "$@"; then bad "$n started inside a step"; else ok "$n stays unstarted inside a step"; fi
}
setup() {
  _osrc_mc_headless() { return 1; }; _osrc_mc_tab_recent() { return 1; }; _osrc_mc_real_home() { return 0; }
  _osrc_mc_hub_live() { return 1; }; rm -f "$(_osrc_mc_dir)/autostart"; unset OSRC_HUB_NO_OPEN OSRC_MC_AUTO_OPEN
}
check "Mission Control" osrc_mc_auto_open
setup() { mkdir -p "$OSRC_HOME/disk-claims"; : > "$OSRC_HOME/disk-claims/sweep.on"; }
check "the disk pass" _osrc_sweep_tick
setup() {
  local pd; _pa_enabled() { return 0; }; _pa_alive() { return 1; }; _pa_fresh() { return 0; }
  _pa_get() { case "$2" in mode) echo on ;; finished) echo false ;; depth) echo 0 ;; cwd) echo "$OSRC_HOME" ;; esac; }
  _pa_owner() { :; }; pd="$(_plan_dir p)"; mkdir -p "$pd"; echo '{}' > "$pd/auto.json"; rm -f "$pd/keeper.spawn"
}
check "the plan driver" _pa_ensure p
setup() {
  _ws_daemon_pid() { :; }; _ws_follows() { return 0; }; mkdir -p "$(_ws_root)"
  printf '# script: %s\n' "$HERE/../outsourcerer.sh" > "$(_ws_root)/launch"
}
if [ -n "$(command -v setsid 2>/dev/null)" ]; then printf '#!/usr/bin/env bash\nexec "$@"\n' > "$T/bin/setsid"; chmod +x "$T/bin/setsid"; fi
check "the watcher" _ws_spawn
setup() { _osrc_hub_mc_find() { return 1; }; }
if try 1 cmd_hub_mc; then bad "\`mc\` started a server inside a step"
elif ! grep -q "outside the loop" "$T/out"; then bad "\`mc\` inside a step: $(tail -3 "$T/out")"
else ok "\`mc\` inside a step starts nothing"; fi

setup() { _osrc_mc_stale_pid() { echo 1; }; _osrc_mc_hub_live() { echo "1 1"; }; _osrc_mc_stop_hub() { echo stopped >> "$T/started"; }; }
if try 1 _osrc_mc_hub_reuse 1; then bad "a step stopped a hub that runs older code"; else ok "a step leaves a hub that runs older code"; fi
if try 1 _osrc_mc_hub_reuse; then bad "a step stopped a hub that does not answer"; else ok "a step leaves a hub that does not answer"; fi
if try "" _osrc_mc_hub_reuse; then ok "outside a step that hub is replaced"; else bad "a hub that does not answer was kept"; fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
