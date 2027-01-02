#!/usr/bin/env bash
# test_cloudrun.sh — L10 cloud-first delegation: osrc_where routing + `cloud start` lifecycle.
# OFFLINE ONLY: vehicle CLIs (claude/devin/codex/gh) are PATH stubs that log argv and print a
# fake session URL; git runs against a LOCAL bare repo standing in for the remote (no network).
# Every OSRC_* state dir is a scratch mktemp dir, cleaned by trap. tmux runs only on a private
# -L server (claude --cloud needs a terminal); the default socket is never touched.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/../outsourcerer.sh"
if [ ! -f "$SRC" ]; then echo FAIL: cannot find "$SRC"; exit 1; fi

# r11 F7: HOME must be scratch BEFORE sourcing — auth/billing probes read $HOME and
# OSRC_HOME lives under it. TMP is created first so cleanup() removes everything.
TMP="$(mktemp -d)"
export HOME="$TMP/home"; mkdir -p "$HOME"
export OSRC_HOME="$TMP/osrc-home"; mkdir -p "$OSRC_HOME"

. "$SRC" >/dev/null 2>&1
SCRIPT_PATH="$SRC"   # sourced mode: $0 is this harness; point preflight/self-exec at the real script

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
# Short socket paths: a long TMUX_TMPDIR (the conformance harness) overflows macOS's 104-byte limit.
TSOCK_MAIN="/tmp/osrc-crm-$$"; TSOCK_CB="/tmp/osrc-crc-$$"
cleanup() { for s in "$TSOCK_MAIN" "$TSOCK_CB"; do [ -S "$s" ] && tmux -S "$s" kill-server 2>/dev/null; rm -f "$s"; done; rm -rf "$TMP" "$OSRC_HOME"; }
trap cleanup EXIT
export OSRC_STUB_LOG="$TMP/stub.log"; : > "$OSRC_STUB_LOG"
export OSRC_STUB_MODE="$TMP/stub.mode"

# ---------- stubs: claude / devin / codex / gh (log argv, fake auth, fake session URL) ----------
STUB="$TMP/bin"; mkdir -p "$STUB"
cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
{ echo "=== claude"; printf '<%s>\n' "$@"; } >> "$OSRC_STUB_LOG"
case "${1:-}" in
  # auth status must carry the full plan shape: cc billing is subscription ONLY on
  # loggedIn+claude.ai+firstParty+a plan subscriptionType (lib/spend.sh); bare {"loggedIn":true}
  # is unknown -> metered -> every cloud session below would refuse at the spend gate.
  auth)   cat <<'JSONEOF'
{
  "loggedIn": true,
  "authMethod": "claude.ai",
  "apiProvider": "firstParty",
  "analyticsDisabled": false,
  "projectsDirectory": "/fake/projects",
  "configDirectory": "/fake/config",
  "loginExpiresAt": "2027-01-01T00:00:00.000Z",
  "email": "fixture@example.invalid",
  "orgId": "org-fixture",
  "orgName": "Fixture Org",
  "subscriptionType": "max",
  "storedClaudeAiLogin": true,
  "planTier": "max"
}
JSONEOF
           exit 0 ;;
  --help|-h|help) echo "Usage: claude [options] [prompt]"; echo "  --cloud [description|session_id|url]"; echo "  --environment <environment_id>"; exit 0 ;;
  --cloud) case "$(cat "$OSRC_STUB_MODE" 2>/dev/null)" in
             trust) printf ' Is this a project you created or one you trust?\n  1. Yes, I trust this folder\n> 2. No, exit\n'; sleep 30; exit 0 ;;
           esac
           echo "Claude session started: https://claude.ai/code/session_test123"; exit 0 ;;
esac
exit 0
EOF
cat > "$STUB/devin" <<'EOF'
#!/usr/bin/env bash
{ echo "=== devin"; printf '<%s>\n' "$@"; } >> "$OSRC_STUB_LOG"
case "${1:-}" in
  auth)   echo "Logged in (via Devin)."; exit 0 ;;
  --help|-h|help) echo "Usage: devin [options]"; echo "  --cloud"; echo "  -p, --print [<PROMPT>]"; echo "      --prompt-file <FILE>"; exit 0 ;;
  --cloud) case "${FAKE_DEVIN_MODE:-}" in
             nolink) echo $$ > "$OSRC_STUB_LOG.pid"; echo "Preparing devin session..."; sleep 30; exit 0 ;;
             quota)  echo '{"error":"out_of_quota","message":"Agent refused the request"}'; exit 1 ;;
           esac
           if [ "${FAKE_HELP_ONLY:-}" = 1 ]; then echo "https://support.example.invalid/help"; exit 3; fi
           echo "Devin session: https://app.devin.ai/sessions/devin-0123456789abcdef"; exit 0 ;;
esac
exit 0
EOF
cat > "$STUB/codex" <<'EOF'
#!/usr/bin/env bash
[ "${2:-}" = --help ] || { echo "=== codex"; printf '<%s>\n' "$@"; } >> "$OSRC_STUB_LOG"
case "${1:-}" in
  # Like the real CLI: the status line goes to STDERR, and signed out exits non-zero.
  login)  if [ "${FAKE_CODEX_SIGNED_OUT:-}" = 1 ]; then echo "Not logged in" >&2; exit 1; fi
          echo "Logged in using ChatGPT" >&2; exit 0 ;;
  exec)   # 0.175.0 and later; the older form is `cloud exec`
    [ "${FAKE_CODEX_LEGACY:-}" = 1 ] && { [ "${2:-}" = --help ] && echo "  --json"; exit 0; }
    [ "${2:-}" = --help ] && { printf '      --cloud\n          Open the session on Codex Cloud\n      --env <ENV_ID>\n'; exit 0; }
    echo '{"type":"thread.started","thread_id":"0199a213-81c0-7800-8aa1-bbab2a035a53"}'; echo '{"type":"turn.started"}'; exit 0 ;;
  cloud)
    [ "${FAKE_CODEX_LEGACY:-}" = 1 ] || { echo "error: unrecognized subcommand 'cloud'" >&2; exit 2; }
    for a in "$@"; do [ "$a" = "--help" ] && { echo "codex cloud exec [OPTIONS] [QUERY]"; echo "  --env <ENV_ID>"; echo "  --branch <BRANCH>"; exit 0; }; done
    echo "Codex task started: https://chatgpt.com/codex/tasks/task_cloudrun1"; exit 0 ;;
