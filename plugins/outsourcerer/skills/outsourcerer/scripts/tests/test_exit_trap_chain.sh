#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# Regression for the trap-then-source leak.
# A caller that arms `trap 'rm -rf "$fixture"' EXIT` before sourcing outsourcerer.sh must
# not lose its cleanup to the engine's own EXIT trap, which is installed at source time.
# Required chain semantics:
#   - the engine's own cleanup still runs (with-mcp/hdr temp files removed),
#   - then the caller's handler runs, exactly once,
#   - and the script exits with the status it was already exiting with.
# A function that saves/restores the EXIT trap (the obligation guard) must leave the
# chained handler in place, and a re-source must not wrap the chain in itself.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${OSRC_TEST_SRC:-$HERE/../outsourcerer.sh}"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

BASE="$(mktemp -d "${TMPDIR%/}/test-exit-chain.XXXXXX")"
trap 'rm -rf "$BASE"' EXIT
export HOME="$BASE/fakehome"
mkdir -p "$HOME"

# Spawn a fresh bash that sandboxes HOME/OSRC_HOME, optionally arms a caller-style
# cleanup trap, sources the engine, optionally exercises a save/restore function,
# touches a with-mcp temp named for its own $$ (proof the engine cleanup ran or not),
# and exits with the requested status. Args: <scenario> <sandbox-dir> [exit-status]
run_child() {
  local scen="$1" sb="$2" rc="${3:-0}"
  mkdir -p "$sb/fx" "$sb/home"
  env HOME="$sb" OSRC_HOME="$sb/home" OSRC_SOURCED=1 bash -c '
    scen="$1"; sb="$2"; rc="$3"; src="$4"
    set --
    case "$scen" in
      bare) ;;
      notrap) ;;
      rcsave) trap "rc=\$?; echo \"saw=\$rc\" >> \"$sb/saw\"; exit \$rc" EXIT ;;
      *)    trap "rm -rf \"$sb/fx\"; echo fired >> \"$sb/count\"" EXIT ;;
    esac
    . "$src" >/dev/null 2>&1
    touch "$OSRC_HOME/with-mcp-$$.json"
    case "$scen" in
      notrap)   trap -p EXIT > "$sb/trapout" ;;
      save)     _obligation_guard_begin oid sid; _obligation_guard_end ;;
      cs)       _csout="$(_obligation_guard_begin oid sid; _obligation_guard_end; echo inner)"
                [ -d "$sb/fx" ] && : > "$sb/csalive" ;;
      resource) . "$src" >/dev/null 2>&1 ;;
    esac
    exit "$rc"
  ' _ "$scen" "$sb" "$rc" "$SRC"
}

fx_gone()  { [ ! -d "$1/fx" ]; }
mcp_gone() { ! ls "$1/home/"with-mcp-*.json >/dev/null 2>&1; }
count_is() { [ -f "$1/count" ] && [ "$(wc -l < "$1/count" | tr -d ' ')" = "$2" ]; }

# --- (a) caller trap + exit 0: fixture gone, engine cleanup ran, handler once ------
SB="$BASE/a"; run_child chain "$SB" 0; rc=$?
[ "$rc" -eq 0 ] && ok "chain: exit 0 preserved" || bad "chain: rc=$rc want 0"
fx_gone "$SB" && ok "chain: caller's rm -rf fixture fired" || bad "chain: fixture leaked at $SB/fx"
mcp_gone "$SB" && ok "chain: engine cleanup still ran (with-mcp file removed)" || bad "chain: engine cleanup lost"
count_is "$SB" 1 && ok "chain: caller handler ran exactly once" || bad "chain: handler count '$(cat "$SB/count" 2>/dev/null | wc -l | tr -d " ")'"

# --- (b) caller trap + exit 3: status survives both halves -------------------------
SB="$BASE/b"; run_child chain "$SB" 3; rc=$?
[ "$rc" -eq 3 ] && ok "chain: exit 3 preserved through the chain" || bad "chain: rc=$rc want 3"
fx_gone "$SB" && ok "chain+rc3: fixture still removed" || bad "chain+rc3: fixture leaked"

# --- (c) no prior trap: engine cleanup behaves exactly as before -------------------
SB="$BASE/c"; run_child bare "$SB" 0; rc=$?
[ "$rc" -eq 0 ] && ok "bare: exit 0" || bad "bare: rc=$rc"
mcp_gone "$SB" && ok "bare: engine cleanup runs unchanged with no caller trap" || bad "bare: with-mcp file leaked"
[ ! -f "$SB/count" ] && ok "bare: nothing phantom-fired without a caller trap" || bad "bare: count file appeared"

