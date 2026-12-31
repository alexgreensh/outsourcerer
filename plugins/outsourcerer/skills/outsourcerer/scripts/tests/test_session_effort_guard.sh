#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# `session send "/effort ..."` must NEVER reach a Claude Code pane: /effort persists
# effortLevel into ~/.claude/settings.json, re-defaulting effort for EVERY future claude
# session (the 2026-11-13 TR-orchestrator leak — the intent was a per-session change, the
# global default moved instead). The guard refuses the send and names `session effort`,
# the per-session path that relaunches with env-scoped effort and cannot touch settings.
#
# Self-contained: sources the script with OSRC_SOURCED=1 and fakes tmux as a function,
# matching test_session_send_verify.sh. Temp HOME holds a fake ~/.claude/settings.json;
# the REAL user settings file is never read or written by any test or probe here.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-effort-guard.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"                       # fake HOME: claude settings resolve here only
export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME/sessions"
mkdir -p "$HOME/.claude"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

bash -n "$SRC" || { echo "FAIL: bash -n failed"; exit 1; }
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1

SETTINGS="$HOME/.claude/settings.json"
cat > "$SETTINGS" <<'JSON'
{"model":"opus","effortLevel":"medium","modelSettings":{"claude-opus-5-5":{"effortLevel":"medium","autoCompactWindow":500000}},"permissions":{"allow":["Bash(ls)"]},"env":{"OSRC_TEST_MARKER":"keep-me"}}
JSON
SNAP="$(shasum -a 256 "$SETTINGS" 2>/dev/null || cksum "$SETTINGS")"

# Fake tmux: session exists, capture returns a benign non-menu pane, send-keys is logged.
# display-message answers by format: FAKE_PANE_CMD is the pane's foreground command
# (default "codex" = identified non-claude; set to "" for an unidentifiable pane),
# FAKE_PANE_PID feeds the process-tree walk (default a pid that cannot exist).
SEND_LOG="$TMP/send.log"; : > "$SEND_LOG"
CAPTURE_FILE="$TMP/capture"; printf 'working on the thing\n' > "$CAPTURE_FILE"
tmux() {
  local last; for last; do :; done
  case "$1" in
    has-session) return 0 ;;
    capture-pane) cat "$CAPTURE_FILE" 2>/dev/null; return 0 ;;
    send-keys) printf 'SEND: %s\n' "$*" >> "$SEND_LOG"; return 0 ;;
    display-message)
      case "$last" in
        *pane_current_command*) printf '%s\n' "${FAKE_PANE_CMD-codex}"; return 0 ;;
        *pane_current_path*) printf '%s\n' "${FAKE_PANE_CWD-$PWD}"; return 0 ;;
        *pane_pid*) printf '%s\n' "${FAKE_PANE_PID-99999999}"; return 0 ;;
        *) printf '4242\n'; return 0 ;;
      esac ;;
    *) return 0 ;;
  esac
}

# Stubbed claude bin: --help advertises --effort unless $OSRC_TEST_NO_EFFORT_FLAG
# names an existing file (the "older claude" case). NEVER the real claude.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--help" ]; then
  printf 'Usage: claude [options]\n  --model <model>\n  -c, --continue  Continue the most recent conversation\n'
  [ -f "${OSRC_TEST_NO_EFFORT_FLAG:-/nonexistent-osrc-path}" ] || printf '  --effort <level>  Effort level for the current session\n'
fi
exit 0
EOF
chmod +x "$TMP/bin/claude"
PATH="$TMP/bin:$PATH"; export PATH
export OSRC_TEST_NO_EFFORT_FLAG="$TMP/no-effort-flag"

