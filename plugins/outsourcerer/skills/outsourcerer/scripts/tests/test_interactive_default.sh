#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_fake_clis.sh" || { echo "FAIL: fake CLI library" >&2; exit 1; }
osrc_fake_clis || { echo "FAIL: fake CLIs" >&2; exit 1; }
export HOME="$OSRC_TEST_ROOT/h"   # the sandbox home, never the real one
# test_interactive_default.sh: which tools a headless Claude run is granted. A coding run gets the full
# set, so it never waits on a permission prompt nobody can answer; `run` stays read-only. The real
# engine runs against a fake claude, and the checks read the arguments claude was started with.
set -uo pipefail

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

READ="Read Grep Glob"; CODE="Read Edit Write Bash Grep Glob"
export OSRC_CLAUDEX_TOKEN=fake
# launch <name> <args...>: one engine run; leaves claude's arguments in $OSRC_TEST_ROOT/<name>.args.
launch() {
  local name="$1"; shift
  : > "$FAKE_CALLS"
  out="$(engine "$@")"; rc=$?
  calls claude > "$OSRC_TEST_ROOT/$name.args"
}
# grants <label> <name> <tools> <permission mode>: that launch granted exactly these tools, and the
# list ends at --permission-mode, so the prompt (the last argument) is not read as one more tool.
grants() {
  local label="$1" f="$OSRC_TEST_ROOT/$2.args" got mode last
  got="$(granted_tools < "$f")"; mode="$(arg_after --permission-mode < "$f")"; last="$(tail -1 "$f")"
  if [ "$got" = "$3" ] && [ "$mode" = "$4" ] && [ "$rc" -eq 0 ] && grep -q 'say hi' <<<"$last"; then ok "$label: $3, mode $4"
  else bad "$label: tools '$got' (want '$3'), mode '$mode' (want '$4'), rc=$rc, last argument '$(cut -c1-60 <<<"$last")': $(tail -1 <<<"$out" | cut -c1-200)"; fi
}

lane_checks() {
  local lane="$1" pre
  export FAKE_CALLS="$OSRC_TEST_ROOT/$lane.calls" OSRC_HOME="$OSRC_TEST_ROOT/$lane.home"; mkdir -p "$OSRC_HOME"
  case "$lane" in
    native)     set -- -m haiku ;;
    openrouter) set -- -m glm ;;
    claudex)    set -- -m sol ;;
  esac
  case "$lane" in native) pre="" ;; openrouter) pre="--spend-ok --provider cc" ;; claudex) pre="--spend-ok --provider claudex" ;; esac
  launch "$lane-run" $pre run "$@" "say hi";   grants "$lane run" "$lane-run" "$READ" default
  launch "$lane-edit" $pre edit "$@" "say hi"; grants "$lane edit" "$lane-edit" "$CODE" acceptEdits
  launch "$lane-yolo" $pre yolo "$@" "say hi"; grants "$lane yolo" "$lane-yolo" "$CODE" bypassPermissions
  export OSRC_ALLOWED_TOOLS="Read LS"
  launch "$lane-own" $pre edit "$@" "say hi"; grants "$lane edit with OSRC_ALLOWED_TOOLS" "$lane-own" "Read LS" acceptEdits
  unset OSRC_ALLOWED_TOOLS
  # Background jobs use a second launch line, with streamed output.
  export OSRC_STREAM=1
  launch "$lane-stream" $pre run "$@" "say hi"; grants "$lane run, streamed" "$lane-stream" "$READ" default
  grep -qx 'stream-json' "$OSRC_TEST_ROOT/$lane-stream.args" && ok "$lane: the streamed launch line was the one tested" || bad "$lane: OSRC_STREAM=1 did not stream"
  unset OSRC_STREAM
}
# The lanes share nothing, so they run side by side; their results are counted here.
for lane in native openrouter claudex; do ( lane_checks "$lane" ) > "$OSRC_TEST_ROOT/$lane.out" 2>&1 & done
wait
for lane in native openrouter claudex; do
  cat "$OSRC_TEST_ROOT/$lane.out"
  n="$(grep -c '^PASS: ' "$OSRC_TEST_ROOT/$lane.out")"; pass=$((pass+n))
  n="$(grep -c '^FAIL: ' "$OSRC_TEST_ROOT/$lane.out")"; fail=$((fail+n))
  [ "$(grep -cE '^(PASS|FAIL): ' "$OSRC_TEST_ROOT/$lane.out")" -eq 6 ] || bad "$lane: not all 6 checks ran"
