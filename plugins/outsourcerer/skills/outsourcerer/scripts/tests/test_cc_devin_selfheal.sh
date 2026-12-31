#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_fake_clis.sh" || { echo "FAIL: fake CLI library" >&2; exit 1; }
osrc_fake_clis || { echo "FAIL: fake CLIs" >&2; exit 1; }
export HOME="$OSRC_TEST_ROOT/h"   # the sandbox home, never the real one
# test_cc_devin_selfheal.sh: when OpenRouter cannot serve a model that Devin also runs (glm today), the
# job moves to Devin instead of dying. The real engine runs against a fake claude that answers the way
# `claude -p` does when OpenRouter is out of credit (the error is on stdout, not stderr) and a fake
# devin, and the checks read what each was started with. Companions: test_no_silent_escalation.sh
# (codex to cc) and test_lane_fallback.sh (default-provider reroute).
set -uo pipefail

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# The words of a real OpenRouter refusal on a key with no credit.
real_402='API Error: 402 This request requires more credits, or fewer max_tokens. You requested up to 32000 tokens, but can only afford 9090. To increase, visit https://openrouter.ai/settings/credits and upgrade to a paid account'
( set --; . "$ENGINE" >/dev/null 2>&1; _is_transport_failure "$real_402" 1 ) \
  && ok "_is_transport_failure classifies the real OpenRouter 402 string" || bad "real 402 string not classified as transport failure"

go() {   # <args...>: one OpenRouter run with consent; leaves out, rc and the devin arguments in $dv
  : > "$FAKE_CALLS"
  out="$(engine --spend-ok --provider cc "$@")"; rc=$?
  calls devin > "$OSRC_TEST_ROOT/dv"; dv="$OSRC_TEST_ROOT/dv"
}
show() { echo "rc=$rc devin='$(tr '\n' ' ' < "$dv" | cut -c1-120)' $(tail -2 <<<"$out" | tr '\n' ' ' | cut -c1-240)"; }
healed() {   # <permission mode>: devin was started once, on its own id for glm, with the task
  case "$(arg_after --model < "$dv")" in glm-5-*) ;; *) return 1 ;; esac
  [ "$(arg_after --permission-mode < "$dv")" = "$1" ] && grep -q 'say hi' "$dv" && [ -z "$(calls devin 2)" ] && [ "$rc" -eq 0 ]
}
devin_catalog glm-5-2 Free
reply devin 'echo "answer from devin"'

# --- out of credit, reported on stdout ---
reply claude "echo '$real_402'; exit 7"
go run -m glm --effort low "say hi"
healed auto && grep -q 'answer from devin' <<<"$out" && ok "a 402 on stdout moves a read-only run to Devin, still read-only" || bad "no heal on a stdout 402: $(show)"
grep -q 'Reasoning effort: low' "$dv" && ok "the original flags move along (--effort)" || bad "--effort was lost: $(show)"
grep -q '\[self-heal\] OpenRouter exhausted' <<<"$out" && ok "the move is announced" || bad "silent lane change: $(show)"
go edit --model glm "say hi"
healed accept-edits && ok "an edit run moves to Devin with edit rights, also with the long --model flag" || bad "edit heal: $(show)"

# --- out of credit, reported on stderr ---
reply claude "echo '$real_402' >&2; exit 7"
go run -m glm "say hi"
healed auto && ok "a 402 on stderr moves the run too" || bad "no heal on a stderr 402: $(show)"

# --- opt-out, and the exit code of claude (not of the pipe behind it) ---
reply claude "echo '$real_402'; exit 7"
export OSRC_NO_CROSS_LANE=1; go run -m glm "say hi"; unset OSRC_NO_CROSS_LANE
[ ! -s "$dv" ] && [ "$rc" -eq 7 ] && ok "OSRC_NO_CROSS_LANE=1 stays on OpenRouter and returns claude's exit code" || bad "opt-out: $(show)"

# --- a paid Devin model needs its own consent: the OpenRouter one does not cover it ---
# A fresh state folder: the engine keeps the live catalog for a few minutes.
devin_catalog glm-5-2 "High cost"; free_home="$OSRC_HOME"; export OSRC_HOME="$OSRC_TEST_ROOT/paid"; mkdir -p "$OSRC_HOME"
go run -m glm "say hi"
[ ! -s "$dv" ] && [ "$rc" -ne 0 ] && grep -q 'spend gate' <<<"$out" && ok "a paid Devin model is refused, not billed" || bad "paid heal: $(show)"
devin_catalog glm-5-2 Free; OSRC_HOME="$free_home"

# --- cases that must not move ---
go run -m minimax/minimax-m9 "say hi"
[ ! -s "$dv" ] && [ "$rc" -eq 7 ] && ok "a model Devin does not run stays failed" || bad "model without a Devin twin: $(show)"
reply claude 'echo "2 tests failed"; exit 1'; go edit -m glm "say hi"
[ ! -s "$dv" ] && [ "$rc" -eq 1 ] && [ -z "$(calls claude 2)" ] && ok "a failed task is not retried anywhere" || bad "task failure: $(show)"
reply claude 'echo "answer from claude"'; go run -m glm "say hi"
[ ! -s "$dv" ] && [ "$rc" -eq 0 ] && ok "a working OpenRouter run stays there" || bad "success: $(show)"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