# Registry records: one cc session, one codex session, written directly (start-event tmux
# probes are irrelevant to the guard and would slow the suite).
mkdir -p "$OSRC_HOME/sessions"
printf '%s\n' \
  '{"schema_version":"1","event":"start","session_id":"sess-cc","provider":"cc","model":"fable","effort":"medium","state":"running","receipt":"","endpoint":"tmux:sess-cc","ts":"2026-11-13T00:00:00Z"}' \
  '{"schema_version":"1","event":"start","session_id":"sess-cx","provider":"codex","model":"sol","effort":"medium","state":"running","receipt":"","endpoint":"tmux:sess-cx","ts":"2026-11-13T00:00:00Z"}' \
  > "$OSRC_SESSION_REGISTRY"

# ---- the guard itself, unit level ---------------------------------------------------------

_session_send_effort_guard sess-cc "/effort high"; rc=$?
[ "$rc" -eq 1 ] && ok "guard refuses /effort high on a cc session" || bad "guard allowed /effort on cc (rc=$rc)"

_session_send_effort_guard sess-cc "/effort"; rc=$?
[ "$rc" -eq 1 ] && ok "guard refuses bare /effort on a cc session" || bad "guard allowed bare /effort on cc (rc=$rc)"

_session_send_effort_guard sess-cc "  /effort xhigh  "; rc=$?
[ "$rc" -eq 1 ] && ok "guard trims surrounding space before matching" || bad "guard missed spaced /effort (rc=$rc)"

_session_send_effort_guard sess-cx "/effort high"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows /effort on a non-claude session" || bad "guard refused /effort on codex (rc=$rc)"

_session_send_effort_guard sess-cc "please read /effort docs and tell me"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows /effort inside prose (not a leading command)" || bad "guard refused prose mention (rc=$rc)"

_session_send_effort_guard sess-cc "run the tests now"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows ordinary text" || bad "guard refused ordinary text (rc=$rc)"

_session_send_effort_guard sess-cc "/effortful ideas"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows /effortful (word boundary required)" || bad "guard refused /effortful (rc=$rc)"

_session_send_effort_guard sess-cc "/EFFORT high"; rc=$?
[ "$rc" -eq 1 ] && ok "guard refuses uppercase /EFFORT too" || bad "guard missed /EFFORT (rc=$rc)"

# ---- footer proof: no registry record, no provider flag, but the pane IS claude ------------
# An external/unmanaged claude pane has no start record; the live footer is the only proof.
printf 'Opus 5 | high | /repo | ContextQ: 42%% used\n' > "$CAPTURE_FILE"
_session_send_effort_guard sess-ext "/effort max"; rc=$?
[ "$rc" -eq 1 ] && ok "guard refuses on claude footer proof with no registry record" \
  || bad "guard missed unmanaged claude pane (rc=$rc)"

printf 'working on the thing\n' > "$CAPTURE_FILE"
_session_send_effort_guard sess-ext "/effort max"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows /effort when the pane is provably not claude" || bad "guard refused non-claude pane (rc=$rc)"

# ---- through the real `session send` dispatch (subshell: die exits) ------------------------
out="$(SESSION_NAME=sess-cc session send "/effort high" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'session effort' <<<"$out" \
  && ok "session send refuses /effort on cc and names the safe path" \
  || bad "session send did not refuse (rc=$rc): [$out]"
! grep -q '/effort' "$SEND_LOG" \
  && ok "no /effort keystrokes reached the pane" \
  || bad "send-keys log shows /effort was typed: $(cat "$SEND_LOG")"

out="$(SESSION_NAME=sess-cx session send "/effort high" 2>&1)"; rc=$?
# A codex send gets PAST the guard into _managed_session_send, which then fails endpoint
# proof in this fixture — what matters is the refusal reason is NOT the effort guard.
grep -q 'effortLevel into' <<<"$out" \
  && bad "codex send was refused by the effort guard: [$out]" \
  || ok "codex send is not stopped by the effort guard (fails later on endpoint proof, as expected)"

# ---- the settings file is never touched -----------------------------------------------------
NOW="$(shasum -a 256 "$SETTINGS" 2>/dev/null || cksum "$SETTINGS")"
[ "$NOW" = "$SNAP" ] \
  && ok "settings.json byte-identical after every guard path" \
  || bad "settings.json changed!"

