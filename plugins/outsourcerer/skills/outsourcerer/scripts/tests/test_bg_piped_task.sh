#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# `bg ... -` hands the worker the piped text, and refuses when nothing is piped. A bare dash never reaches a worker.
set -uo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)/outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/test-bg-piped.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home/.local/bin" "$TMP/work" "$TMP/state/disk-policy"; git -C "$TMP/work" init -q
# Its own HOME: the product puts $HOME/.local/bin first, so a fake anywhere else loses to the real CLI.
export HOME="$TMP/home" OSRC_HOME="$TMP/state" GOT="$TMP/got" OSRC_CLOUD_ACK=1
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$OSRC_HOME/disk-policy/settings"
fail=0; ok(){ echo "PASS: $1"; }; bad(){ echo "FAIL: $1"; fail=1; }
cat > "$HOME/.local/bin/agy" <<'A'
#!/bin/bash
for a in "$@"; do case "$a" in *BRIEF-LINE*) printf '%s\n' "$a" > "$GOT" ;; esac; done
echo 'OSRC::DONE fixture'
A
chmod +x "$HOME/.local/bin/agy"
launch() { ( cd "$TMP/work" && OSRC_POLL=1 bash "$SRC" --provider gemini bg --spend-ok run - 2>"$TMP/err" ); }

id="$(printf 'BRIEF-LINE one\nit has "quotes", $HOME and `ticks`\n' | launch | awk 'NF==1 && /^[0-9]+-[0-9]+-/ {print; exit}')"
if [ -n "$id" ]; then ok "a piped brief starts a job"; else bad "no job: $(tail -2 "$TMP/err")"; fi
i=0; while [ ! -s "$GOT" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i+1)); done
grep -qF 'it has "quotes", $HOME and `ticks`' "$GOT" 2>/dev/null && ok "the worker gets every line, unchanged" || bad "the worker did not get the brief"

before="$(ls "$OSRC_HOME/jobs" 2>/dev/null | wc -l)"
launch </dev/null >/dev/null; rc=$?
[ "$rc" != 0 ] && grep -q 'nothing was there' "$TMP/err" && ok "an empty pipe is refused" || bad "an empty pipe gave rc=$rc"
[ "$(ls "$OSRC_HOME/jobs" | wc -l)" = "$before" ] && ok "and no job is left behind" || bad "a refused launch left a job"

# Where a dash is the task, and where it is not. The next line on stdin must still be there when it is not.
seen() { # <name> <expected> <args...>: what the worker would get, as [arg] [arg], then what is left on stdin
  local name="$1" want="$2" got; shift 2
  got="$(printf '%s\n' "${IN:-TEXT}" | bash -c 'src="$1"; shift; args=("$@"); set --; OSRC_SOURCED=1; . "$src" >/dev/null 2>&1; set +eu
    _osrc_spend_next_build() { shift; printf "[%s] " "$@"; printf "left=%s" "$(cat)"; exit 0; }
    cmd_bg "${args[@]}"' _ "$SRC" "$@" 2>/dev/null)"
  [ "$got" = "$want" ] && ok "$name" || bad "$name: $got"
}
seen "a provider after the dash" "[run] [TEXT] left=" run - --provider gemini
seen "a provider after the dash, with an equals sign" "[run] [TEXT] left=" run - --provider=gemini
seen "no verb" "[run] [TEXT] left=" -
seen "a flag before the dash" "[run] [-m] [x] [TEXT] left=" run -m x -
seen "a dash as a flag's value is not the task" "[run] [task] [-m] [-] left=TEXT" run task -m -
seen "a dash after -- stays" "[run] [--] [-] left=TEXT" run -- -
seen "a dash among other words stays" "[run] [fix] [-] left=TEXT" run fix -
IN='--provider=x is the topic' seen "a text that looks like a flag stays text" "[run] [
--provider=x is the topic] left=" run -
IN='$100 budget' seen "a text that starts with a dollar sign" "[run] [\$100 budget] left=" -
export _OSRC_ARG_MAX=10; printf 'longer than ten bytes' | launch >/dev/null; rc=$?; unset _OSRC_ARG_MAX
[ "$rc" != 0 ] && grep -q 'longer than 10 bytes' "$TMP/err" && ok "a text over the limit says so" || bad "too long gave rc=$rc"
exit "$fail"