done

# A read-only run may also use Bash in one case: inside the user's own Claude Code, on autopilot.
engine mode auto >/dev/null
CLAUDECODE=1 launch trusted run -m haiku "say hi"; grants "run inside Claude Code on autopilot" trusted "$READ Bash" default
launch outside run -m haiku "say hi"; grants "run on autopilot outside Claude Code" outside "$READ" default
engine mode manual >/dev/null
CLAUDECODE=1 launch askfirst run -m haiku "say hi"; grants "run inside Claude Code on ask-first" askfirst "$READ" default

# --- interactive session adapters are capability-gated before either transport creates state ---
SRC="$ENGINE"
n_session_adapter_calls=$(grep -cE '^[[:space:]]+_session_launch_adapter "\$PROVIDER"' "$SRC")
[ "$n_session_adapter_calls" -ge 2 ] \
  && ok "Unix and Windows session transports share the capability adapter" \
  || bad "capability adapter is not shared by both transports (found $n_session_adapter_calls calls)"
printf '#!/bin/sh\nprintf "interactive mode default\\nexec non-interactive\\n--auto low medium high\\n"\n' > "$OSRC_TEST_ROOT/bin/droid"
droid_launch() { ( set --; . "$SRC" >/dev/null 2>&1; MODEL_EXPLICIT=0 MODEL="" EFFORT=""; _session_launch_adapter droid >/dev/null 2>&1 && printf '%s ' "${SESSION_LAUNCH[@]}" ); }
[ "$(droid_launch)" = "droid --auto medium " ] \
  && ok "Droid interactive sessions use the advertised bounded-autonomy launch" \
  || bad "Droid interactive launch is '$(droid_launch)', not droid --auto medium"
printf '#!/bin/sh\necho "exec only"\n' > "$OSRC_TEST_ROOT/bin/droid"
[ -z "$(droid_launch)" ] && ok "a droid without an interactive mode is refused" || bad "a droid without an interactive mode was launched"

# --- regression: `session start -m <native-alias>` must start that model's NATIVE lane, not devin ---
# _session_infer_provider remaps PROVIDER when --provider was not explicit and the alias names a native
# lane (terra/sol/luna -> codex, opus/fable/sonnet -> cc, gemini-* -> gm); dual-lane open-weight ids stay
# on the provider default; an explicit --provider always wins.
_infer_probe() { # <model> <prov-explicit> <model-explicit> <start-prov> -> resulting PROVIDER
  local m="$1" pe="$2" me="$3" sp="$4"   # capture BEFORE `set --` wipes the positionals
  ( export OSRC_HOME="$(mktemp -d)"; set --; . "$SRC" >/dev/null 2>&1
    PROVIDER="$sp"; PROVIDER_EXPLICIT="$pe"; MODEL_EXPLICIT="$me"; MODEL="$m"
    _session_infer_provider >/dev/null 2>&1; printf '%s' "$PROVIDER" )
}
[ "$(_infer_probe terra 0 1 devin)" = codex ] && ok "session start -m terra -> codex (bug 2 fixed)" || bad "terra still misroutes off codex"
[ "$(_infer_probe opus 0 1 devin)"  = cc ]    && ok "session start -m opus -> cc (claude native)" || bad "opus does not route to cc"
[ "$(_infer_probe glm 0 1 devin)"   = devin ] && ok "session start -m glm stays devin (dual-lane default)" || bad "glm wrongly remapped off devin"
[ "$(_infer_probe terra 1 1 devin)" = devin ] && ok "explicit --provider always wins over the alias" || bad "explicit --provider was overridden"
[ "$(_infer_probe terra 0 0 devin)" = devin ] && ok "no -m -> no remap (provider default preserved)" || bad "remap fired without an explicit model"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