# Absent settings.json: the guard must still refuse (it never needed the file) and must not create one.
rm -f "$SETTINGS"
_session_send_effort_guard sess-cc "/effort low"; rc=$?
[ "$rc" -eq 1 ] && [ ! -e "$SETTINGS" ] \
  && ok "guard refuses with settings.json absent and creates nothing" \
  || bad "guard behaved wrongly with settings.json absent (rc=$rc)"

# ---- pane identity: stock claude screen, no registry record -------------------------------
# A stock Claude Code screen has NO ContextQ footer; pane_current_command is the proof.
FAKE_PANE_CMD=claude
printf 'working on the thing\n' > "$CAPTURE_FILE"
_session_send_effort_guard sess-stock "/effort high"; rc=$?
[ "$rc" -eq 1 ] && ok "guard refuses /effort when pane_current_command is claude (stock screen, no record)" \
  || bad "guard missed stock claude pane (rc=$rc)"

# Unidentifiable pane (no command, dead pid, no footer, no record): fail closed.
# rc 2 = the UNCERTAIN refusal class, the only kind --allow-effort can lift.
FAKE_PANE_CMD=
_session_send_effort_guard sess-mystery "/effort high"; rc=$?
[ "$rc" -eq 2 ] && ok "guard fails closed when the pane cannot be identified" \
  || bad "guard allowed /effort on an unidentified pane (rc=$rc)"

# Identified non-claude with no record at all: allowed.
FAKE_PANE_CMD=codex
_session_send_effort_guard sess-mystery "/effort high"; rc=$?
[ "$rc" -eq 0 ] && ok "guard allows /effort on an identified non-claude pane" \
  || bad "guard refused identified codex pane (rc=$rc)"

# Wrapper foreground (bash) with claude underneath in the process tree: refused.
FAKE_PANE_CMD=bash; FAKE_PANE_PID=9999
ps() { local last; for last; do :; done; case "$last" in 9999) printf '%s\n' -- '-zsh';; 9998) printf '%s\n' 'claude --model fable';; *) printf '%s\n' 'sleep 30';; esac; }
pgrep() { local last; for last; do :; done; [ "$last" = 9999 ] && printf '9998\n'; return 0; }
_session_send_effort_guard sess-wrap "/effort high"; rc=$?
unset -f ps pgrep
FAKE_PANE_PID=99999999; FAKE_PANE_CMD=codex
[ "$rc" -eq 1 ] && ok "guard refuses when the pane's process tree runs claude" \
  || bad "guard missed claude in the pane process tree (rc=$rc)"

# Remote shells and privilege/remote wrappers are refused: a claude on the far
# side (or inside the container/attached session) is invisible to every local
# check and /effort would change THAT side's settings. rc 2 = uncertain.
for rc_cmd in ssh autossh mosh mosh-client et sshpass telnet docker kubectl tmux screen sudo; do
  FAKE_PANE_CMD="$rc_cmd"
  _session_send_effort_guard sess-remote "/effort high"; rc=$?
  [ "$rc" -eq 2 ] || bad "guard did not refuse /effort into a $rc_cmd pane (rc=$rc)"
done
FAKE_PANE_CMD=ssh
_session_send_effort_guard sess-remote "/effort high" 1; rc=$?
[ "$rc" -eq 0 ] && ok "allow flag overrides even an ssh pane (per-invocation)" \
  || bad "allow flag did not override ssh refusal (rc=$rc)"
FAKE_PANE_PID=99999999; FAKE_PANE_CMD=codex

# The flag lifts ONLY the uncertain refusals. Every proven-claude path refuses
# even with --allow-effort: a flag that overrides known claude is the 16:50
# incident with one extra word.
FAKE_PANE_CMD=
_session_send_effort_guard sess-mystery "/effort high" 1; rc=$?
[ "$rc" -eq 0 ] && ok "allow flag overrides an unidentifiable pane" \
  || bad "allow flag did not lift the uncertain refusal (rc=$rc)"