# --- (c2) no prior trap: the armed EXIT trap is the engine's plain cleanup trap,
# byte-identical to the pre-chain form (no _osrc_rc capture, no trailing exit), plus the
# Antigravity staged-home cleanup --
exp='trap -- '"'"'if [ "${BASH_SUBSHELL:-0}" -eq 0 ] && [ "${BASH_SUBSHELL:-0}" = "${_OSRC_ARMED_LVL:-0}" ]; then _devin_skills_lock_release 2>/dev/null; type _agy_lean_home_cleanup >/dev/null 2>&1 && _agy_lean_home_cleanup "${AGY_STAGED_HOME:-}" 2>/dev/null; rm -f "$OSRC_HOME/with-mcp-$$.json" "$OSRC_HOME/.hdr.$$."* 2>/dev/null; ! declare -F _team_leave >/dev/null || _team_leave; fi'"'"' EXIT'
SB="$BASE/c2"; run_child notrap "$SB" 0
[ "$(cat "$SB/trapout" 2>/dev/null)" = "$exp" ] \
  && ok "notrap: trap -p is byte-identical to the plain engine cleanup trap" \
  || bad "notrap: trap -p gave '$(cat "$SB/trapout" 2>/dev/null)'"

# --- (d) a save/restore function leaves the chain armed ----------------------------
SB="$BASE/d"; run_child save "$SB" 0; rc=$?
fx_gone "$SB" && ok "save/restore: caller handler survives the obligation guard" || bad "save/restore: fixture leaked after guard end"
mcp_gone "$SB" && ok "save/restore: engine cleanup still runs after guard end" || bad "save/restore: engine cleanup lost"

# --- (e) re-sourcing must not wrap the chain in itself -----------------------------
SB="$BASE/e"; run_child resource "$SB" 0; rc=$?
[ "$rc" -eq 0 ] && ok "re-source: exits normally (no self-recursive chain)" || bad "re-source: rc=$rc"
fx_gone "$SB" && ok "re-source: caller handler still fires once" || bad "re-source: fixture leaked"
count_is "$SB" 1 && ok "re-source: handler ran exactly once" || bad "re-source: handler fired '$(wc -l < "$SB/count" 2>/dev/null | tr -d " ")' times"

# --- (f) a caller handler that reads $? must see the PENDING status --------------
# The engine cleanup's own last-command status must not leak into the caller's view:
# with `trap 'rc=$?; ...; exit $rc'` a failing script must stay failing.
SB="$BASE/f"; run_child rcsave "$SB" 3; rc=$?
[ "$rc" -eq 3 ] && ok "rcsave: exit 3 survives a handler that exits with \$?" || bad "rcsave: rc=$rc want 3"
[ "$(cat "$SB/saw" 2>/dev/null)" = "saw=3" ] && ok "rcsave: handler read \$? = 3 (pending, not engine cleanup's)" || bad "rcsave: handler saw '$(cat "$SB/saw" 2>/dev/null)' want saw=3"

# --- (g) same handler shape, exit 0: unchanged -----------------------------------
SB="$BASE/g"; run_child rcsave "$SB" 0; rc=$?
[ "$rc" -eq 0 ] && ok "rcsave: exit 0 unchanged" || bad "rcsave: rc=$rc want 0"
[ "$(cat "$SB/saw" 2>/dev/null)" = "saw=0" ] && ok "rcsave: handler read \$? = 0" || bad "rcsave: saw '$(cat "$SB/saw" 2>/dev/null)' want saw=0"

# --- (h) a save/restore inside $( ) must not run the caller handler there --------
# _obligation_guard_end evals the saved `trap -p` output; inside a command
# substitution that arms the chain in the subshell, and bash reports
# BASH_SUBSHELL=0 while that trap fires at subshell exit. The caller's handler
# belongs to the sourcing shell only.
SB="$BASE/h"; run_child cs "$SB" 0; rc=$?
[ -f "$SB/csalive" ] && ok "cs: caller handler did not fire inside \$( )" || bad "cs: \$( ) ran the caller handler early"
fx_gone "$SB" && ok "cs: caller handler still fires at real exit" || bad "cs: fixture leaked"
count_is "$SB" 1 && ok "cs: handler ran exactly once" || bad "cs: handler fired '$(wc -l < "$SB/count" 2>/dev/null | tr -d " ")' times"