esac
exit 0
EOF
cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
{ echo "=== gh"; printf '<%s>\n' "$@"; } >> "$OSRC_STUB_LOG"
echo "gh stub: not implemented" >&2; exit 1
EOF
chmod +x "$STUB"/*

# claude --cloud launches inside a tmux pane (lib/cloudrun.sh). A pane inherits the tmux
# SERVER's global env, not the caller's — on the default socket that env is whatever shell
# started the server long ago (real $HOME/PATH, no $STUB, no $OSRC_STUB_LOG), so the pane ran
# the REAL claude and the stub argv never reached the stub log. Route every tmux call the
# suite makes onto a private -L server started by this suite: its global env IS this env.
# The socket name differs from the $CB wrapper at the bottom on purpose — that test needs a
# fresh server whose env carries $CB, not $STUB.
if command -v tmux >/dev/null 2>&1; then
  printf '#!/bin/sh\nexec "%s" -S "%s" "$@"\n' "$(command -v tmux)" "$TSOCK_MAIN" > "$STUB/tmux"
  chmod +x "$STUB/tmux"
else
  # No tmux on this host: the claude vehicle check would refuse every claude test below.
  # The tmux gate itself is tested explicitly near the end, with this unset.
  export OSRC_CLOUD_ASSUME_TTY=1
fi

# ---------- fake remote + working clone (all local, zero network) ----------
BARE="$TMP/origin.git"; WORK="$TMP/work"
git init --bare "$BARE" >/dev/null 2>&1
git init "$WORK" >/dev/null 2>&1
git -C "$WORK" config user.email test@example.com
git -C "$WORK" config user.name test
printf 'hello\n' > "$WORK/README.md"
git -C "$WORK" add -A && git -C "$WORK" commit -qm init
git -C "$WORK" branch -M main
# A relative fixture remote stays local without putting a machine-specific path in the pack.
git -C "$WORK" remote add origin ../origin.git
git -C "$WORK" push -qu origin main

BRIEF="$TMP/brief.md"
printf 'Add a /healthz endpoint returning {"ok":true} and a unit test for it.\n' > "$BRIEF"
BRIEF_LOCAL="$TMP/brief-local.md"
printf 'Pull the latest WhatsApp chat export and summarize it into the report.\n' > "$BRIEF_LOCAL"
BRIEF_SECRET="$TMP/brief-secret.md"
printf 'Use this key to call the API: sk-abcdef1234567890abcdef\n' > "$BRIEF_SECRET"
BRIEF_PRIVATE="$TMP/brief-private.md"
printf 'Read the notes in /Users/someone/private/plan.md and implement them.\n' > "$BRIEF_PRIVATE"

export CLAUDE_CODE_SESSION_ID="test-L10-session"
export OSRC_CLOUD_LAUNCH_WAIT=8
# Hosted sessions use their OWN consent key (cloud-session-consent), never OSRC_CLOUD_ACK
# and never the model-API cloud-consent file. Grant it once for the happy paths below.
_cloudrun_consent_grant

start_cloud() { # runs _cloudrun_start inside WORK with stubs on PATH; args passed through
  ( cd "$WORK" && hash -r && PATH="$STUB:$PATH" _cloudrun_start "$@" )
}

# ============================== osrc_where routing table ==============================
# Run inside the fixture repo ($WORK): osrc_where's unpushed-commit check reads the cwd's
# git state, and this suite itself sits on an unpushed lane branch.
w() { local _w; _w="$( cd "$WORK" && osrc_where "$1" )"; printf '%s\n' "${_w%%$'\n'*}"; }
[ "$(w 'refactor the auth module and add unit tests')" = "cloud" ] \
  && ok "where: self-contained repo work -> cloud" || bad "where: repo work not cloud"
[ "$(w 'install the new npm packages and run the full test suite')" = "cloud" ] \
  && ok "where: install+heavy tests -> cloud" || bad "where: heavy work not cloud"
[ "$(w 'audit this third-party dependency for security issues')" = "cloud" ] \
  && ok "where: untrusted/external work -> cloud" || bad "where: untrusted work not cloud"
[ "$(w 'summarize the whatsapp chat export')" = "local" ] \
  && ok "where: whatsapp -> local" || bad "where: whatsapp not local"
[ "$(w 'restart postgres and run the migrations')" = "local" ] \
  && ok "where: local DB -> local" || bad "where: local db not local"
[ "$(w 'keep this local, do not use cloud')" = "local" ] \
  && ok "where: explicit local -> local" || bad "where: explicit local not local"
[ "$(w 'continue my work on the current branch')" = "cloud" ] \
  && ok "where: current-branch w/o unpushed -> cloud" || bad "where: current-branch misrouted"
[ "$(w '')" = "local" ] && ok "where: empty brief -> local" || bad "where: empty brief not local"
for brief in "Write release notes. The previous build crashed on my Mac." "Write release notes. The build failed twice, on my Mac." "Prepare Billing release notes. The old build failed on the user's Mac under /Users/sam/Library." \
             "Add a regression test for the error message mentioning localhost and SQLite."; do
  [ "$(w "$brief")" = cloud ] && ok "cloud: $brief" || bad "misrouted: $brief"
done
for brief in "The build failed yesterday, so debug the service on my Mac" "Debug the service on my Mac" "Inspect ~/Library/Logs/recall.log before preparing the release." \
             "Capture the attached USB webcam output for the bug report."; do
  [ "$(w "$brief")" = local ] && ok "local: $brief" || bad "misrouted: $brief"
done
# file input form
_wf="$(osrc_where "$BRIEF_LOCAL")"; [ "${_wf%%$'\n'*}" = "local" ] \
  && ok "where: brief FILE input -> local" || bad "where: file input misrouted"
# reason line present
_wf="$(osrc_where 'summarize whatsapp' | sed -n '2p')"; grep -q '^reason: ' <<<"$_wf" \
  && ok "where: reason line emitted" || bad "where: missing reason line"

# unpushed-commit routing: commit locally (not pushed) then re-check
( cd "$WORK" && git commit -qm wip --allow-empty )
_wf="$( cd "$WORK" && osrc_where 'continue my work on the current branch' )"; [ "${_wf%%$'\n'*}" = "local" ] \
  && ok "where: unpushed commits + current branch -> local" || bad "where: unpushed not detected"
git -C "$WORK" reset -q --hard HEAD~1

# cloud where subcommand goes through cmd_cloud dispatch
_wf="$(cmd_cloud where 'refactor the parser')"; [ "${_wf%%$'\n'*}" = "cloud" ] \
  && ok "cloud where: dispatch -> cloud" || bad "cloud where: dispatch failed"

# ============================== preflight: unpushed refusal ==============================
( cd "$WORK" && git commit -qm wip --allow-empty )
out="$(start_cloud t-unpushed --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude 2>&1)"; rc=$?
git -C "$WORK" reset -q --hard HEAD~1
[ $rc -ne 0 ] && ok "preflight: unpushed commits refuse (rc=$rc)" || bad "preflight: unpushed commits allowed"
grep -q 'not on ANY remote ref' <<<"$out" && ok "preflight: refusal names unpushed commits" \
  || bad "preflight: refusal message missing"
grep -q 'wip' <<<"$out" && ok "preflight: refusal lists the commit" || bad "preflight: commit not listed"
[ ! -e "$OSRC_HOME/remote/t-unpushed.json" ] && ok "preflight: no lane registered on refusal" \
  || bad "preflight: lane json written despite refusal"

# missing base branch on the remote
out="$(start_cloud t-nobranch --repo "$WORK" --base no-such-branch --brief "$BRIEF" --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q "does not exist on the remote" <<<"$out" \
  && ok "preflight: missing remote base refuses" || bad "preflight: missing base not refused (rc=$rc)"

# ============================== pack gates: secret + private =============================
out="$(start_cloud t-secret --repo "$WORK" --base main --brief "$BRIEF_SECRET" --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'live secret VALUE' <<<"$out" \
  && ok "gate: secret value in brief -> CLOUD GATE refusal" || bad "gate: secret value NOT refused (rc=$rc)"

out="$(start_cloud t-private --repo "$WORK" --base main --brief "$BRIEF_PRIVATE" --where cloud --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'PRIVATE PATH' <<<"$out" \
  && ok "gate: machine-local path in brief -> private check refusal" || bad "gate: private path NOT refused (rc=$rc)"

# denylist file path
printf 'healthz\n' > "$OSRC_HOME/cloud-private-names.txt"
out="$(start_cloud t-deny --repo "$WORK" --base main --brief "$BRIEF" --where cloud --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'PRIVATE NAME' <<<"$out" \
  && ok "gate: denylisted name -> refusal" || bad "gate: denylist NOT enforced (rc=$rc)"
rm -f "$OSRC_HOME/cloud-private-names.txt"

# ============================== hosted gate: credential files (debt repro A3/G2) ==========
# A hosted session clones the pushed remote, so a gitignored untracked .env in this checkout can
# never reach it: cloud start must not refuse on it. Unignored or tracked files still block.
printf 'K=v\n' > "$WORK/.env"
printf '.env\n' >> "$WORK/.git/info/exclude"
out="$(start_cloud t-envign --repo "$WORK" --base main --brief "$BRIEF" --where cloud --vehicle claude 2>&1)"; rc=$?
[ $rc -eq 0 ] && ! grep -q 'real credential file' <<<"$out" \
  && ok "hosted gate A3: gitignored untracked .env does not block cloud start" || bad "hosted gate A3: ignored .env refused (rc=$rc): $out"
grep -q 'stay on this machine' <<<"$out" && ok "hosted gate A3: says the ignored file stays local" || bad "hosted gate A3: no stays-local note"
out="$( cd "$WORK" && _secret_scan "refactor src" devin 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'real credential file' <<<"$out" \
  && ok "hosted gate: the same ignored .env still blocks a model-API cloud lane" || bad "hosted gate: devin lane let the ignored .env through (rc=$rc)"
out="$( cd "$WORK" && _secret_scan "start" devin session 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'send the same task through run or edit' <<<"$out" \
  && ok "session start refusal names the run/edit auto-isolation route" || bad "session refusal lacks the run/edit route (rc=$rc): $out"
sed -i.bak '/^\.env$/d' "$WORK/.git/info/exclude"; rm -f "$WORK/.git/info/exclude.bak"
out="$(start_cloud t-envunign --repo "$WORK" --base main --brief "$BRIEF" --where cloud --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'real credential file' <<<"$out" \
  && ok "hosted gate: an unignored .env still blocks cloud start" || bad "hosted gate: unignored .env allowed (rc=$rc)"
git -C "$WORK" checkout -qb t-tracked-env && git -C "$WORK" add -f .env && git -C "$WORK" commit -qm 'tracked env' \
  && git -C "$WORK" push -q origin t-tracked-env
out="$(start_cloud t-envtracked --repo "$WORK" --base t-tracked-env --brief "$BRIEF" --where cloud --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'real credential file' <<<"$out" \
  && ok "hosted gate G2: a tracked .env still blocks cloud start" || bad "hosted gate G2: tracked .env allowed (rc=$rc): $out"
git -C "$WORK" checkout -q main && git -C "$WORK" branch -qD t-tracked-env && git -C "$WORK" push -q origin --delete t-tracked-env
rm -f "$WORK/.env"

# ============================== --where routing at start =============================
out="$(start_cloud t-where --repo "$WORK" --base main --brief "$BRIEF_LOCAL" --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'routed this brief LOCAL' <<<"$out" \
  && ok "start: --where auto routes local brief away" || bad "start: local brief not routed away (rc=$rc)"

out="$(start_cloud t-where2 --repo "$WORK" --base main --brief "$BRIEF" --where local --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'cannot run a local brief' <<<"$out" \
  && ok "start: --where local is a usage error" || bad "start: --where local accepted (rc=$rc)"

# ============================== consent gate (own key: cloud-session-consent) =============
rm -f "$OSRC_HOME/cloud-session-consent" "$OSRC_HOME/cloud-consent"
out="$( cd "$WORK" && PATH="$STUB:$PATH" bash -c '
  unset OSRC_CLOUD_ACK
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  _cloudrun_start t-consent --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle claude
' </dev/null 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'cloud consent grant' <<<"$out" \
  && ok "consent: no session grant + non-interactive -> refuse" || bad "consent: proceeded without grant (rc=$rc): $out"
[ ! -e "$OSRC_HOME/remote/t-consent.json" ] && ok "consent: no lane on refusal" || bad "consent: lane written on refusal"

# the model-API consent file + OSRC_CLOUD_ACK must NOT imply hosted-session consent
printf 'granted\n' > "$OSRC_HOME/cloud-consent"
out="$( cd "$WORK" && PATH="$STUB:$PATH" bash -c '
  export OSRC_CLOUD_ACK=1
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  _cloudrun_start t-consent2 --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle claude
' </dev/null 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'cloud consent grant' <<<"$out" \
  && ok "consent: OSRC_CLOUD_ACK + model-API file do NOT grant sessions" || bad "consent: env/old file implied session consent (rc=$rc)"
rm -f "$OSRC_HOME/cloud-consent"

# `cloud consent grant` subcommand is the documented fix, then start proceeds
out="$( cd "$WORK" && PATH="$STUB:$PATH" bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  cmd_cloud consent grant >/dev/null && cmd_cloud consent status
' 2>&1 )"
grep -q 'GRANTED' <<<"$out" && ok "consent: cloud consent grant/status works" || bad "consent: grant subcommand failed: $out"
out="$(rm() { return 1; }; cmd_cloud consent revoke 2>&1)"; rc=$?
[ "$rc" != 0 ] && _cloudrun_consent_ok && grep -q 'could not revoke' <<<"$out" \
  && ok "failed revoke reports the grant still present" || bad "false revoke: rc=$rc $out"

out="$(FAKE_HELP_ONLY=1 start_cloud t-help --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'support.example.invalid/help' "$(_cloudrun_cdir)/t-help.launch.log" && [ ! -e "$OSRC_HOME/remote/t-help.json" ] && grep -q 'did not start' <<<"$out" \
  && ok "failed launch with help URL stays unregistered" || bad "help URL accepted: $out"

# ---- regression: a launch is started only once the vehicle printed a session URL or id ----
# Incident: a Devin cloud launch that printed no session link (but whose process was still alive)
# was counted as started and registered.
out="$(FAKE_DEVIN_MODE=nolink OSRC_CLOUD_LAUNCH_WAIT=2 start_cloud t-nolink --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$OSRC_HOME/remote/t-nolink.json" ] && grep -q 'Preparing devin session' <<<"$out" && grep -q 'did not start' <<<"$out" \
  && ok "no session link: launch fails, output shown, nothing registered" || bad "no-link launch counted as started (rc=$rc): $out"

# Round 2: a failed launch must stop the vehicle CLI itself (not only the wrapper), and the message
# must not claim more than is known.
spid="$(cat "$OSRC_STUB_LOG.pid" 2>/dev/null)"
# (a killed process may linger as a zombie until its reaper runs; that is dead). `ps -o stat=` is
# not supported on Git Bash, where an empty answer would pass vacuously: kill -0 decides there.
_pst="$(ps -o stat= -p "${spid:-0}" 2>/dev/null | tr -d ' ')"
[ -n "$_pst" ] || ! kill -0 "${spid:-0}" 2>/dev/null || _pst=alive
[ -n "$spid" ] && case "$_pst" in ''|Z*) true ;; *) false ;; esac && ok "failed launch: the vehicle process is gone" || bad "vehicle pid '$spid' survived a failed launch"
grep -q 'OSRC_CLOUD_LAUNCH_WAIT' <<<"$out" && grep -q 'dashboard' <<<"$out" && ok "failure message names the wait knob and the dashboard" || bad "message overstates: $out"
# rv F19: after the spend gate a failed launch may still have made a metered session: leave a note
# that a bare `status` prints until the user removes it.
orf="$(_cloudrun_cdir)/t-nolink.orphan"
st="$( cmd_status 2>/dev/null )"
[ -f "$orf" ] && grep -q '^vehicle: devin$' "$orf" && grep -q "cloud t-nolink: an untracked devin session may exist" <<<"$st" && grep -q 'clear it' <<<"$out" \
  && ok "failed launch leaves cloud/<id>.orphan and status keeps printing it" || bad "no orphan note after a failed launch: file=$(cat "$orf" 2>/dev/null) status=$(head -3 <<<"$st")"
rm -f "$orf"; st="$( cmd_status 2>/dev/null )"
grep -q 'cloud t-nolink: an untracked' <<<"$st" && bad "status still warns after the note was removed" || ok "removing the note clears the status warning"

# Round 2: --base X from a checkout whose HEAD is not X is refused.
git -C "$WORK" checkout -q -b side-r2 && git -C "$WORK" commit -q --allow-empty -m side && git -C "$WORK" push -q origin side-r2
out="$(start_cloud t-headmis --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$OSRC_HOME/remote/t-headmis.json" ] && grep -q "is not the tip of base 'main'" <<<"$out" \
  && ok "HEAD != base tip: launch refused" || bad "launch from the wrong HEAD allowed (rc=$rc): $out"
# Round 3: --sha does not skip the guard: HEAD must be the pinned commit (heavy lanes always pass --sha).
out="$(start_cloud t-headsha --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok --sha "$(git -C "$WORK" rev-parse main)" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$OSRC_HOME/remote/t-headsha.json" ] && grep -q "is not the pinned --sha" <<<"$out" && ! grep -q 'or pass --sha' <<<"$out" \
  && ok "--sha with HEAD elsewhere: launch refused" || bad "--sha skipped the HEAD guard (rc=$rc): $out"
git -C "$WORK" checkout -q main

# Round 2: generic placeholder paths pass the private check; real paths stay blocked.
pc() { printf '%s\n' "$1" > "$TMP/pc.md"; _cloudrun_private_check "$TMP/pc.md" 2>/dev/null; }
pc 'see ~/.claude/plugins/cache/<plugin>/x' && pc 'under /home/<user>/.config/<app>/' \
  && ok "placeholder paths are allowed" || bad "placeholder path rejected"
! pc 'read ~/notes.md' && ! pc 'at /Users/bob/plan.md' && ! pc 'at /home/bob/<x>/y' && ! pc 'a ~/.claude/real/path' \
  && ok "real paths still blocked" || bad "a real path slipped through"
# Round 3: every user-specific segment must be a placeholder; Windows home paths follow the same rule.
! pc 'see /home/<user>/../bob/<f>' && ! pc 'see c:\users\bob\x' && ! pc 'see ~/clients/acme-corp/<file>' && ! pc 'at /home/<user>/clients/acme/<f>' \
  && ok "one placeholder does not excuse a literal folder under home" || bad "literal home folder passed"
pc 'open C:\Users\<user>\<project>\README.md' && pc 'in C:/Users/<user>/AppData/Roaming/<app>/' && pc 'see ~/<repo>/src' \
  && ok "invented Windows and home template paths are allowed" || bad "a template path was rejected"
pc 'add GET /users/:id to src/users/x.rb' && pc 'route /api/users/42 returns 404' && pc 'see app/Home/index.tsx' \
  && ok "app routes and folders named users/Home are not home paths" || bad "a /users/ route or Home folder was blocked"
! pc 'open C:\Users\bob\proj\x' && ! pc 'open C:\Users\<user>\clients\acme\<f>' && ! pc 'at D:/Users/bob/<x>' \
  && ok "real Windows home paths are blocked" || bad "a real Windows path slipped through"

# Round 2: only the end of the log classifies a failure (an echoed prompt must not).
printf 'Brief: fix billing and rate limit handling\n' > "$TMP/cl.log"; for i in $(seq 25); do echo "line $i" >> "$TMP/cl.log"; done
[ "$(_cloudrun_classify_failure devin "$TMP/cl.log" | cut -f1)" = other ] && ok "old log lines do not classify the failure" || bad "classifier read the whole log"
echo 'HTTP 402 payment required' >> "$TMP/cl.log"
[ "$(_cloudrun_classify_failure devin "$TMP/cl.log" | cut -f1)" = billing ] && ok "recent billing line still classifies" || bad "billing missed"

# ---- regression: quota/billing errors are named as such, never as a refusal ----
out="$(FAKE_DEVIN_MODE=quota start_cloud t-quota --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -qi 'out of quota' <<<"$out" && grep -q -- '--vehicle claude' <<<"$out" && grep -qi 'not refusing' <<<"$out" && [ ! -e "$OSRC_HOME/remote/t-quota.json" ] \
  && ok "out_of_quota: surfaced as quota with a next step (another vehicle / local)" || bad "quota misreported (rc=$rc): $out"
_cl="$TMP/cls.log"
for pair in "billing:HTTP 402 Payment Required:billing" "rl:error 429 too many requests:ratelimit" "q2:usage limit reached:quota" "o:something odd:other"; do
  printf '%s\n' "$(printf '%s' "$pair" | cut -d: -f2)" > "$_cl"
  [ "$(_cloudrun_classify_failure devin "$_cl" | cut -f1)" = "$(printf '%s' "$pair" | cut -d: -f3)" ] \
    && ok "classify: ${pair%%:*}" || bad "classify: ${pair%%:*} -> $(_cloudrun_classify_failure devin "$_cl" | cut -f1)"
done

# ---- regression: folder-trust prompt in the claude --cloud pane fails the launch, never accepted ----
if command -v tmux >/dev/null 2>&1; then
  printf trust > "$OSRC_STUB_MODE"
  out="$(OSRC_CLOUD_LAUNCH_WAIT=10 start_cloud t-trust --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude 2>&1)"; rc=$?
  rm -f "$OSRC_STUB_MODE"
  [ "$rc" -ne 0 ] && [ ! -e "$OSRC_HOME/remote/t-trust.json" ] && grep -qi 'trust this folder yet' <<<"$out" && grep -q 'never accepts trust' <<<"$out" \
    && ok "trust prompt: launch fails with a clear message, nothing registered" || bad "trust prompt not handled (rc=$rc): $out"
  _ls="$(tmux list-sessions 2>/dev/null)"; grep -q osrc-cloud <<<"$_ls" && bad "trust prompt: launcher pane left running" || ok "trust prompt: launcher pane torn down"
fi

# ============================== L7 spend gate integration ==============================
# when _osrc_spend_gate is loaded, cloud start calls it with the vehicle->lane mapping
# (claude->cc, devin->dv, codex->cx) BEFORE consent/launch.
out="$( cd "$WORK" && PATH="$STUB:$PATH" OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  _osrc_spend_gate() { echo "SPEND_GATE|$1|$2|$3|$4" >> "'"$OSRC_STUB_LOG"'"; }
  _cloudrun_start t-spend --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle claude --model sonnet-test
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'SPEND_GATE|cc|sonnet-test|claude|cloud session t-spend' "$OSRC_STUB_LOG" \
  && ok "spend: gate called lane=cc model=sonnet-test disp=claude" || bad "spend: gate args wrong/missing (rc=$rc): $(grep SPEND "$OSRC_STUB_LOG")"
: > "$OSRC_STUB_LOG"
out="$( cd "$WORK" && PATH="$STUB:$PATH" OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  _osrc_spend_gate() { echo "SPEND_GATE|$1|$2|$3|$4" >> "'"$OSRC_STUB_LOG"'"; }
  _cloudrun_start t-spenddv --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin
' 2>&1 )"; rc=$?
grep -q 'SPEND_GATE|dv||devin|' "$OSRC_STUB_LOG" \
  && ok "spend: devin maps to dv lane (ACU-metered)" || bad "spend: devin lane mapping wrong: $(grep SPEND "$OSRC_STUB_LOG")"
# a refusing gate must stop the launch dead
out="$( cd "$WORK" && PATH="$STUB:$PATH" bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  _osrc_spend_gate() { die "spend gate refused (test)"; }
  _cloudrun_start t-spendno --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle claude
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'spend gate refused' <<<"$out" \
  && ok "spend: gate refusal stops launch" || bad "spend: refusal not honored (rc=$rc)"
[ ! -e "$OSRC_HOME/remote/t-spendno.json" ] && ok "spend: no lane registered on refusal" || bad "spend: lane written on refusal"

# ---- fail closed when NO spend gate is loaded (finding A) ----
# devin cloud is metered: refuses unless THIS command carries --spend-ok
out="$(start_cloud t-devin-nook --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q -- '--spend-ok' <<<"$out" \
  && ok "spend: devin refuses without --spend-ok when gate absent" || bad "spend: devin fail-open (rc=$rc): $out"
[ ! -e "$OSRC_HOME/remote/t-devin-nook.json" ] && ok "spend: no lane on devin refusal" || bad "spend: lane written on devin refusal"
out="$(start_cloud t-devin-ok --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ $rc -eq 0 ] && grep -q 'devin session started' <<<"$out" \
  && ok "spend: --spend-ok approves THIS devin launch only" || bad "spend: --spend-ok failed (rc=$rc): $out"
# An absent spend gate REFUSES the launch (torture-room arch F2): no "launch with a note" path.
# L7 merged: lib/spend.sh IS loaded in this suite, so simulate its absence for this check.
out="$( cd "$WORK" && PATH="$STUB:$PATH" bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  unset -f _osrc_spend_gate
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  _cloudrun_start t-claude-nogate --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle claude
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && ! grep -q 'session started' <<<"$out" && grep -q 'spend gate refused' <<<"$out" \
  && ok "spend: a missing spend gate refuses the cloud launch" || bad "spend: claude no-gate path launched or did not refuse (rc=$rc): $out"

# ---- finding C: --spend-ok exports OSRC_SPEND_OK, devin always asks, OSRC_SPEND_NEXT set ----
# gate loaded AND permissive: devin STILL refuses without the flag (gate is additive, not a substitute)
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  _osrc_spend_gate() { echo "GATE|$1|$2|$3|$4|SPEND_OK=${OSRC_SPEND_OK:-unset}|NEXT=${OSRC_SPEND_NEXT:-unset}" >> "'"$OSRC_STUB_LOG"'"; return 0; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-dvgate --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q -- '--spend-ok' <<<"$out" \
  && ok "spend: devin refuses without --spend-ok even when gate loaded" || bad "spend: gate substituted for flag (rc=$rc): $out"
grep -q 'GATE|dv||devin|cloud session t-dvgate' "$OSRC_STUB_LOG" \
  && ok "spend: gate still called for devin (additive)" || bad "spend: gate not called for devin"
# --spend-ok exports OSRC_SPEND_OK=1 + OSRC_SPEND_NEXT carries the runnable line
: > "$OSRC_STUB_LOG"
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  _osrc_spend_gate() { echo "GATE|SPEND_OK=${OSRC_SPEND_OK:-unset}|NEXT=${OSRC_SPEND_NEXT:-unset}" >> "'"$OSRC_STUB_LOG"'"; return 0; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-dvok --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin --spend-ok
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'GATE|SPEND_OK=1|' "$OSRC_STUB_LOG" \
  && ok "spend: --spend-ok exports OSRC_SPEND_OK=1 to the gate" || bad "spend: OSRC_SPEND_OK not exported (rc=$rc): $out"
{ _t3b_pipe="$(grep 'GATE|' "$OSRC_STUB_LOG")" && grep -q 'NEXT=.*cloud start t-dvok' <<<"$_t3b_pipe"; } \
  && ok "spend: OSRC_SPEND_NEXT carries the runnable cloud start line" || bad "spend: OSRC_SPEND_NEXT wrong: $(grep GATE "$OSRC_STUB_LOG")"
# inherited OSRC_SPEND_OK=1 WITHOUT the flag does not satisfy the devin check
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 OSRC_SPEND_OK=1 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-dvenv --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q -- '--spend-ok' <<<"$out" \
  && ok "spend: inherited OSRC_SPEND_OK=1 does not approve devin" || bad "spend: env var approved devin (rc=$rc)"
# heavy-* lane ids refuse to run without --sha (pack cannot drift from the offer)
out="$(start_cloud heavy-1-deadbeef --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q -- '--sha' <<<"$out" \
  && ok "sha: heavy-* id refuses without --sha" || bad "sha: heavy id ran without --sha (rc=$rc): $out"
out="$(start_cloud heavy-2-deadbeef --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude --sha "$(git -C "$WORK" rev-parse HEAD)" 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "sha: heavy-* id + --sha launches" || bad "sha: heavy id + --sha failed (rc=$rc): $out"

# ============================== URL credential stripping ==============================
cu="$(_osrc_url_clean 'https://x-access-token:TOK123@github.com/acme/widgets.git')"
[ "$cu" = "https://github.com/acme/widgets.git" ] \
  && ok "urlclean: user:pass@ stripped" || bad "urlclean: '$cu'"
cu2="$(_osrc_url_clean 'https://user@github.com/acme/widgets.git')"
[ "$cu2" = "https://github.com/acme/widgets.git" ] \
  && ok "urlclean: bare user@ stripped" || bad "urlclean user@: '$cu2'"
# finding D edge cases: scp-style git@ preserved, password containing @, ssh:// bare login
cu3="$(_osrc_url_clean 'git@github.com:acme/widgets.git')"
[ "$cu3" = "git@github.com:acme/widgets.git" ] \
  && ok "urlclean: scp-style git@host:path preserved" || bad "urlclean git@: '$cu3'"
cu4="$(_osrc_url_clean 'https://user:p@ss@host.example/a.git')"
[ "$cu4" = "https://host.example/a.git" ] \
  && ok "urlclean: password containing @ stripped through LAST @" || bad "urlclean p@ss: '$cu4'"
cu5="$(_osrc_url_clean 'ssh://git@github.com/acme/widgets.git')"
[ "$cu5" = "ssh://git@github.com/acme/widgets.git" ] \
  && ok "urlclean: ssh:// bare git@ login kept" || bad "urlclean ssh git@: '$cu5'"
cu6="$(_osrc_url_clean 'ssh://user:p@ss@host.example/a.git')"
[ "$cu6" = "ssh://host.example/a.git" ] \
  && ok "urlclean: ssh:// password userinfo stripped" || bad "urlclean ssh p@ss: '$cu6'"
parsed="$( _cloudrun_repo_parse 'https://u:p@github.com/acme/widgets.git' )"
grep -qE 'u:p@|widgets' <<<"$parsed" && ! grep -q 'u:p@' <<<"$parsed" \
  && ok "urlclean: repo_parse emits credential-free url+display" || bad "urlclean: parse leaked: $parsed"
# owner/name must reach git as one github URL (2026-11-19: it was wrapped twice, .git.git).
parsed="$( _cloudrun_repo_parse 'acme/widgets' )"
fu="$(_cloudrun_fetch_url "$(cut -f1 <<<"$parsed")" "$(cut -f2 <<<"$parsed")")"
[ "$fu" = "https://github.com/acme/widgets.git" ] && ok "owner/name fetch url is wrapped once" || bad "owner/name fetch url: '$fu'"
out="$( bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  _secret_scan "clone https://u:p@github.com/acme/widgets.git and run tests" t-url
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'secret VALUE' <<<"$out" \
  && ok "secret-scan: URL credential pattern hard-blocks" || bad "secret-scan: URL cred missed (rc=$rc): $out"
# pack pins the sha and demands the RESULT echo it
(cd "$WORK" && git rev-parse HEAD >/dev/null 2>&1) && \
out="$(start_cloud t-packsha --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude 2>&1)"; rc=$?
PK="$(ls "$OSRC_HOME"/cloud/t-packsha.pack.md 2>/dev/null)"
[ -n "$PK" ] && grep -q 'pinned commit:' "$PK" && grep -q 'sha=' "$PK" \
  && ok "pack: sha pinned + RESULT echo required" || bad "pack: missing sha contract (rc=$rc)"
# Three lanes wrote rc=0 over a red conformance run: the old wording ("0 if your work is complete")
# allowed it. The pack must tie rc=0 to every check passing.
[ -n "$PK" ] && grep -q 'every check you ran passed' "$PK" && ! grep -q 'rc=<0 if your work is complete>' "$PK" \
  && ok "pack: rc=0 only when every check passed" || bad "pack lets a red check read rc=0"

# --sha carries an offer's exact pinned commit through (finding F); refuses unpushed/unknown
SHA_PIN="$(git -C "$WORK" rev-parse HEAD)"
out="$(start_cloud t-sha --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude --sha "$SHA_PIN" 2>&1)"; rc=$?
PK2="$OSRC_HOME/cloud/t-sha.pack.md"
[ $rc -eq 0 ] && grep -q "pinned commit: $SHA_PIN" "$PK2" \
  && ok "sha: --sha pins the exact commit in the pack" || bad "sha: --sha not honored (rc=$rc): $out"
( cd "$WORK" && git commit -qm tmp --allow-empty )
SHA_UNP="$(git -C "$WORK" rev-parse HEAD)"
out="$(start_cloud t-shaunp --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude --where cloud --sha "$SHA_UNP" 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'not on any remote\|could never see' <<<"$out" \
  && ok "sha: unpushed --sha refused" || bad "sha: unpushed --sha allowed (rc=$rc): $out"
git -C "$WORK" reset -q --hard HEAD~1
out="$(start_cloud t-shabad --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude --where cloud --sha deadbeefdeadbeef 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'not a commit' <<<"$out" \
  && ok "sha: unknown --sha refused" || bad "sha: bad --sha allowed (rc=$rc): $out"

# ============================== vehicle probes ========================================
# all vehicles missing -> auto refuses with reasons
out="$( cd "$WORK" && bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  have() { case "$1" in claude|devin|codex) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  _cloudrun_start t-noveh --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle auto
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'no usable hosted-session vehicle' <<<"$out" \
  && ok "vehicle: all missing -> auto refuses" || bad "vehicle: all-missing not refused (rc=$rc)"

# claude missing, and an older codex with no environment id -> auto skips to devin
: > "$OSRC_STUB_LOG"
out="$( cd "$WORK" && FAKE_CODEX_LEGACY=1 OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  have() { case "$1" in claude) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"; OSRC_STUB_LOG="'"$OSRC_STUB_LOG"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-skip --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle auto --spend-ok
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'devin session started' <<<"$out" \
  && ok "vehicle: missing claude -> auto skips to devin" || { bad "vehicle: skip-to-devin failed (rc=$rc)"; echo "SKIPDEBUG: $out" >&2; echo "STUBLOG: $(cat "$OSRC_STUB_LOG")" >&2; }
grep -q 'vehicle skipped' <<<"$out" && ok "vehicle: skip reason printed" || bad "vehicle: skip reason missing"

if ( claude() { return 1; }; export -f claude; PATH="$STUB:$PATH" _cloudrun_vehicle_ok claude ); then
  ok "preflight uses the launch executable despite an exported claude function"
else bad "preflight used the shell wrapper"; fi

# ============================== default vehicle order =====================================
# 0.17.2 bug: `cloud start` with no --vehicle could land on devin (metered ACU — and the start
# refuses it without --spend-ok) ahead of the subscription vehicles. Pick order is
# claude -> codex -> devin; under claude conserve the conserved lane drops last but codex
# still outranks devin.
veh="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  PATH="'"$STUB"':$PATH" _cloudrun_pick_vehicle auto env-order-1
' 2>/dev/null )"
[ "$veh" = "claude" ] && ok "order: auto tries claude first" || bad "order: auto picked '$veh'"

veh="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  have() { case "$1" in claude) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_pick_vehicle auto env-order-1
' 2>/dev/null )"
[ "$veh" = "codex" ] && ok "order: claude missing -> codex before devin" || bad "order: picked '$veh'"

veh="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  have() { case "$1" in claude|codex) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_pick_vehicle auto env-order-1
' 2>/dev/null )"
[ "$veh" = "devin" ] && ok "order: only devin left -> devin still reachable" || bad "order: picked '$veh'"

# end to end: auto with claude unavailable lands on codex — no --spend-ok passed, so a devin
# pick would have refused outright; the subscription lane winning is the regression proof.
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  unset OPENAI_API_KEY CODEX_API_KEY OPENAI_BASE_URL CODEX_HOME
  have() { case "$1" in claude) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"; OSRC_STUB_LOG="'"$OSRC_STUB_LOG"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-order --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle auto --env env-order-9
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'codex session started' <<<"$out" \
  && ok "order: cloud start auto lands on codex, not metered devin" || bad "order: auto start (rc=$rc): $out"

# ============================== launch argv per vehicle ===============================
: > "$OSRC_STUB_LOG"
out="$(start_cloud t-claude --repo "$WORK" --base main --brief "$BRIEF" --vehicle claude --claude-env ccpool-1 --model sonnet-test 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "launch: claude start rc=0" || { bad "launch: claude rc=$rc"; echo "$out"; }
sec="$(awk '/=== claude/{f=1;next}/=== /{f=0}f' "$OSRC_STUB_LOG")"
grep -qx -- '<--cloud>' <<<"$sec" && ok "launch: claude argv has --cloud" || bad "launch: claude --cloud missing"
grep -q 'ccpool-1' <<<"$sec" && ok "launch: claude --environment passed" || bad "launch: --environment missing"
grep -q 'sonnet-test' <<<"$sec" && ok "launch: claude --model passed" || bad "launch: --model missing"
grep -q 'cloud/t-claude' <<<"$sec" && ok "launch: pack names work branch cloud/<id>" || bad "launch: pack missing branch"
grep -q 't-claude.READY' <<<"$sec" && ok "launch: pack carries READY contract" || bad "launch: pack missing READY"
[ -f "$OSRC_HOME/remote/t-claude.json" ] && ok "lane: remote/t-claude.json registered" || bad "lane: json missing"
{ _t3b_pipe="$(jq -r '.vehicle // empty' "$OSRC_HOME/remote/t-claude.json" 2>/dev/null)" && grep -qx 'claude' <<<"$_t3b_pipe"; } \
  && ok "lane: vehicle field = claude" || bad "lane: vehicle field wrong"
# Hover cards name lane, model, issue and PR: the cloud track carries the model it was started with,
# and a lane started without --model says it runs the vehicle's default.
[ "$(jq -r '.model // empty' "$OSRC_HOME/remote/t-claude.json" 2>/dev/null)" = sonnet-test ] \
  && ok "lane: model recorded at registration" || bad "lane: model not recorded"
type _osrc_hub_lane_remote >/dev/null 2>&1 || . "$SCRIPT_DIR/../lib/hub.sh" >/dev/null 2>&1
[ "$(_osrc_hub_lane_remote t-claude 2>/dev/null | jq -r '.model // empty')" = 'requested sonnet-test' ] \
  && ok "hover: cloud track names the model that was requested" || bad "hover: cloud track model missing: $(_osrc_hub_lane_remote t-claude 2>&1 | head -3)"
{ _t3b_pipe="$(jq -r '.session_ref // empty' "$OSRC_HOME/remote/t-claude.json" 2>/dev/null)" && grep -q 'claude.ai' <<<"$_t3b_pipe"; } \
  && ok "lane: session_ref captured from launch log" || bad "lane: session_ref missing"
{ _t3b_pipe="$(jq -r '.branch // empty' "$OSRC_HOME/remote/t-claude.json" 2>/dev/null)" && grep -qx 'cloud/t-claude' <<<"$_t3b_pipe"; } \
  && ok "lane: branch = cloud/t-claude" || bad "lane: branch wrong"
[ -f "$OSRC_HOME/owners/test-L10-session/t-claude" ] && ok "owner: owner record written" || bad "owner: record missing"
grep -q 'Claude subscription' <<<"$out" && ok "quota: claude plan disclosed" || bad "quota: claude plan missing"
grep -q 'session:' <<<"$out" && ok "output: session ref printed" || bad "output: session ref missing"

: > "$OSRC_STUB_LOG"
out="$(start_cloud t-devin --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "launch: devin start rc=0" || { bad "launch: devin rc=$rc"; echo "$out"; }
sec="$(awk '/=== devin/{f=1;next}/=== /{f=0}f' "$OSRC_STUB_LOG")"
grep -qx -- '<--cloud>' <<<"$sec" && grep -qx -- '<-p>' <<<"$sec" && grep -q -- '--prompt-file' <<<"$sec" \
  && ok "launch: devin argv = --cloud -p --prompt-file" || bad "launch: devin argv wrong"
pf="$(echo "$sec" | grep -A1 -- '--prompt-file' | sed -n '2p' | tr -d '<>')"
[ -n "$pf" ] && [ -f "$pf" ] && grep -q 'cloud/t-devin' "$pf" \
  && ok "launch: devin prompt-file is the context pack" || bad "launch: prompt-file wrong ($pf)"
{ _t3b_pipe="$(jq -r '.vehicle' "$OSRC_HOME/remote/t-devin.json" 2>/dev/null)" && grep -qx 'devin' <<<"$_t3b_pipe"; } \
  && ok "lane: devin vehicle recorded" || bad "lane: devin vehicle wrong"

: > "$OSRC_STUB_LOG"
out="$(start_cloud t-codexnew --repo "$WORK" --base main --brief "$BRIEF" --vehicle codex --model sol-test 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "launch: current codex starts without an environment id" || { bad "launch: current codex rc=$rc"; echo "$out"; }
sec="$(awk '/=== codex/{f=1;s="";next}/=== /{f=0}f{s=s $0 "\n"}END{printf "%s", s}' "$OSRC_STUB_LOG")"
[ "$(head -5 <<<"$sec" | tr -d '\n')" = '<exec><--cloud><--json><-m><sol-test>' ] && grep -q 'cloud/t-codexnew' <<<"$sec" && ! grep -q -- '--branch\|--env' <<<"$sec" \
  && ok "launch: codex argv = exec --cloud --json, no branch flag" || bad "launch: current codex argv: $(head -8 <<<"$sec")"
[ "$(jq -r '.resolved_model' "$OSRC_HOME/remote/t-codexnew.json")" = sol-test ] && ok "launch: the model current codex took is on record" || bad "launch: codex model not recorded"
grep -q '0199a213-81c0-7800-8aa1-bbab2a035a53' <<<"$out" && ok "launch: codex thread id is the session" || bad "launch: no codex thread id: $out"
out="$(start_cloud t-codexenv --repo "$WORK" --base main --brief "$BRIEF" --vehicle codex --env env-test-7 2>&1)"; rc=$?
[ $rc -eq 0 ] && grep -q 'env-test-7' <<<"$(grep -A1 -- '<--env>' "$OSRC_STUB_LOG")" && ok "launch: codex environment is passed when named" || bad "launch: codex env (rc=$rc)"

: > "$OSRC_STUB_LOG"; export FAKE_CODEX_LEGACY=1
out="$(start_cloud t-codex --repo "$WORK" --base main --brief "$BRIEF" --vehicle codex --env env-test-9 2>&1)"; rc=$?
[ "$(jq -r '.resolved_model' "$OSRC_HOME/remote/t-codex.json")" = null ] && ok "launch: older codex claims no model" || bad "launch: older codex claims a model"
[ $rc -eq 0 ] && ok "launch: older codex start rc=0" || { bad "launch: codex rc=$rc"; echo "$out"; }
sec="$(awk '/=== codex/{f=1;next}/=== /{f=0}f' "$OSRC_STUB_LOG")"
grep -qx -- '<cloud>' <<<"$sec" && grep -qx -- '<exec>' <<<"$sec" && grep -q -- '<--env>' <<<"$sec" \
  && ok "launch: codex argv = cloud exec --env" || bad "launch: codex argv wrong"
grep -q 'env-test-9' <<<"$sec" && grep -qx -- '<--branch>' <<<"$sec" && grep -qx -- '<main>' <<<"$sec" \
  && ok "launch: codex env id + branch passed" || bad "launch: codex env/branch missing"
grep -q 'Codex plan' <<<"$out" && ok "quota: codex plan disclosed" || bad "quota: codex plan missing"

# codex without env id -> refused
out="$(start_cloud t-codexnoenv --repo "$WORK" --base main --brief "$BRIEF" --vehicle codex 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'environment id' <<<"$out" \
  && ok "older codex: missing --env refuses with reason" || bad "codex: missing env not refused (rc=$rc)"
unset FAKE_CODEX_LEGACY

# ============================== registration hooks =====================================
# L2 present: stub cmd_lane -> it is called with the lane-add contract
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  cmd_lane() { printf "LANEADD|%s\n" "$*" >> "'"$OSRC_STUB_LOG"'"; return 0; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-l2 --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin --spend-ok --done-when "check:npm test"
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'LANEADD|add t-l2 --branch cloud/t-l2' "$OSRC_STUB_LOG" \
  && ok "register: cmd_lane lane add invoked with contract args" || bad "register: cmd_lane not called (rc=$rc)"
{ _t3b_pipe="$(grep 'LANEADD' "$OSRC_STUB_LOG")" && grep -q -- '--ready READY' <<<"$_t3b_pipe"; } && { _t3b_pipe="$(grep 'LANEADD' "$OSRC_STUB_LOG")" && grep -q -- '--done-when check:npm test' <<<"$_t3b_pipe"; } \
  && ok "register: ready marker + done-when forwarded" || bad "register: lane args incomplete"
out="$(cmd_lane() { echo 'fixture registry failure' >&2; return 1; }; _cloudrun_register t-l2fail devin cloud/t-l2fail git "$BARE" "$WORK" main "$BRIEF" '' '' '' 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'fixture registry failure' <<<"$out" && [ ! -e "$OSRC_HOME/remote/t-l2fail.json" ] \
  && ok "register: real helper failure is surfaced without fallback" || bad "register: helper failure concealed (rc=$rc): $out"
out="$(start_cloud t-l2fail --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'unresolved launch' <<<"$out" && grep -q 'registration failed' "$OSRC_HOME/cloud/t-l2fail.orphan" \
  && ok "a registration failure warns and prevents a duplicate launch" || bad "untracked launch retry: $out"
( unset -f cmd_lane; _cloudrun_register t-nomodel devin cloud/t-nomodel git "$BARE" "$WORK" main "$BRIEF" '' '' '' ) >/dev/null 2>&1
[ "$(jq -r '.model // empty' "$OSRC_HOME/remote/t-nomodel.json" 2>/dev/null)" = "devin default" ] \
  && ok "register: no --model records the vehicle default" || bad "register: default model not recorded"

# ============================== conserve mode -> devin preferred =====================
# (a) lane-posture down marker on the claude-native lane (key cc)
mkdir -p "$OSRC_HOME/lane-posture"
printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$OSRC_HOME/lane-posture/cc.down"
out="$(FAKE_CODEX_LEGACY=1 start_cloud t-conserve --repo "$WORK" --base main --brief "$BRIEF" --vehicle auto --spend-ok 2>&1)"; rc=$?
veh="$( PATH="$STUB:$PATH" _cloudrun_pick_vehicle auto "" 2>/dev/null )"
rm -f "$OSRC_HOME/lane-posture/cc.down"
[ "$veh" = codex ] && ok "conserve: a current codex, on the plan, goes before metered devin" || bad "conserve: picked '$veh'"
[ $rc -eq 0 ] && grep -q 'devin session started' <<<"$out" \
  && ok "conserve: lane-posture cc.down -> auto picks devin" || bad "conserve: posture marker ignored (rc=$rc): $out"

# (b) session-limit pressure at/over the conserve line
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 FAKE_CODEX_LEGACY=1 OSRC_CC_PRESSURE=80 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  SCRIPT_PATH="'"$SRC"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-conserve2 --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle auto --spend-ok
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'devin session started' <<<"$out" \
  && ok "conserve: claude window >= threshold -> auto picks devin" || bad "conserve: pressure ignored (rc=$rc): $out"

# L6 present: stub osrc_done_set -> called with a check: spec + cwd
: > "$OSRC_STUB_LOG"
out="$( cd "$WORK" && OSRC_CLOUD_ACK=1 OSRC_CLOUD_LAUNCH_WAIT=8 bash -c '
  source "'"$SRC"'" >/dev/null 2>&1
  osrc_done_set() { printf "DONESET|%s|%s|%s\n" "$1" "$2" "$3" >> "'"$OSRC_STUB_LOG"'"; return 0; }
  SCRIPT_PATH="'"$SRC"'"; OSRC_HOME="'"$OSRC_HOME"'"
  PATH="'"$STUB"':$PATH" _cloudrun_start t-l6 --repo "'"$WORK"'" --base main --brief "'"$BRIEF"'" --vehicle devin --spend-ok
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && grep -q 'DONESET|t-l6|check:bash ' "$OSRC_STUB_LOG" \
  && ok "done contract: osrc_done_set invoked" || bad "done contract: osrc_done_set not called (rc=$rc)"
done_script="$(grep 'DONESET|t-l6' "$OSRC_STUB_LOG" | cut -d'|' -f3 | sed 's/^check:bash //')"
[ -n "$done_script" ] && [ -x "$done_script" ] && grep -q 'cloud/t-l6' "$done_script" \
  && ok "done contract: generated check script verifies cloud/<id> + READY" || bad "done contract: check script bad ($done_script)"
# Round 3: READY on the session's own branch (recorded by the poll as .poll_branch) passes the check
# (run from the checkout, as the done contract does: the fetch URL may be relative).
git -C "$WORK" checkout -q -b sess-r3 && printf 'READY t-l6\n' > "$WORK/t-l6.READY" && git -C "$WORK" add t-l6.READY \
  && git -C "$WORK" commit -q -m "t-l6 READY" && git -C "$WORK" push -q origin HEAD:refs/heads/claude/t-l6-Qx1 && git -C "$WORK" checkout -q main
_s="$(mktemp -d)"; mkdir -p "$_s/remote"; printf '{"poll_branch":"claude/t-l6-Qx1"}\n' > "$_s/remote/t-l6.json"
# scratch registry, so the launched lane's own json stays untouched; a literal swap of the %q-quoted path
Q="$(printf '%q' "$OSRC_HOME/remote/t-l6.json")" R="$(printf '%q' "$_s/remote/t-l6.json")" \
  awk '{ o = ""; while ((i = index($0, ENVIRON["Q"])) > 0) { o = o substr($0, 1, i - 1) ENVIRON["R"]; $0 = substr($0, i + length(ENVIRON["Q"])) } print o $0 }' "$done_script" > "$_s/check.sh"
[ -n "$done_script" ] && (cd "$WORK" && bash "$_s/check.sh") && ok "done contract: READY on the followed session branch passes" || bad "done check cannot see the session branch"
rm -rf "$_s"

# Both helpers present: real lane registry and done contract, not stubs.
out="$(start_cloud t-real --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && jq -e '.id == "t-real" and .branch == "cloud/t-real" and .vehicle == "devin"' "$OSRC_HOME/remote/t-real.json" >/dev/null \
  && [ -f "$OSRC_HOME/owners/$CLAUDE_CODE_SESSION_ID/t-real" ] \
  && ok "register: real lane registry and owner used" || bad "register: real lane registry failed (rc=$rc): $out"
jq -e --arg cwd "$(cd "$WORK" && pwd -P)" '.cwd == $cwd and (.spec | startswith("check:bash "))' "$OSRC_HOME/done/t-real.json" >/dev/null 2>&1 \
  && grep -q 'osrc_done_set t-real' <<<"$out" \
  && ok "done contract: real helper stored check and cwd" || bad "done contract: real helper failed: $out"

# Duplicate must be rejected before any second vehicle probe or launch.
: > "$OSRC_STUB_LOG"
out="$(start_cloud t-real --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'already registered' <<<"$out" && [ ! -s "$OSRC_STUB_LOG" ] \
  && ok "register: duplicate refused before vehicle use" || bad "register: duplicate not safely refused (rc=$rc): $out"

# Neither helper: still registers the lane json + prints the degrade note.
out="$(unset -f cmd_lane osrc_done_set; start_cloud t-bare --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ $rc -eq 0 ] && [ -f "$OSRC_HOME/remote/t-bare.json" ] \
  && ok "register: fallback json written when helpers absent" || bad "register: fallback failed (rc=$rc)"
grep -q 'osrc_done_set not merged yet' <<<"$out" \
  && ok "done contract: absent-helper note printed" || bad "done contract: missing degrade note"

# Duplicate also refuses in the fallback path.
out="$(unset -f cmd_lane osrc_done_set; start_cloud t-bare --repo "$WORK" --base main --brief "$BRIEF" --vehicle devin --spend-ok 2>&1)"; rc=$?
[ $rc -ne 0 ] && grep -q 'already registered' <<<"$out" \
  && ok "register: duplicate lane id refused" || bad "register: duplicate id allowed (rc=$rc)"

# ============================== cloud ls ==============================================
lsout="$(cmd_cloud ls 2>/dev/null)"
grep -qE 't-claude[[:space:]]+claude' <<<"$lsout" \
  && ok "cloud ls: lists registered lanes with vehicle" || bad "cloud ls: missing lanes"

# ============================== symlink loader ========================================
ln -s "$SRC" "$TMP/osrc-link"
link_out="$(OSRC_HOME="$OSRC_HOME" "$TMP/osrc-link" cloud where 'refactor the auth module' 2>&1)"; lrc=$?
[ $lrc -eq 0 ] && [ "${link_out%%$'\n'*}" = "cloud" ] \
  && ok "loader: symlink invocation resolves lib functions" || bad "loader: symlink dispatch failed (rc=$lrc): $link_out"
link_out="$(OSRC_HOME="$OSRC_HOME" "$TMP/osrc-link" cloud ls 2>&1)"; lrc=$?
grep -q 't-claude' <<<"$link_out" \
  && ok "loader: symlink cloud ls works" || bad "loader: symlink cloud ls failed (rc=$lrc)"

# claude --cloud needs a terminal (2026-11-19: a nohup launch died at once yet printed "started").
# A fake claude that refuses without a TTY, on a private tmux server so no real session is touched.
CB="$TMP/cloudbin"; mkdir -p "$CB" "$TMP/croot"
if command -v tmux >/dev/null 2>&1; then
  printf '#!/bin/sh\nexec %s -S "%s" "$@"\n' "$(command -v tmux)" "$TSOCK_CB" > "$CB/tmux"
  printf '#!/bin/sh\n[ -z "${STALE_ACCOUNT+x}" ] && [ "$HOME" = "$EXPECTED_HOME" ] || exit 2\n[ -t 1 ] || { echo "Error: --cloud requires an interactive terminal" >&2; exit 1; }\necho "Session: https://claude.ai/code/session_TESTREF01"\nexit 0\n' > "$CB/claude"
  chmod +x "$CB/tmux" "$CB/claude"
  STALE_ACCOUNT=wrong HOME="$TMP/stale-home" PATH="/usr/bin:/bin" "$CB/tmux" new-session -d -s stale 'sleep 60'
  : > "$TMP/c1.launch.log.piped"
  lo="$(EXPECTED_HOME="$HOME" PATH="$CB:$PATH" OSRC_CLOUD_LAUNCH_WAIT=8 _cloudrun_launch claude /dev/null "brief" "$TMP/c1.launch.log" "$TMP/c1.pid" "$TMP/croot" main)"
  grep -q 'url:https://claude.ai/code/session_TESTREF01' <<<"$lo" && ok "claude cloud runs in a terminal and its session link is read" || bad "claude cloud launch: $lo / $(cat "$TMP/c1.launch.log" 2>/dev/null)"
  if ( tmux() { if [ "$1" = pipe-pane ]; then return 1; fi; "$CB/tmux" "$@"; }
       PATH="$CB:$PATH" _cloudrun_launch claude /dev/null brief "$TMP/c3.log" "$TMP/c3.pid" "$TMP/croot" main ); then
    bad "failed pipe attachment accepted"
  elif [ -s "$TMP/c3.log" ] || grep -q '^osrc-cloud-' <<<"$("$CB/tmux" list-sessions -F '#{session_name}' 2>/dev/null)"; then
    bad "failed attachment left a launcher running"
  else ok "pipe attachment failure unwinds the pane"; fi
  tmux -S "$TSOCK_CB" kill-server 2>/dev/null
else
  ok "tmux absent: claude cloud terminal check skipped"
fi
printf '#!/bin/sh\necho "boom: no auth" >&2; exit 1\n' > "$CB/devin"; chmod +x "$CB/devin"
lo="$(PATH="$CB:$PATH" OSRC_CLOUD_LAUNCH_WAIT=3 _cloudrun_launch devin /dev/null "brief" "$TMP/c2.launch.log" "$TMP/c2.pid" "$TMP/croot" main)"
[ -z "$(sed -n 2p <<<"$lo")" ] && ! kill -0 "$(sed -n 1p <<<"$lo")" 2>/dev/null && ok "a launcher that dies leaves no session link (start then refuses)" || bad "dead launcher: $lo"
grep -q 'session did not start' "$SCRIPT_DIR/../lib/cloudrun.sh" && ok "cloud start refuses to say started when the launcher died with no link" || bad "no dead-launch refusal in cloud start"

# ============================== #92 / #93 vehicle checks ===============================
# #93: codex prints "Logged in" on stderr; the check must see it, and must not accept "Not logged in".
if ( PATH="$STUB:$PATH" _cloudrun_vehicle_ok codex env-x ) 2>/dev/null; then
  ok "codex vehicle: signed in (status on stderr) is usable"
else bad "codex vehicle: stderr 'Logged in' not recognised"; fi
out="$( FAKE_CODEX_SIGNED_OUT=1 PATH="$STUB:$PATH" _cloudrun_vehicle_ok codex env-x 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'codex not signed in' <<<"$out" \
  && ok "codex vehicle: 'Not logged in' (exit 1) is refused" || bad "codex vehicle: signed-out accepted (rc=$rc): $out"

# #92: claude --cloud needs a terminal; without tmux the vehicle is unusable up front, so auto skips it.
out="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  unset OSRC_CLOUD_ASSUME_TTY
  have() { case "$1" in tmux) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_vehicle_ok claude
' 2>&1 )"; rc=$?
[ $rc -ne 0 ] && grep -q 'needs a terminal' <<<"$out" \
  && ok "claude vehicle: no tmux -> unusable with a reason" || bad "claude vehicle: no-tmux not refused (rc=$rc): $out"
veh="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  unset OSRC_CLOUD_ASSUME_TTY
  have() { case "$1" in tmux) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_pick_vehicle auto env-order-1
' 2>/dev/null )"
[ "$veh" = "codex" ] && ok "claude vehicle: no tmux -> auto picks codex, not a 30s failed claude launch" || bad "auto picked '$veh' without tmux"
out="$( cd "$WORK" && bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  unset OSRC_CLOUD_ASSUME_TTY
  have() { case "$1" in tmux) return 0 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_vehicle_ok claude
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && ok "claude vehicle: tmux present -> usable" || bad "claude vehicle: tmux present refused: $out"
out="$( cd "$WORK" && OSRC_CLOUD_ASSUME_TTY=1 bash -c '
  . "'"$SRC"'" >/dev/null 2>&1
  have() { case "$1" in tmux) return 1 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
  PATH="'"$STUB"':$PATH" _cloudrun_vehicle_ok claude
' 2>&1 )"; rc=$?
[ $rc -eq 0 ] && ok "claude vehicle: OSRC_CLOUD_ASSUME_TTY=1 skips the terminal check" || bad "assume-tty override ignored: $out"

echo
echo "=== $pass passed, $fail failed ==="
[ $fail -eq 0 ]
