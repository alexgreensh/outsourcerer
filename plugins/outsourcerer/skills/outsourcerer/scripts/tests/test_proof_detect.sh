#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_proof_detect.sh -- lib/proof-detect.sh: `proof run` finds the repo's check when none was configured.
# One fixture repo per detector, plus "none", opt-out, timeout, base-not-lane, and the remote READY path.
# Local git repos only, no network, no tmux, no model. Tool stubs (pnpm, yarn, cargo) stand in only for
# WHICH command is picked; every proof that claims a pass actually runs its command.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/.test-proof-detect.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

export OSRC_HOME="$TMP/state" HOME="$TMP/home" CLAUDE_CODE_SESSION_ID="sess-test-pd"
mkdir -p "$OSRC_HOME" "$HOME"
export OSRC_SELF=osrc OSRC_TIME_UNIT=1 OSRC_REMOTE_POLL_SECS=0 OSRC_PROOF_NO_SEND=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset OSRC_PROOF_DETECT OSRC_PROOF_DETECT_SECS
OSRC_SOURCED=1; export OSRC_SOURCED; set --; . "$SRC" >/dev/null 2>&1
for fn in cmd_proof _osrc_proof_detect _osrc_proof_detect_note cmd_lane; do
  type -t "$fn" >/dev/null || { echo "FAIL: $fn not loaded"; exit 1; }
done
ok "lib/proof-detect.sh loads with the engine"
P() { ( cmd_proof "$@" ); }   # die exits the subshell, never the test

STUB="$TMP/stub"; mkdir -p "$STUB"
for t in pnpm yarn cargo; do printf '#!/bin/sh\necho "stub %s: 1 passed"\n' "$t" > "$STUB/$t"; chmod +x "$STUB/$t"; done

# mkrepo <name> <setup-shell>: main carries the fixture, branch work has one ordinary commit on top.
mkrepo() {
  local r="$TMP/$1"; mkdir -p "$r"
  ( cd "$r" && git init -q -b main && echo a > a.txt && eval "$2" && git add -A && git commit -q -m base \
    && git checkout -q -b work && echo b > b.txt && git add -A && git commit -q -m work ) || echo "FIXTURE FAILED: $1" >&2
  printf '%s' "$r"
}
detect() { _osrc_proof_detect "$1" "${2:-main}"; }