_session_send_effort_guard sess-cc "/effort high" 1; rc=$?
[ "$rc" -eq 1 ] && ok "allow flag does NOT override a registered cc pane" \
  || bad "flag overrode a proven cc pane (rc=$rc)"
FAKE_PANE_CMD=claude
_session_send_effort_guard sess-stock "/effort high" 1; rc=$?
[ "$rc" -eq 1 ] && ok "allow flag does NOT override a foreground-claude pane" \
  || bad "flag overrode a foreground-claude pane (rc=$rc)"
FAKE_PANE_CMD=codex
printf 'Opus 5 | high | /repo | ContextQ: 42%% used\n' > "$CAPTURE_FILE"
_session_send_effort_guard sess-ext "/effort high" 1; rc=$?
[ "$rc" -eq 1 ] && ok "allow flag does NOT override footer proof" \
  || bad "flag overrode footer proof (rc=$rc)"
printf 'working on the thing\n' > "$CAPTURE_FILE"

# The retired env switch stays dead.
( OSRC_SEND_ALLOW_EFFORT=1; _session_send_effort_guard sess-cc "/effort high" ); rc=$?
[ "$rc" -eq 1 ] && ok "the retired env switch no longer disarms the guard" \
  || bad "OSRC_SEND_ALLOW_EFFORT still overrides (rc=$rc)"

# Dispatch level: a proven cc pane refuses WITH the flag and the message never
# advertises it; an uncertain pane lets the flagged send through.
out="$(SESSION_NAME=sess-cc session send --allow-effort "/effort high" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'effortLevel into' <<<"$out" \
  && ok "session send --allow-effort still refused on a proven cc pane" \
  || bad "flag got past a proven cc pane at dispatch (rc=$rc): [$out]"
grep -q -- '--allow-effort' <<<"$out" \
  && bad "proven refusal advertised the override flag: [$out]" \
  || ok "proven refusal does not mention --allow-effort"

FAKE_PANE_CMD=ssh
out="$(SESSION_NAME=sess-remote session send "/effort high" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q -- '--allow-effort' <<<"$out" \
  && ok "uncertain refusal names the --allow-effort override" \
  || bad "uncertain refusal lacked the override hint (rc=$rc): [$out]"
out="$(SESSION_NAME=sess-remote session send --allow-effort "/effort high" 2>&1)"
grep -q 'effortLevel into' <<<"$out" \
  && bad "--allow-effort did not get past the guard at dispatch: [$out]" \
  || ok "session send --allow-effort gets past an uncertain refusal"
FAKE_PANE_CMD=codex

# session reply parses the same flag and forwards it to _external_reply.
_external_reply() { printf 'REPLYARGS:%s\n' "$*"; return 0; }
out="$(session reply --allow-effort ext-1 hello world 2>&1)"
grep -q 'REPLYARGS:ext-1 hello world 1' <<<"$out" \
  && ok "session reply --allow-effort forwards the flag" \
  || bad "reply flag not forwarded: [$out]"
unset -f _external_reply

# The parse helper itself: leading flags consumed, positionals preserved
# (including args with spaces and a flag-looking first text word).
_session_parse_allow_effort --allow-effort --allow-effort "hello world" tail; rc=$?
[ "$_AE_FLAG" = "1" ] && [ "${#_AE_ARGS[@]}" -eq 2 ] && [ "${_AE_ARGS[0]}" = "hello world" ] && [ "${_AE_ARGS[1]}" = "tail" ] \
  && ok "parse helper consumes repeated flags and preserves arg boundaries" \
  || bad "parse helper mangled args (flag=$_AE_FLAG n=${#_AE_ARGS[@]})"
