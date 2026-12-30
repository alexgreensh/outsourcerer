#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_windows_jq_lines.sh: a Windows jq ends lines with CRLF. A finished cloud lane must still read as
# ready, not failed, and no plain `jq` in the engine may keep the carriage return. On Git Bash this runs
# the machine's own jq; elsewhere a stand-in writes the same line ends.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-win-jq.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
export HOME="$TMP/home"; REAL="$(command -v jq)"; mkdir -p "$TMP/home" "$TMP/state/remote" "$TMP/new" "$TMP/old"
# new: CRLF unless -b, like jq 1.6 and later. old: no -b, always CRLF, like jq 1.5.
cat > "$TMP/new/jq" <<EOS
#!/usr/bin/env bash
case "\${1:-}" in -b) shift; exec "$REAL" "\$@" ;; -bn) shift; exec "$REAL" -n "\$@" ;; esac
"$REAL" "\$@" | sed \$'s/\$/\\r/'; exit "\${PIPESTATUS[0]}"
EOS
cat > "$TMP/old/jq" <<EOS
#!/usr/bin/env bash
case "\${1:-}" in -b*) echo "Unknown arguments" >&2; exit 2 ;; esac
"$REAL" "\$@" | sed \$'s/\$/\\r/'; exit "\${PIPESTATUS[0]}"
EOS
chmod +x "$TMP/new/jq" "$TMP/old/jq"
printf '%s\n' '{"id":"lane1","branch":"cloud/lane1","head":"abc1234","head_ready":true,"result_rc":"","created_ts":1,"last_push_ts":1}' > "$TMP/state/remote/lane1.json"
sed 's/"result_rc":""/"result_rc":"3"/; s/lane1/lane2/g' "$TMP/state/remote/lane1.json" > "$TMP/state/remote/lane2.json"
cat > "$TMP/probe.sh" <<'EOS'
export OSRC_SOURCED=1; . "$1" >/dev/null 2>&1
echo "state1=$(osrc_remote_state lane1)"; echo "state2=$(osrc_remote_state lane2)"
IFS= read -r l < <(jq -r .id "$OSRC_HOME/remote/lane1.json"); echo "raw=${#l}"
_osrc_remote_rec_set ""
while IFS= read -r l; do _osrc_remote_rec_set "${l#*$'\037'}"; echo "batch=$(_osrc_remote_state_rec lane1)"; done \
  < <(jq -r "$_OSRC_RR_DEF input_filename + \"\\u001f\" + ($_OSRC_RR_ROW)" "$OSRC_HOME/remote/lane1.json")
jq -e .none "$OSRC_HOME/remote/lane1.json" >/dev/null; echo "none=$?"
jq '.[' "$OSRC_HOME/remote/lane1.json" >/dev/null 2>&1; r=$?; [ "$r" -gt 1 ] && echo "broken=fails"
echo "nested=$(bash -c '. "$1"; jq -r .id "$2"' _ "$(dirname "$1")/lib/jq-text.sh" "$OSRC_HOME/remote/lane1.json" | od -An -c | tr -d ' \n')"
EOS
check() { # <label> <PATH prefix> [OSTYPE]
  local out want
  out="$(env -u _OSRC_JQ_LF -u OSRC_SOURCED HOME="$TMP/home" OSRC_HOME="$TMP/state" OSRC_HEARTBEAT_DISABLED=1 PATH="$2$PATH" \
    bash -c 'OSTYPE="${3:-$OSTYPE}"; export OSTYPE; . "$1" "$2"' _ "$TMP/probe.sh" "$SRC" "${3:-}" 2>&1)"
  for want in state1=ready state2=failed raw=5 batch=ready none=1 broken=fails 'nested=lane1\n'; do
    grep -qxF -- "$want" <<<"$out" && ok "$1: $want" || bad "$1: no $want in: $(tr '\n' ' ' <<<"$out")"
  done
}
case "${OSTYPE:-}" in
  msys*|cygwin*|win32*) check "this Windows jq" "" ;;
  *) check "jq with -b" "$TMP/new:" msys; check "jq without -b" "$TMP/old:" msys; check "this machine's jq" ""
     out="$(OSRC_SOURCED=1 bash -c '. "$1" >/dev/null 2>&1; declare -F jq || echo plain' _ "$SRC")"
     [ "$out" = plain ] && ok "other systems run jq itself" || bad "jq is wrapped outside Windows" ;;
esac
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