echo "=== each detector, in its fixture repo ==="
R="$(mkrepo toml 'printf "[factory]\ncheck = '"'"'echo \"3 passed, 0 failed\"'"'"'\n" > .outsourcerer.toml; printf "{\"scripts\":{\"test\":\"echo npm\"}}" > package.json; printf "test:\n\techo make\n" > Makefile')"
detect "$R" && [ "$_PR_DETECT_CMD|$_PR_DETECT_FILE" = 'echo "3 passed, 0 failed"|.outsourcerer.toml' ] \
  && ok ".outsourcerer.toml [factory] check wins over package.json and Makefile" || bad "toml: [$_PR_DETECT_CMD|$_PR_DETECT_FILE] $_PR_DETECT_WHY"
R="$(mkrepo npm 'printf "{\"scripts\":{\"test\":\"echo 2 passed\"}}" > package.json; printf "test:\n\techo make\n" > Makefile')"
detect "$R" && [ "$_PR_DETECT_CMD|$_PR_DETECT_FROM" = "npm test|package.json scripts.test" ] && ok "package.json scripts.test -> npm test (before the Makefile)" || bad "npm: [$_PR_DETECT_CMD] $_PR_DETECT_WHY"
R="$(mkrepo pnpm 'printf "{\"scripts\":{\"test\":\"x\"}}" > package.json; : > pnpm-lock.yaml')"
( PATH="$STUB:$PATH"; detect "$R" && [ "$_PR_DETECT_CMD" = "pnpm test" ] ) && ok "a pnpm lockfile picks pnpm test" || bad "pnpm"
R="$(mkrepo yarn 'printf "{\"scripts\":{\"test\":\"x\"}}" > package.json; : > yarn.lock')"
( PATH="$STUB:$PATH"; detect "$R" && [ "$_PR_DETECT_CMD" = "yarn test" ] ) && ok "a yarn lockfile picks yarn test" || bad "yarn"
R="$(mkrepo npmstub 'printf "{\"scripts\":{\"test\":\"echo \\\"Error: no test specified\\\" && exit 1\"}}" > package.json')"
! detect "$R" && grep -q 'looked for .outsourcerer.toml' <<<"$_PR_DETECT_WHY" && ok "npm init's 'no test specified' stub is not a check" || bad "npm stub detected: $_PR_DETECT_CMD"
R="$(mkrepo make 'printf "CC = cc\ntest: build\n\techo \"4 passed, 0 failed\"\nbuild:\n\t@true\n" > Makefile')"
detect "$R" && [ "$_PR_DETECT_CMD|$_PR_DETECT_FILE" = "make test|Makefile" ] && ok "Makefile test: target -> make test" || bad "make: [$_PR_DETECT_CMD] $_PR_DETECT_WHY"
R="$(mkrepo makenotest 'printf "test_dir = x\nbuild:\n\t@true\n" > Makefile')"
! detect "$R" && ok "a Makefile without a test target (only a test_dir variable) is not a check" || bad "makenotest: $_PR_DETECT_CMD"
for f in "pyproject.toml|printf \"[tool.pytest.ini_options]\naddopts = \\\"-q\\\"\n\" > pyproject.toml" "pytest.ini|printf \"[pytest]\n\" > pytest.ini" \
         "setup.cfg|printf \"[tool:pytest]\n\" > setup.cfg" "tox.ini|printf \"[pytest]\n\" > tox.ini"; do
  n="${f%%|*}"; R="$(mkrepo "py-$n" "${f#*|}")"
  if python3 -c 'import sys; sys.path[:] = [p for p in sys.path if p]; import pytest' >/dev/null 2>&1; then
    detect "$R" && [ "$_PR_DETECT_CMD|$_PR_DETECT_FILE" = "python3 -m pytest -q|$n" ] && ok "$n -> python3 -m pytest -q" || bad "$n: [$_PR_DETECT_CMD] $_PR_DETECT_WHY"
  else
    ! detect "$R" && grep -q "$n (pytest) names \`python3 -m pytest -q\` but it cannot run here" <<<"$_PR_DETECT_WHY" \
      && ok "$n names pytest, which is not installed here: skipped, and the why says so" || bad "$n without pytest: [$_PR_DETECT_CMD] $_PR_DETECT_WHY"
  fi
done
R="$(mkrepo cargo 'printf "[package]\nname = \"x\"\n" > Cargo.toml')"
( PATH="$STUB:$PATH"; detect "$R" && [ "$_PR_DETECT_CMD" = "cargo test" ] ) && ok "Cargo.toml -> cargo test" || bad "cargo"
if PATH=/usr/bin:/bin command -v cargo >/dev/null 2>&1; then echo "SKIP: cargo is in /usr/bin here; the missing-tool case is not exercised"
else
  ( PATH=/usr/bin:/bin; ! detect "$R" && grep -q 'Cargo.toml names `cargo test` but it cannot run here' <<<"$_PR_DETECT_WHY" ) \
    && ok "Cargo.toml without cargo installed: skipped (no round charged for a missing tool), the why says so" || bad "cargo missing"
fi
R="$(mkrepo runner 'mkdir tests && printf "#!/bin/sh\necho \"conformance: 6 passed, 0 failed\"\n" > tests/conformance.sh && chmod +x tests/conformance.sh')"
detect "$R" && [ "$_PR_DETECT_CMD" = "./tests/conformance.sh" ] && ok "an executable tests/conformance.sh -> ./tests/conformance.sh" || bad "runner: [$_PR_DETECT_CMD] $_PR_DETECT_WHY"
R="$(mkrepo runnerx 'mkdir tests && printf "echo hi\n" > tests/conformance.sh')"
! detect "$R" && ok "a tests/conformance.sh that is not executable is not declared as a runner" || bad "runnerx: $_PR_DETECT_CMD"

echo "=== proof run runs the detected check: shown first, bounded, recorded ==="
R="$TMP/make"
out="$(P run --lane dmake --dir "$R" --base main 2>&1)"; rc=$?; PF="$OSRC_HOME/proof/dmake/proof.json"
[ "$rc" = 0 ] && [ "$(jq -r '.method + "|" + .source + "|" + .commands[0].cmd + "|" + .stamp' "$PF")" = "tests|detected:Makefile|make test|proved: 4 pass, 0 fail" ] \
  && ok "no checks configured + a Makefile: proof run runs make test and proves 4 pass" || bad "dmake rc=$rc $(jq -c '{method,source,stamp,commands}' "$PF" 2>&1) [$out]"
l1="$(grep -n 'detected `make test` from Makefile test target on base' <<<"$out" | cut -d: -f1)"; l2="$(grep -n 'dmake @ ' <<<"$out" | cut -d: -f1)"
[ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] && grep -q 'timeout 900s' <<<"$out" && grep -q 'Opt out: --no-detect' <<<"$out" \
  && ok "the detected command, its timeout and the opt-out are shown before the result" || bad "notice: [$out]"
P run --lane dtoml --dir "$TMP/toml" --base main >/dev/null 2>&1
[ "$(jq -r '.source + "|" + .stamp' "$OSRC_HOME/proof/dtoml/proof.json")" = "detected:.outsourcerer.toml|proved: 3 pass, 0 fail" ] \
  && ok "the profile's [factory] check runs as the proof" || bad "dtoml: $(jq -c . "$OSRC_HOME/proof/dtoml/proof.json")"
P run --lane drun --dir "$TMP/runner" --base main >/dev/null 2>&1
[ "$(jq -r .stamp "$OSRC_HOME/proof/drun/proof.json")" = "proved: 6 pass, 0 fail" ] && ok "the runner script runs as the proof" || bad "drun: $(jq -c . "$OSRC_HOME/proof/drun/proof.json")"

echo "=== a configured check is never replaced; --cmd is never joined by a guess ==="
P run --lane dcmd --dir "$TMP/make" --base main --cmd 'echo "1 passed"' >/dev/null 2>&1
[ "$(jq -r '([.commands[].cmd] | join(",")) + "|" + .source' "$OSRC_HOME/proof/dcmd/proof.json")" = 'echo "1 passed"|cmd' ] \
  && ok "--cmd given: only --cmd runs, nothing detected" || bad "dcmd: $(jq -c '{source,commands}' "$OSRC_HOME/proof/dcmd/proof.json")"

echo "=== the timeout bounds a detected check ==="
R="$(mkrepo slow 'printf "[factory]\ncheck = \"sleep 20\"\n" > .outsourcerer.toml')"
out="$( OSRC_PROOF_DETECT_SECS=2 P run --lane dslow --dir "$R" --base main 2>&1)"; rc=$?
# The command's own seconds, not the wall clock: guards and sourcing are slow on a loaded machine.
[ "$rc" = 1 ] && [ "$(jq -r '.commands[0].exit, (.commands[0].secs < 20)' "$OSRC_HOME/proof/dslow/proof.json" | tr '\n' ' ')" = "124 true " ] && grep -q 'timeout 2s' <<<"$out" \
  && ok "OSRC_PROOF_DETECT_SECS=2: a hanging detected check (sleep 20) is killed early (exit 124) and the proof fails" || bad "dslow rc=$rc $(jq -c .commands "$OSRC_HOME/proof/dslow/proof.json" 2>&1)"

echo "=== opt out, and none ==="
out="$(P run --lane doff --dir "$TMP/make" --base main --no-detect 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'detection is off' <<<"$out" && [ ! -f "$OSRC_HOME/proof/doff/proof.json" ] && ok "--no-detect: nothing runs, refuses as before and says detection is off" || bad "doff rc=$rc [$out]"
out="$(OSRC_PROOF_DETECT=0 P run --lane doff2 --dir "$TMP/make" --base main 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'detection is off' <<<"$out" && ok "OSRC_PROOF_DETECT=0 opts out the same way" || bad "doff2 rc=$rc [$out]"
R="$(mkrepo none 'echo readme > README.md')"
out="$(P run --lane dnone --dir "$R" --base main 2>&1)"; rc=$?
[ "$rc" != 0 ] && grep -q 'no check detected: looked for .outsourcerer.toml \[factory\] check, package.json scripts.test, a Makefile test target' <<<"$out" \
  && grep -q -- '--method none --reason' <<<"$out" && ok "nothing to detect: refuses, names every file it looked for and the ways out" || bad "dnone rc=$rc [$out]"
P run --lane dnone --dir "$R" --base main --method none --reason "docs only" >/dev/null 2>&1
[ "$(jq -r .stamp "$OSRC_HOME/proof/dnone/proof.json")" = "unverified: docs only" ] && ok "--method none still records an honest unverified proof" || bad "dnone none"

echo "=== the check comes from the base; a lane edit to its file needs a reviewer ==="
R="$TMP/make"
( cd "$R" && printf '{"scripts":{"test":"echo 999 passed"}}' > package.json && git add -A && git commit -q -m "lane adds package.json" )
P run --lane dbase --dir "$R" --base main >/dev/null 2>&1
[ "$(jq -r '.commands[0].cmd + "|" + (.checks_changed|tostring)' "$OSRC_HOME/proof/dbase/proof.json")" = "make test|false" ] \
  && ok "a package.json added on the lane branch does not change the check (base has only the Makefile)" || bad "dbase: $(jq -c . "$OSRC_HOME/proof/dbase/proof.json")"
( cd "$R" && printf 'test:\n\techo "999 passed"\n' > Makefile && git commit -qam "lane rewrites the test target" )
P run --lane dbase2 --dir "$R" --base main >/dev/null 2>&1
[ "$(jq -r '(.checks_changed|tostring) + "|" + (.reviewer_required|tostring) + "|" + .check_file_changed' "$OSRC_HOME/proof/dbase2/proof.json")" = "true|true|Makefile" ] \
  && grep -q 'reviewer must look (the diff edits Makefile)' <<<"$(jq -r .stamp "$OSRC_HOME/proof/dbase2/proof.json")" \
  && ok "the lane edits the Makefile that names the check: checks_changed, reviewer required, the stamp says which file" || bad "dbase2: $(jq -c . "$OSRC_HOME/proof/dbase2/proof.json")"

echo "=== remote READY: a detected check runs instead of an unverified stamp ==="
REMOTE="$TMP/remote.git"; WORK="$TMP/work"
git init -q --bare "$REMOTE"; git clone -q "$REMOTE" "$WORK" 2>/dev/null
( cd "$WORK" && git checkout -q -b main && printf 'test:\n\techo "5 passed, 0 failed"\n' > Makefile && git add -A && git commit -q -m base && git push -q origin main )
pushr() { ( cd "$WORK" && { git checkout -q "$1" 2>/dev/null || git checkout -q -b "$1" main; } && echo "$RANDOM" > "c.$RANDOM" && git add -A && git commit -q -m "$2" && git push -q origin "$1" 2>/dev/null && git rev-parse HEAD ); }
cmd_lane add rd1 --branch cloud/rd1 --repo "$REMOTE" >/dev/null
h="$(pushr cloud/rd1 "feature READY")"; cmd_lane poll rd1 >/dev/null
for i in $(seq 1 600); do [ -s "$OSRC_HOME/remote/rd1-${h:0:7}.rc" ] && break; sleep 0.5; done
cmd_lane poll rd1 >/dev/null
[ "$(jq -r '.method + "|" + .source + "|" + .stamp + "|" + .head' "$OSRC_HOME/proof/rd1/proof.json" 2>/dev/null)" = "tests|detected:Makefile|proved: 5 pass, 0 fail|$h" ] \
  && ok "a cloud lane with no check configured is proved by the base's make test" || bad "rd1: $(cat "$OSRC_HOME/proof/rd1/proof.json" 2>&1) lane: $(jq -c . "$OSRC_HOME/remote/rd1.json" 2>&1) log: $(cat "$OSRC_HOME/remote/rd1-${h:0:7}.check.log" 2>&1)"
grep -q 'detected `make test` from Makefile test target on base' "$OSRC_HOME/remote/rd1-${h:0:7}.check.log" 2>/dev/null \
  && ok "the check log shows the detected command before its output" || bad "rd1 log: $(cat "$OSRC_HOME/remote/rd1-${h:0:7}.check.log" 2>&1)"
[ -f "$OSRC_HOME/review/items/rd1-${h:0:7}.json" ] && ok "the proved READY is queued for review" || bad "rd1 not queued"
( cd "$WORK" && git checkout -q main && git rm -q Makefile && git commit -q -m "no checks" && git push -q origin main )
cmd_lane add rd2 --branch cloud/rd2 --repo "$REMOTE" >/dev/null
h="$(pushr cloud/rd2 "READY")"; cmd_lane poll rd2 >/dev/null
[ "$(jq -r .method "$OSRC_HOME/proof/rd2/proof.json" 2>/dev/null)" = none ] \
  && grep -q '^unverified: no check configured: .*looked for .outsourcerer.toml \[factory\] check' <<<"$(jq -r .stamp "$OSRC_HOME/proof/rd2/proof.json")" \
  && ok "nothing to detect on the base: method none, and the stamp says which files it looked for" || bad "rd2: $(cat "$OSRC_HOME/proof/rd2/proof.json" 2>&1)"

echo
echo "test_proof_detect: $pass passed, $fail failed"
[ "$fail" = 0 ]