_session_parse_allow_effort plain text; rc=$?
[ "$_AE_FLAG" = "0" ] && [ "${#_AE_ARGS[@]}" -eq 2 ] \
  && ok "parse helper leaves non-flag args alone" \
  || bad "parse helper ate non-flag args"
_session_parse_allow_effort --allow-effort; rc=$?
[ "$_AE_FLAG" = "1" ] && [ "${#_AE_ARGS[@]}" -eq 0 ] \
  && ok "parse helper handles flag-only input (empty rest)" \
  || bad "parse helper broke on flag-only input"

# ---- the per-session path: env cap + session-scoped --effort + --continue ---------------
Relaunch_out="$(_session_relaunch_cc fable high 2>/dev/null)"
grep -q 'MAX_THINKING_TOKENS=24000' <<<"$Relaunch_out" \
  && grep -q -- '--effort high' <<<"$Relaunch_out" \
  && grep -q -- '--continue' <<<"$Relaunch_out" \
  && ok "cc relaunch carries env cap + --effort high + --continue" \
  || bad "cc relaunch missing session-scoped effort/continue: [$Relaunch_out]"

grep -qF -- "--strict-mcp-config --mcp-config $(printf %q '{"mcpServers":{}}')" <<<"$Relaunch_out" \
  && ok "cc relaunch stays lean (no user MCP servers) like session start" || bad "cc relaunch lost lean mode: [$Relaunch_out]"
# Run it: env reads its options only before the first assignment.
relaunch_ran="$( claude() { :; }; d="$(mktemp -d)"; printf '#!/bin/sh\necho "ran ${MAX_THINKING_TOKENS} ${CLAUDECODE:-unset}"\n' > "$d/claude"; chmod +x "$d/claude"
  CLAUDECODE=1 PATH="$d:$PATH" bash -c "$Relaunch_out" 2>&1; rm -rf "$d" )"
[ "$relaunch_ran" = "ran 24000 unset" ] && ok "the cc relaunch command starts claude" || bad "cc relaunch does not start claude: [$relaunch_ran]"
Relaunch_full="$(OSRC_SESSION_MCP=full _session_relaunch_cc fable high 2>/dev/null)"
case "$Relaunch_full" in *strict-mcp-config*) bad "OSRC_SESSION_MCP=full relaunch still lean" ;; *) ok "OSRC_SESSION_MCP=full relaunch keeps the full set" ;; esac

Relaunch_min="$(_session_relaunch_cc fable minimal 2>/dev/null)"
grep -q -- '--effort low' <<<"$Relaunch_min" \
  && grep -q 'MAX_THINKING_TOKENS=0' <<<"$Relaunch_min" \
  && ok "minimal/none map to --effort low with the zero env cap" \
  || bad "minimal mapping wrong: [$Relaunch_min]"

Relaunch_none="$(_session_relaunch_cc fable '' 2>/dev/null)"
case "$Relaunch_none" in
  *MAX_THINKING*|*--effort*|'') bad "no recorded effort: [$Relaunch_none]" ;;
  *" claude --model fable --continue"*) ok "no recorded effort relaunches without one" ;;
  *) bad "no recorded effort: [$Relaunch_none]" ;;
esac
Relaunch_odd="$(_session_relaunch_cc fable sideways 2>&1)" && bad "an unknown effort was accepted"
case "$Relaunch_odd" in
  *"unknown effort 'sideways'"*) ok "an unknown effort is refused by name" ;;
  *) bad "unknown effort: [$Relaunch_odd]" ;;
esac
Relaunch_cx="$(_codex_code_mode_host_flag() { echo x; }; _session_relaunch_cx test-model-1 '' 2>/dev/null)"
case "$Relaunch_cx" in
  *model_reasoning_effort*|'') bad "codex no effort: [$Relaunch_cx]" ;;
  *) ok "codex relaunches without an empty effort setting" ;;
esac

