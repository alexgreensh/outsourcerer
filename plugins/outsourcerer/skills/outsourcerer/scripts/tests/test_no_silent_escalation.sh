#!/usr/bin/env bash
# test_no_silent_escalation.sh — U2 conformance: no silent acceptEdits->bypassPermissions
# or sandbox->unsandboxed downgrade. Exercises the primitives OFFLINE (no real delegation).
# Run: bash test_no_silent_escalation.sh
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
if [ ! -f "$SRC" ]; then echo FAIL: cannot find $SRC; exit 1; fi

# Keep every durable artifact inside this temp dir, never in ~/.outsourcerer.
TMP="$(mktemp -d)"
export OSRC_HOME="$TMP"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Load the source so the functions are defined. main is not run.
. "$SRC" >/dev/null 2>&1
OSRC_SPEND_OK=1   # these cases drive delegate_* directly; consent stands in for route_delegate's spend gate
OSRC_CLOUD_ACK=1  # and for its cloud gate, which retries check again

pass=0; fail=0
ok()  { echo PASS: $1; pass=$((pass+1)); }
bad() { echo FAIL: $1; fail=$((fail+1)); }

# === Scenario 1: _perm_escalate default keeps acceptEdits on a protected path and warns. ===
OSRC_PROTECTED_PATHS="/tmp/protected"
OSRC_ALLOW_DOWNGRADE=0
OSRC_NO_BYPASS=0
mode="$(_perm_escalate acceptEdits "/tmp/protected/file" 2>"$TMP/err1.txt")"
err="$(cat "$TMP/err1.txt")"
if [ "$mode" = "acceptEdits" ]; then ok "default keeps caller mode (acceptEdits)" ; else bad "default changed mode to '$mode'"; fi
if grep -q 'protected path needs --allow-downgrade' <<<"$err"; then ok "default prints --allow-downgrade warning" ; else bad "default warning missing: $err"; fi
if grep -q 'SECURITY DOWNGRADE' <<<"$err"; then bad "default should NOT print SECURITY DOWNGRADE" ; else ok "default does not print SECURITY DOWNGRADE"; fi

# === Scenario 2: explicit per-run flag --allow-downgrade is consumed and escalates. ===
_consume_flags --allow-downgrade "some task"
if [ "${OSRC_ALLOW_DOWNGRADE:-0}" = "1" ]; then ok "--allow-downgrade flag sets OSRC_ALLOW_DOWNGRADE=1" ; else bad "--allow-downgrade not consumed"; fi
if [ "${REST[*]}" = "some task" ]; then ok "--allow-downgrade stripped from REST" ; else bad "REST still contains flag: ${REST[*]}"; fi

# === Scenario 3: OSRC_ALLOW_DOWNGRADE=1 causes escalation with a SECURITY DOWNGRADE banner. ===
OSRC_PROTECTED_PATHS="/tmp/protected"
OSRC_ALLOW_DOWNGRADE=1
mode="$(_perm_escalate acceptEdits "/tmp/protected/file" 2>"$TMP/err3.txt")"
err="$(cat "$TMP/err3.txt")"
if [ "$mode" = "bypassPermissions" ]; then ok "OSRC_ALLOW_DOWNGRADE=1 escalates to bypassPermissions" ; else bad "allow-downgrade did not escalate (got '$mode')"; fi
if grep -q 'SECURITY DOWNGRADE' <<<"$err"; then ok "escalation banner says SECURITY DOWNGRADE" ; else bad "escalation missing SECURITY DOWNGRADE banner: $err"; fi

# === Scenario 4: /tmp path is unchanged and produces no warning. ===
OSRC_PROTECTED_PATHS=/nonexistent
unset OSRC_ALLOW_DOWNGRADE
mode="$(_perm_escalate acceptEdits "/tmp/file.txt" 2>"$TMP/err4.txt")"
err="$(cat "$TMP/err4.txt")"
if [ "$mode" = "acceptEdits" ]; then ok "/tmp path keeps acceptEdits" ; else bad "/tmp path got '$mode'"; fi
if [ -z "$err" ]; then ok "/tmp path produces no warning" ; else bad "/tmp path produced warning: $err"; fi

# === Scenario 5: continue does not force accept-edits. ===
# Override devin and auth to capture the actual invocation.
DEVIN_CALLED=0
DEVIN_ARGS=""
devin() { DEVIN_ARGS="$*"; DEVIN_CALLED=1; return 0; }
need_devin() { :; }
logged_in() { :; }
continue_turn "hello again"
if [ "$DEVIN_CALLED" = "1" ]; then ok "continue calls devin" ; else bad "continue did not call devin"; fi
if grep -q -- '--permission-mode' <<<"${DEVIN_ARGS[*]}"; then
  bad "continue still passes --permission-mode"