# --- (i) engine sourced DIRECTLY inside $( ) must not run the caller handler there ---
# The release-suite shape: a suite arms `trap cleanup EXIT`, then a check does
# `v="$( . "$SRC"; ... )"` with no inner ( ) wrapper. `trap -p` shows the caller's
# handler inside the substitution, so the chain captures it; bash 3.2 (macOS CI) fires
# the substitution's EXIT trap with BASH_SUBSHELL already reset to 0, and the chain's
# level guard used to mistake that for the real exit -- running the caller's
# `rm -rf "$T"` mid-suite (test_release_0175 macOS shard: scratch dir deleted at
# section 15, mode-hint checks then passed vacuously on empty input). The armed-level
# record must hold the handler for the sourcing shell's own exit.
run_child_srcs_trap() {
  local sb="$1"
  mkdir -p "$sb/fx" "$sb/home"
  env HOME="$sb" OSRC_HOME="$sb/home" OSRC_SOURCED=1 bash -c '
    sb="$1"; src="$2"; set --
    trap "rm -rf \"$sb/fx\"; echo fired >> \"$sb/count\"" EXIT
    _out="$( . "$src" >/dev/null 2>&1; echo inner )"
    [ -d "$sb/fx" ] && : > "$sb/csalive"
    exit 0
  ' _ "$sb" "$SRC"
}
SB="$BASE/i"; run_child_srcs_trap "$SB"
[ -f "$SB/csalive" ] && ok "srcs: caller handler did not fire at \$( ) exit"   || bad "srcs: \$( ) sourcing ran the caller handler early (bash 3.2 trap-level bug)"
fx_gone "$SB" && ok "srcs: caller handler still fires at real exit" || bad "srcs: fixture leaked"
count_is "$SB" 1 && ok "srcs: handler ran exactly once"   || bad "srcs: handler fired '$(wc -l < "$SB/count" 2>/dev/null | tr -d " ")' times"

# --- (j) same shape with NO caller trap: engine cleanup must not fire at $( ) exit ---
# The plain engine trap (no chain) armed inside a command substitution used to remove
# the sourcing shell's own with-mcp temp at substitution exit under bash 3.2.
run_child_srcs_notrap() {
  local sb="$1"
  mkdir -p "$sb/home"
  env HOME="$sb" OSRC_HOME="$sb/home" OSRC_SOURCED=1 bash -c '
    sb="$1"; src="$2"; set --
    touch "$OSRC_HOME/with-mcp-$$.json"
    _out="$( . "$src" >/dev/null 2>&1; echo inner )"
    [ -e "$OSRC_HOME/with-mcp-$$.json" ] && : > "$sb/mcpalive"
    exit 0
  ' _ "$sb" "$SRC"
}
SB="$BASE/j"; run_child_srcs_notrap "$SB"
[ -f "$SB/mcpalive" ] && ok "srcs-notrap: engine cleanup did not fire at \$( ) exit"   || bad "srcs-notrap: \$( ) sourcing removed the main shell's with-mcp file (bash 3.2 trap-level bug)"

# --- (k) a $( ) that installs its OWN EXIT handler before sourcing keeps it ---------
# A wrapper that takes a lock in the substitution and releases it from its own EXIT trap
# must still run that handler when the engine is sourced after it (bash 3.2 lost it when
# the engine re-armed the trap inside the substitution; the lock then leaked).
run_child_own_trap() {
  local sb="$1"
  mkdir -p "$sb/home"
  env HOME="$sb" OSRC_HOME="$sb/home" OSRC_SOURCED=1 bash -c '
    sb="$1"; src="$2"; set --
    trap "echo parent >> \"$sb/parent\"" EXIT
    _out="$( trap "echo own >> \"$sb/own\"" EXIT; . "$src" >/dev/null 2>&1; echo inner )"
    exit 0
  ' _ "$sb" "$SRC"
}
SB="$BASE/k"; run_child_own_trap "$SB"
[ "$(cat "$SB/own" 2>/dev/null)" = "own" ] && ok "own-trap: the substitution's own EXIT handler ran once" || bad "own-trap: substitution handler ran '$(cat "$SB/own" 2>/dev/null | wc -l | tr -d " ")' times, want 1"
[ "$(cat "$SB/parent" 2>/dev/null)" = "parent" ] && ok "own-trap: parent handler ran once, at the real exit" || bad "own-trap: parent handler ran '$(cat "$SB/parent" 2>/dev/null | wc -l | tr -d " ")' times, want 1"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