Cmd_out="$(_session_relaunch_command cc fable high 2>/dev/null)"
grep -q -- '--effort high' <<<"$Cmd_out" \
  && grep -q -- '--continue' <<<"$Cmd_out" \
  && ok "session effort dispatch builds --effort + --continue for cc" \
  || bad "relaunch command lost the flags: [$Cmd_out]"

# ---- --resume pins THIS pane's conversation; --continue is only the fallback -----------
SID="3f8a2c1e-9b4d-4e5f-a6b7-c8d9e0f1a2b3"
Relaunch_res="$(_session_relaunch_cc fable high "$SID" 2>/dev/null)"
grep -q -- "--resume $SID" <<<"$Relaunch_res" \
  && ! grep -q -- '--continue' <<<"$Relaunch_res" \
  && ok "relaunch with a known session id uses --resume <id>, not --continue" \
  || bad "resume-id relaunch wrong: [$Relaunch_res]"

Cmd_res="$(_session_relaunch_command cc fable high "$SID" 2>/dev/null)"
grep -q -- "--resume $SID" <<<"$Cmd_res" \
  && ok "dispatch relaunch command carries --resume <id>" \
  || bad "relaunch command lost --resume: [$Cmd_res]"

# An invalid id falls back to --continue rather than emitting a bad flag. The
# check is UUID-strict: a planted id like --dangerously-skip-permissions must
# never reach the claude command line as a flag.
Relaunch_badid="$(_session_relaunch_cc fable high 'bad id!!' 2>/dev/null)"
grep -q -- '--continue' <<<"$Relaunch_badid" \
  && ! grep -q -- '--resume' <<<"$Relaunch_badid" \
  && ok "invalid resume id falls back to --continue" \
  || bad "invalid id not handled: [$Relaunch_badid]"
Relaunch_flagid="$(_session_relaunch_cc fable high '--dangerously-skip-permissions' 2>/dev/null)"
grep -q -- '--continue' <<<"$Relaunch_flagid" \
  && ! grep -q -- '--resume' <<<"$Relaunch_flagid" \
  && ok "a leading-dash id falls back to --continue, never a claude flag" \
  || bad "flag-shaped id reached --resume: [$Relaunch_flagid]"
Relaunch_nonuuid="$(_session_relaunch_cc fable high 'reg-sid-1' 2>/dev/null)"
grep -q -- '--continue' <<<"$Relaunch_nonuuid" \
  && ! grep -q -- '--resume' <<<"$Relaunch_nonuuid" \
  && ok "a non-UUID id falls back to --continue" \
  || bad "non-UUID id reached --resume: [$Relaunch_nonuuid]"

# The fallback is never silent: a rejected id says so on stderr (if Claude Code
# ever changes its id shape, this line is the only sign every relaunch went
# back to --continue).
warn_out="$(_session_relaunch_cc fable high 'reg-sid-1' 2>&1 >/dev/null)"
grep -q 'not a UUID' <<<"$warn_out" \
  && ok "non-UUID resume fallback prints a stderr line" \
  || bad "UUID fallback was silent: [$warn_out]"
no_warn="$(_session_relaunch_cc fable high 2>&1 >/dev/null)"
[ -z "$no_warn" ] && ok "empty resume id stays silent (normal --continue)" \
  || bad "empty resume id warned unnecessarily: [$no_warn]"