else
  ok "continue no longer forces --permission-mode"
fi
if grep -q 'accept-edits' <<<"${DEVIN_ARGS[*]}"; then
  bad "continue still passes accept-edits"
else
  ok "continue no longer forces accept-edits"
fi

# === Scenario 6: codex->cc self-heal is gated by --allow-downgrade. ===
unset _OSRC_SPEND_BOUND_LANE _OSRC_SPEND_BOUND_MODEL _OSRC_SPEND_BOUND_SET   # a new command, a new consent
# Mock the codex CLI so delegate_codex sees a tool-type-400 failure.
OSRC_ALLOW_DOWNGRADE=0
unset REST
OR_OFFLOAD_CHAIN="hy3"
codex() { echo "does not support the native namespace tool type"; return 1; }
_or_load_key() { :; }
_codex_code_mode_host() { return 0; }
_tier_banner() { :; }
record_ledger() { :; }
DELEGATE_CC_CALLED=0
delegate_cc() { echo "DELEGATE_CC"; DELEGATE_CC_CALLED=1; return 0; }
# Run delegate_codex in the current shell so DELEGATE_CC_CALLED is visible; capture output to a file.
delegate_codex accept-edits "task" > "$TMP/out6.txt" 2>&1
rc=$?
out="$(cat "$TMP/out6.txt")"
if [ "$DELEGATE_CC_CALLED" = "0" ]; then ok "codex->cc self-heal without ack does NOT call delegate_cc" ; else bad "delegate_cc was called without ack"; fi
if grep -q 'SECURITY DOWNGRADE' <<<"$out"; then ok "self-heal refusal banner says SECURITY DOWNGRADE" ; else bad "self-heal refusal missing SECURITY DOWNGRADE: $out"; fi
if grep -q 'requires --allow-downgrade' <<<"$out"; then ok "self-heal refusal tells user to use --allow-downgrade" ; else bad "self-heal refusal missing --allow-downgrade hint: $out"; fi

# === Scenario 7: codex->cc self-heal with --allow-downgrade does drop sandbox and calls cc. ===
OSRC_ALLOW_DOWNGRADE=0
DELEGATE_CC_CALLED=0
delegate_codex accept-edits --allow-downgrade "task" > "$TMP/out7.txt" 2>&1
rc=$?
out="$(cat "$TMP/out7.txt")"
if [ "$DELEGATE_CC_CALLED" = "1" ]; then ok "self-heal with --allow-downgrade calls delegate_cc" ; else bad "delegate_cc not called with --allow-downgrade"; fi
if grep -q 'SECURITY DOWNGRADE' <<<"$out"; then ok "self-heal escalation banner says SECURITY DOWNGRADE" ; else bad "self-heal escalation missing SECURITY DOWNGRADE: $out"; fi

# === Scenario 8: source no longer auto-escalates in the continue / self-heal blocks. ===
if grep -q 'permission-mode.*accept-edits' "$SRC"; then
  # The only remaining accept-edits permission-mode is inside non-continue lanes.
  # We ensure the continue_turn block itself is clean.
  if { _t3b_pipe="$(grep -A2 'continue_turn()' "$SRC")" && grep -q 'permission-mode.*accept-edits' <<<"$_t3b_pipe"; }; then
    bad "continue_turn still forces accept-edits"
  else
    ok "continue_turn does not force accept-edits"
  fi
else
  ok "no remaining forced accept-edits in source"
fi

if grep -q '\[self-heal\].*cc lane\|self-heal.*cc.*standard tools' "$SRC"; then
  bad "old ungated self-heal message still present"
else
  ok "old self-heal message replaced by SECURITY DOWNGRADE gate"
fi

# === Scenario 9: an implicit limited route refuses noninteractive launch. ===
PROVIDER=devin; PROVIDER_EXPLICIT=0; MODEL=glm-5.2; MODEL_EXPLICIT=0
_route_resolution devin glm-5.2
if _route_requires_confirmation; then ok "implicit limited route requires confirmation"; else bad "implicit limited route skipped confirmation"; fi
if ( _route_confirm ) >"$TMP/out9.txt" 2>&1; then
  bad "noninteractive implicit route was accepted"
else
  out="$(cat "$TMP/out9.txt")"
  case "$out" in *'>>> [route] CONFIRM lane=devin model=glm-5.2'*) ok "confirmation banner names resolved route" ;; *) bad "confirmation banner missing: $out" ;; esac
fi

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
