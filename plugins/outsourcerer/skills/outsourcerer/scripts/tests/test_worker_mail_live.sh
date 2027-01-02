#!/bin/bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# A real background job, launched the normal way, sees its mail. The worker's environment is whatever
# the launcher gives it: setting a variable here by hand once hid that real workers never got it.
set -uo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)/outsourcerer.sh"
TMP="$(mktemp -d "${TMPDIR%/}/test-mail-live.XXXXXX")"; trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home/.local/bin" "$TMP/work/sub" "$TMP/home/.outsourcerer/disk-policy" "$TMP/home/.outsourcerer/msgs" "$TMP/wtmp"
# Its own HOME: the product puts $HOME/.local/bin first, so a fake anywhere else loses to the real CLI.
export HOME="$TMP/home" T="$TMP" SRC OSRC_CLOUD_ACK=1
# The state folder is the default one, as for most people. A Gemini worker gets a stand-in HOME and must still find it.
unset OSRC_JOB_DIR OSRC_WORKER_ID OSRC_HOME
STATE="$HOME/.outsourcerer"; export STATE
printf 'OSRC_DISK_MIN_GB=0\nOSRC_DISK_PAUSE_GB=0\n' > "$STATE/disk-policy/settings"
printf '#!/bin/sh\nexit 1\n' > "$TMP/no-ps"; chmod +x "$TMP/no-ps"
fail=0; ok(){ echo "PASS: $1"; }; bad(){ echo "FAIL: $1"; fail=1; }
cat > "$HOME/.local/bin/agy" <<'A'
#!/bin/bash
case "$*" in *MAIL-JOB*) ;; *) echo 'OSRC::DONE fixture'; exit 0 ;; esac
env | grep '^OSRC_JOB_DIR=' > "$T/leak"
i=0; while [ ! -e "$T/sent" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i+1)); done
osrc() { bash "$SRC" --version; }   # any command a worker might run
osrc > "$T/open.out" 2> "$T/open"
osrc > /dev/null 2> "$T/again"
# A detached helper keeps the worker's environment, not its place in the process tree.
rm -f "$STATE/msgs/$OSRC_WORKER_ID.shown"
( ( sleep 1; osrc > /dev/null 2> "$T/detached"; touch "$T/detached.done" ) & )
i=0; while [ ! -e "$T/detached.done" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i+1)); done
# Sealed like the Codex sandbox: no process list, and a mailbox that is read-only.
rm -f "$STATE/msgs/$OSRC_WORKER_ID.shown"; chmod 500 "$STATE/msgs"
mkdir -p "$HOME/.local/bin"; cp "$T/no-ps" "$HOME/.local/bin/ps"
export TMPDIR="$T/wtmp"
( cd / && osrc > /dev/null 2> "$T/elsewhere" )
( cd "$T/work/sub" && osrc > /dev/null 2> "$T/sealed"; osrc > /dev/null 2> "$T/sealed-again" )
chmod 700 "$STATE/msgs"; rm -f "$HOME/.local/bin/ps"
touch "$T/finished"
echo 'OSRC::DONE fixture'
A
chmod +x "$HOME/.local/bin/agy"
id="$( cd "$TMP/work" && OSRC_POLL=1 bash "$SRC" --provider gemini bg --spend-ok run 'MAIL-JOB' 2>"$TMP/err" | awk 'NF==1 && /^[0-9]+-[0-9]+-/ {print; exit}')"
[ -n "$id" ] || { bad "no job: $(tail -2 "$TMP/err")"; exit 1; }
printf '{"id":1,"from":"beta","to":"%s","ts":1,"text":"schema changed"}\n' "$id" > "$STATE/msgs/$id.jsonl"; touch "$TMP/sent"
i=0; while [ ! -e "$TMP/finished" ] && [ "$i" -lt 900 ]; do sleep 0.1; i=$((i+1)); done
[ -e "$TMP/finished" ] && ok "the worker ran" || { bad "the worker never finished: $(tail -3 "$STATE/jobs/$id/out.log")"; exit 1; }
has() { grep -q 'schema changed' "$TMP/$1"; }
has open && ok "a real worker sees its mail" || bad "a real worker saw nothing: $(head -2 "$TMP/open")"
has open.out && bad "mail reached stdout" || ok "stdout stays clean"
has again && bad "shown twice in ten minutes" || ok "shown once in ten minutes"
[ ! -s "$TMP/leak" ] && ok "the private job folder variable stays private" || bad "the worker got OSRC_JOB_DIR"
[ -e "$TMP/detached.done" ] && ! has detached && ok "a detached helper sees nothing" || bad "a detached helper saw the worker's mail"
has elsewhere && bad "sealed, outside its own folder, mail still showed" || ok "sealed, outside its own folder: nothing"
has sealed && ok "a sealed worker sees its mail" || bad "a sealed worker saw nothing: $(head -2 "$TMP/sealed")"
has sealed-again && bad "sealed: shown twice" || ok "sealed: shown once in ten minutes"
# Every engine has its own launch path, and one of them once dropped the worker's name.
cat > "$HOME/.local/bin/codex" <<'C'
#!/bin/bash
case "$1" in exec|-*) ;; *) exit 0 ;; esac
case " $* " in *' --help '*|*' --version '*) exit 0 ;; esac
env | grep '^OSRC_JOB_DIR=' > "$T/codex-leak"
i=0; while [ ! -e "$T/codex-sent" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i+1)); done
bash "$SRC" --version > /dev/null 2> "$T/codex-mail"
touch "$T/codex-finished"
echo 'OSRC::DONE fixture'
C
chmod +x "$HOME/.local/bin/codex"
id="$( cd "$TMP/work" && OSRC_POLL=1 bash "$SRC" --provider codex-native bg --spend-ok run -m sol 'MAIL-JOB' 2>"$TMP/err" | awk 'NF==1 && /^[0-9]+-[0-9]+-/ {print; exit}')"
[ -n "$id" ] || { bad "no codex job: $(tail -2 "$TMP/err")"; exit 1; }
printf '{"id":1,"from":"beta","to":"%s","ts":1,"text":"schema changed"}\n' "$id" > "$STATE/msgs/$id.jsonl"; touch "$TMP/codex-sent"
i=0; while [ ! -e "$TMP/codex-finished" ] && [ "$i" -lt 900 ]; do sleep 0.1; i=$((i+1)); done
[ -e "$TMP/codex-finished" ] && has codex-mail && ok "a Codex worker sees its mail" || bad "a Codex worker saw nothing: $(head -2 "$TMP/codex-mail") $(tail -3 "$STATE/jobs/$id/out.log")"
[ ! -s "$TMP/codex-leak" ] && ok "a Codex worker's job folder variable stays private" || bad "a Codex worker got OSRC_JOB_DIR"
exit "$fail"