# _session_cc_resume_id: registry cc_session_id fallback, live sessions-dir proof.
REG_SID="aaaaaaaa-1111-4222-8333-444455556666"
LIVE_SID="bbbbbbbb-2222-4333-8444-555566667777"
printf '%s\n' "{\"schema_version\":\"1\",\"event\":\"start\",\"session_id\":\"sess-resume\",\"provider\":\"cc\",\"model\":\"fable\",\"effort\":\"high\",\"state\":\"running\",\"receipt\":\"\",\"endpoint\":\"tmux:sess-resume\",\"cc_session_id\":\"$REG_SID\",\"cc_pid\":4242,\"cwd\":\"/tmp/x\",\"ts\":\"2026-11-13T00:00:00Z\"}" >> "$OSRC_SESSION_REGISTRY"
printf '%s\n' "{\"schema_version\":\"1\",\"event\":\"start\",\"session_id\":\"sess-badid\",\"provider\":\"cc\",\"model\":\"fable\",\"effort\":\"high\",\"state\":\"running\",\"receipt\":\"\",\"endpoint\":\"tmux:sess-badid\",\"cc_session_id\":\"old-shape-id\",\"cc_pid\":4242,\"cwd\":\"/tmp/x\",\"ts\":\"2026-11-13T00:00:00Z\"}" >> "$OSRC_SESSION_REGISTRY"
mkdir -p "$HOME/.claude/sessions"   # deliberately empty: live lookup finds nothing
FAKE_PANE_PID=4242
got="$(_session_cc_resume_id sess-resume 2>/dev/null)"
[ "$got" = "$REG_SID" ] && ok "resume id falls back to the registry cc_session_id" \
  || bad "registry fallback gave [$got]"

# A registry cc_session_id that is not a UUID is rejected WITH a stderr line.
bad_warn="$(_session_cc_resume_id sess-badid 2>&1 >/dev/null)"
got="$(_session_cc_resume_id sess-badid 2>/dev/null)"
[ -z "$got" ] && grep -q 'not a UUID' <<<"$bad_warn" \
  && ok "non-UUID registry id rejected with a stderr line" \
  || bad "registry id handling wrong (got=[$got] warn=[$bad_warn])"

# Live proof beats the registry: a ~/.claude/sessions file for a pid inside the
# pane resolves the CURRENT sessionId (registry can be one respawn stale).
printf '{"pid":9998,"cwd":"%s","startedAt":%s,"sessionId":"%s","procStart":"x"}\n' \
  "$(pwd -P)" "$(( $(date +%s) * 1000 ))" "$LIVE_SID" > "$HOME/.claude/sessions/9998.json"
FAKE_PANE_PID=9999
ps() { case "$*" in *ppid*9998*) printf ' 9999\n';; *) printf '\n';; esac; }
got="$(_session_cc_resume_id sess-resume 2>/dev/null)"
unset -f ps
FAKE_PANE_PID=99999999
[ "$got" = "$LIVE_SID" ] && ok "live ~/.claude/sessions proof beats the registry id" \
  || bad "live lookup gave [$got]"

