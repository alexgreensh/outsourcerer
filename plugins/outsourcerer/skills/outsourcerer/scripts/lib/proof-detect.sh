# shellcheck shell=bash
# lib/proof-detect.sh -- the check `proof` runs when nothing was configured (no --cmd, no base
# .outsourcerer/verify, no done contract). Called by lib/proof.sh (_osrc_proof_run and the remote READY path).
#
# _osrc_proof_detect reads the repo's files AT a ref (the pinned base when there is one), so a lane cannot
# pick its own check by editing package.json; a diff that edits the detected file needs a reviewer.
# A detected check runs with a timeout: OSRC_PROOF_DETECT_SECS (900) locally, OSRC_CHECK_TIMEOUT (900) for a
# remote lane. Off when OSRC_PROOF_DETECT=0 or `proof run --no-detect`.

# Searched in this order; the first hit wins.
_OSRC_PROOF_DETECT_LOOKED=".outsourcerer.toml [factory] check, package.json scripts.test, a Makefile test target, pytest config (pyproject.toml, pytest.ini, setup.cfg, tox.ini), Cargo.toml, an executable tests/conformance.sh, tests/run.sh, scripts/test.sh or test.sh"

_osrc_pd_has() { git -C "$_PD_WHERE" cat-file -e "$_PD_REF:$1" 2>/dev/null; }
_osrc_pd_cat() { git -C "$_PD_WHERE" show "$_PD_REF:$1" 2>/dev/null; }
_osrc_pd_x() { [ "$(git -C "$_PD_WHERE" ls-tree "$_PD_REF" -- "$1" 2>/dev/null | awk '{print $1; exit}')" = 100755 ]; }
# A detector whose tool is missing here is skipped (and named in the why): a proof that can only fail with
# "command not found" would charge the lane a round for this machine's setup. The profile's check is the
# repo owner's own declaration, so it is taken as written.
_osrc_pd_hit() { # <cmd> <file> <label> [tool-probe]
  if [ -n "${4:-}" ] && ! eval "$4" >/dev/null 2>&1; then _PD_SKIP="$_PD_SKIP; $3 names \`$1\` but it cannot run here ($4 failed)"; return 1; fi
  _PR_DETECT_CMD="$1"; _PR_DETECT_FILE="$2"; _PR_DETECT_FROM="$3"
}

# rc 0 sets _PR_DETECT_CMD, _PR_DETECT_FILE (watched as a check file) and _PR_DETECT_FROM (a label);
# rc 1 sets _PR_DETECT_WHY, which names every file it looked for.
_osrc_proof_detect() { # <git-dir-or-checkout> <ref>
  local _PD_WHERE="$1" _PD_REF="${2:-HEAD}" _PD_SKIP="" tmp v f
  _PR_DETECT_CMD=""; _PR_DETECT_FILE=""; _PR_DETECT_FROM=""; _PR_DETECT_WHY=""
  if [ "${OSRC_PROOF_DETECT:-1}" = 0 ]; then _PR_DETECT_WHY="check detection is off (OSRC_PROOF_DETECT=0 or --no-detect)"; return 1; fi
  git -C "$_PD_WHERE" rev-parse -q --verify "$_PD_REF^{commit}" >/dev/null 2>&1 \
    || { _PR_DETECT_WHY="no commit $_PD_REF to read the repo's files from"; return 1; }
  # The profile goes through the same line reader `plan run` uses (lib/factory-parallel.sh): never sourced.
  if _osrc_pd_has .outsourcerer.toml && declare -F _osrc_fp_profile >/dev/null 2>&1; then
    local _tb="${TMPDIR:-/tmp}"; tmp="$(mktemp "${_tb%/}/osrc-proof-toml.XXXXXX")" && _osrc_pd_cat .outsourcerer.toml > "$tmp"
    v="$(OSRC_FACTORY_PROFILE="$tmp" _osrc_fp_profile | awk -F '\t' '!f && $1 == "factory" && $2 == "check" { print $3; f = 1 }')"
    rm -f "$tmp"
    [ -z "${v//[[:space:]]/}" ] || { _osrc_pd_hit "$v" .outsourcerer.toml ".outsourcerer.toml [factory] check"; return 0; }
  fi
  if _osrc_pd_has package.json; then
    v="$(_osrc_pd_cat package.json | python3 -I -c 'import json,sys
try: t = (json.load(sys.stdin.buffer).get("scripts") or {}).get("test") or ""
except Exception: t = ""
print(t if isinstance(t, str) else "")' 2>/dev/null)"
    case "$v" in
      ''|*"no test specified"*) ;;
      *) f="npm test"
         if _osrc_pd_has pnpm-lock.yaml; then f="pnpm test"; elif _osrc_pd_has yarn.lock; then f="yarn test"
         elif _osrc_pd_has bun.lockb || _osrc_pd_has bun.lock; then f="bun run test"; fi
         _osrc_pd_hit "$f" package.json "package.json scripts.test" "command -v ${f%% *}" && return 0 ;;
    esac
  fi
  for f in GNUmakefile makefile Makefile; do
    _osrc_pd_has "$f" || continue
    if _osrc_pd_cat "$f" | grep -Eq '^test[[:space:]]*::?([^=]|$)'; then _osrc_pd_hit "make test" "$f" "$f test target" "command -v make" && return 0; fi
    break   # make reads only the first of these it finds
  done
  if { _osrc_pd_has pyproject.toml && _osrc_pd_cat pyproject.toml | grep -q pytest && f=pyproject.toml; } \
     || { _osrc_pd_has pytest.ini && f=pytest.ini; } \
     || { _osrc_pd_has setup.cfg && _osrc_pd_cat setup.cfg | grep -q '^\[tool:pytest\]' && f=setup.cfg; } \
     || { _osrc_pd_has tox.ini && _osrc_pd_cat tox.ini | grep -q '^\[pytest\]' && f=tox.ini; }; then
    _osrc_pd_hit "python3 -m pytest -q" "$f" "$f (pytest)" "python3 -c 'import sys; sys.path[:] = [p for p in sys.path if p]; import pytest'" && return 0
  fi
  if _osrc_pd_has Cargo.toml; then _osrc_pd_hit "cargo test" Cargo.toml Cargo.toml "command -v cargo" && return 0; fi
  for f in tests/conformance.sh tests/run.sh scripts/test.sh test.sh; do
    _osrc_pd_x "$f" && { _osrc_pd_hit "./$f" "$f" "$f (executable)"; return 0; }
  done
  _PR_DETECT_WHY="looked for $_OSRC_PROOF_DETECT_LOOKED at ${_PD_REF:0:12}; found none$_PD_SKIP"
  return 1
}

_osrc_proof_detect_note() { # <ref-label> <secs> -> the line shown before a detected check runs
  printf 'proof: no check configured; detected `%s` from %s on %s. Running it (timeout %ss). Opt out: --no-detect or OSRC_PROOF_DETECT=0.\n' \
    "$_PR_DETECT_CMD" "$_PR_DETECT_FROM" "$1" "$2"
}
