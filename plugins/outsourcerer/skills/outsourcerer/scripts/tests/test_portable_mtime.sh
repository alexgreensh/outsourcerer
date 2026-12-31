#!/usr/bin/env bash
# GNU stat -f succeeds with filesystem data, so the GNU file query must run first.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
_OSRC_FACTORY_DIR="$HERE/.."
. "$HERE/../lib/cleanup_guard.sh"
. "$HERE/../lib/cleanup.sh"
. "$HERE/../lib/supervise_watch.sh"
. "$HERE/../lib/hub.sh"
mkdir -p "$OSRC_HOME/fixture" "$OSRC_HOME/hub/projects"
printf test > "$OSRC_HOME/fixture/L1.DONE"
printf '{}\n' > "$OSRC_HOME/hub/projects/example.json"
# The newest file decides, whichever stat the machine has.
TZ=UTC0 touch -t 202001010000 "$OSRC_HOME/fixture/L1.DONE"
TZ=UTC0 touch -t 201901010000 "$OSRC_HOME/fixture"
[ "$(_osrc_path_newest_mtime "$OSRC_HOME/fixture")" = 1577836800 ] || { echo "FAIL: newest time in a folder"; exit 1; }
stat() {
  if [ "$1" = -c ]; then
    [ "$TEST_STAT" = gnu ] || return 1
    printf '12345\n'
  elif [ "$TEST_STAT" = gnu ]; then
    printf 'filesystem statistics\n'
  else
    printf '12345\n'
  fi
}
for TEST_STAT in gnu bsd; do
  case "$(_sv_fp "$OSRC_HOME/fixture/L1.DONE")" in
    L1.DONE:12345:4:*) ;;
    *) echo "FAIL: $TEST_STAT fingerprint"; exit 1 ;;
  esac
  [ -n "$(_osrc_hub_project_mtime example)" ] || { echo "FAIL: $TEST_STAT hub timestamp"; exit 1; }
  echo "PASS: $TEST_STAT watch fingerprint and hub timestamp"
done
unset -f stat
# With a space, GNU stat reads the format as a file name and prints filesystem text for the real file.
if grep -rnE "stat -f +[\"'%]" "$HERE/../lib" "$HERE/../outsourcerer.sh"; then
  echo "FAIL: write stat -f%m without the space: GNU stat then fails cleanly"; exit 1
fi
out="$(stat -f%m "$OSRC_HOME/fixture/L1.DONE" 2>/dev/null)" || [ -z "$out" ] || { echo "FAIL: this stat printed text and failed"; exit 1; }
case "$out" in ''|1577836800) echo "PASS: the BSD form gives a time or nothing here" ;; *) echo "FAIL: got $out"; exit 1 ;; esac