# _fleet_cc_session_for_pane: the session CLOSEST to the pane pid wins; a nested
# `claude -p` helper (more hops, newer startedAt) must not steal the resume.
SDIR="$HOME/.claude/sessions"; CWD_P="$(pwd -P)"; NOW_MS=$(( $(date +%s) * 1000 ))
OWN_SID="11111111-aaaa-4bbb-8ccc-ddddeeeeffff"; NEST_SID="22222222-bbbb-4ccc-8ddd-eeeeffff0000"
rm -f "$SDIR"/*.json
printf '{"pid":6001,"cwd":"%s","startedAt":%s,"sessionId":"%s","procStart":"x"}\n' "$CWD_P" "$((NOW_MS - 60000))" "$OWN_SID" > "$SDIR/6001.json"
printf '{"pid":6002,"cwd":"%s","startedAt":%s,"sessionId":"%s","procStart":"x"}\n' "$CWD_P" "$((NOW_MS - 5000))" "$NEST_SID" > "$SDIR/6002.json"
ps() { case "${4:-}" in 6001) printf ' 7000\n' ;; 6002) printf ' 6003\n' ;; 6003) printf ' 7000\n' ;; *) printf '\n' ;; esac; }
got="$(_fleet_cc_session_for_pane 7000 "$CWD_P" 2>/dev/null)"
unset -f ps
[ "$got" = "$OWN_SID"$'\t'"6001" ] && ok "closest-to-pane session wins over a newer nested claude" \
  || bad "fleet pick chose wrong session: [$got]"

# An invalid (non-UUID) sessionId is skipped inside the loop, not allowed to win
# and fall through: plant the NEWEST file with a flag-shaped id.
printf '{"pid":6004,"cwd":"%s","startedAt":%s,"sessionId":"--dangerously-skip-permissions","procStart":"x"}\n' "$CWD_P" "$((NOW_MS - 1000))" > "$SDIR/6004.json"
ps() { case "${4:-}" in 6001) printf ' 7000\n' ;; 6002) printf ' 6003\n' ;; 6003) printf ' 7000\n' ;; 6004) printf ' 7000\n' ;; *) printf '\n' ;; esac; }
got="$(_fleet_cc_session_for_pane 7000 "$CWD_P" 2>/dev/null)"
unset -f ps
[ "$got" = "$OWN_SID"$'\t'"6001" ] && ok "invalid sessionId file is skipped, valid older one still wins" \
  || bad "invalid id poisoned the fleet pick: [$got]"
rm -f "$SDIR"/*.json

# Wiring: _session_control_relaunch resolves the id and hands it to the vector.
CAPTURE_ARGS="$TMP/relaunch-args"; : > "$CAPTURE_ARGS"
_session_relaunch_command() { printf '%s\n' "$*" > "$CAPTURE_ARGS"; printf 'stub-launch'; }
( OSRC_CLOUD_ACK=1 OSRC_CONTROL_VERIFY_POLLS=1 _session_control_relaunch sess-resume cc fable high ) >/dev/null 2>&1 || true
unset -f _session_relaunch_command
# pane_pid is the dead default -> live lookup misses -> registry id is what ships.
grep -q "$REG_SID" "$CAPTURE_ARGS" \
  && ok "control relaunch hands the pane's cc sessionId to the relaunch vector" \
  || bad "relaunch vector did not get the session id: [$(cat "$CAPTURE_ARGS")]"

# Older claude without --effort in --help: env cap still applies, flag omitted.
touch "$OSRC_TEST_NO_EFFORT_FLAG"
Relaunch_old="$(_session_relaunch_cc fable high 2>/dev/null)"
grep -q 'MAX_THINKING_TOKENS=24000' <<<"$Relaunch_old" \
  && ! grep -q -- '--effort' <<<"$Relaunch_old" \
  && ok "claude without --effort keeps the env cap and omits the flag" \
  || bad "unsupported-claude relaunch wrong: [$Relaunch_old]"
rm -f "$OSRC_TEST_NO_EFFORT_FLAG"

# Session START path: same session-scoped flag when EFFORT is set.
MODEL=fable; MODEL_EXPLICIT=0; EFFORT=high; SESSION_LAUNCH=()
_session_launch_cc 2>/dev/null
joined="$(printf '%s ' "${SESSION_LAUNCH[@]}")"
grep -q -- '--effort high' <<<"$joined" \
  && ok "session start launch includes --effort high" \
  || bad "start launch missing --effort: [$joined]"

touch "$OSRC_TEST_NO_EFFORT_FLAG"; EFFORT=high; SESSION_LAUNCH=()
_session_launch_cc 2>/dev/null
joined="$(printf '%s ' "${SESSION_LAUNCH[@]}")"
! grep -q -- '--effort' <<<"$joined" \
  && grep -q 'MAX_THINKING_TOKENS=24000' <<<"$joined" \
  && ok "start on old claude keeps env cap, omits --effort" \
  || bad "start launch on old claude wrong: [$joined]"
rm -f "$OSRC_TEST_NO_EFFORT_FLAG"
EFFORT=minimal; SESSION_LAUNCH=()
_session_launch_cc 2>/dev/null
joined="$(printf '%s ' "${SESSION_LAUNCH[@]}")"
grep -q -- '--effort low' <<<"$joined" \
  && ok "start maps minimal -> --effort low" \
  || bad "start minimal mapping wrong: [$joined]"
unset EFFORT MODEL MODEL_EXPLICIT SESSION_LAUNCH

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
