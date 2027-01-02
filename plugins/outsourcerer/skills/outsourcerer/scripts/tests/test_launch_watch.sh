#!/bin/bash
# A launch that is slow before its job has a record says so, and nothing else changes.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SRC="$HERE/../outsourcerer.sh"
W="$(mktemp -d "${TMPDIR%/}/osrc-launch.XXXXXX")" || exit 1
export HOME="$W/home"; export OSRC_HOME="$W/state"; mkdir -p "$HOME" "$OSRC_HOME/jobs"
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); printf 'PASS: %s\n' "$1"; }
bad() { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }
# A hung case must fail, and Bash puts off every signal but KILL while it reads a command's output.
cat > "$W/bound.py" <<'P'
import subprocess, sys
try: sys.exit(subprocess.call(sys.argv[1:], timeout=30))
except subprocess.TimeoutExpired: sys.exit("hung for 30s")
P
# <name> <seconds before warning> <script>: runs with the product loaded, output in $W/<name>.out and .err
go() {
  mkdir -p "$W/$1/jobs"
  OSRC_HOME="$W/$1" OSRC_LAUNCH_WARN_SECS="$2" OSRC_SOURCED=1 python3 -I "$W/bound.py" "${BASH:-/bin/bash}" -c '. "$0" >/dev/null 2>&1; set +e
    files() { ls -A "$OSRC_HOME" | grep -c "^\.launch\."; }; '"$3" "$SRC" >"$W/$1.out" 2>"$W/$1.err"
}
said() { grep -c 'Still starting after' "$W/$1.err"; }
has() { grep -q "$2" "$W/$1.out"; }
# A command that fails at once, run by a parent that reads all output before it collects the exit.
cat > "$W/reader.py" <<'P'
import subprocess, sys
r = subprocess.run(sys.argv[1:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
print("rc=%d" % r.returncode)
P
STUBS='_osrc_disk_gate() { :; }; cmd_gc() { :; }; _owner_record() { :; }; _cap_bind() { return 1; }; _osrc_spend_marker_write() { :; };'

# The cases do not share state, so they run at the same time.
go slow 1 '_osrc_disk_gate() { sleep 4; }; _mkdir_claim() { return 1; }; x="$(_bg_launch run "secret words")"; echo "rc=$? out=[$x]"' &
go recorded 2 "$STUBS"' _osrc_pin_internal_args() { files >&2; sleep 4; }; _mkdir_private() { mkdir -p "$1"; }
  _osrc_created_record() { echo "before=$(files)" >&2; }; x="$(_bg_launch run task)"; echo "rc=$?"' &
go failed 1 '_osrc_disk_gate() { echo "during=$(files)" >&2; die no; }; x="$(_bg_launch run task 2>&1)"; echo "rc=$? $x"; sleep 3; echo "after=$(files)"' &
go twice 1 '_launch_watch_start; a=$_OSRC_LAUNCH_WATCH; _launch_watch_stop; OSRC_LAUNCH_WARN_SECS=30; _launch_watch_start
  [ "$a" != "$_OSRC_LAUNCH_WATCH" ] && echo "on=$(files)"; sleep 3' &
go off 0 '_launch_watch_start; echo "on=$(files)"; sleep 2' &
go waits 30 '_launch_watch_start; wait; echo "on=$(files)"' &
go reader 30 '
  python3 -I "$OSRC_HOME/../reader.py" "${BASH:-/bin/bash}" -c ". \"\$0\" >/dev/null 2>&1; _launch_watch_start; ls -A \"\$OSRC_HOME\" | grep -c launch > \"\$OSRC_HOME/seen\"; exit 3" "$0"
  echo "on=$(cat "$OSRC_HOME/seen")"; sleep 1; echo "after=$(files)"' &
go blind 1 '_launch_watch_state() { :; }; _launch_watch_start; echo "on=$(files)"; sleep 2' &
go plan 1 'plan=p tid=t; eval "$(grep "_launch_watch_start 2>&6" "$(dirname "$0")/lib/factory-parallel.sh" | sed "s/^ */hit() { /; s/$/; }/")"
  _task_dispatch() { sleep 3; echo kept; echo note >&2; return 4; }; hit; echo "rc=$rc out=[$(echo $out)]"' &
go unset 1 'set -u; unset OSRC_HOME; _launch_watch_start; echo "rc=$?"' &
go real 1 '_osrc_hub_daily_hint() { sleep 3; }; cmd_bg() { echo ran; }; eval "$(grep "^ *bg) *_launch" "$0" | sed "s/^ *bg)/hit() {/; s/;;.*/; }/")"; hit' &
wait

[ "$(said slow)" = 1 ] && ok "a slow launch warns once" || bad "slow launch: $(cat "$W/slow.err")"
has slow '^rc=1 out=\[\]$' && ok "the launch keeps its own result and output" || bad "result changed: $(cat "$W/slow.out")"
if grep -q 'secret words' "$W/slow.err"; then bad "the task text leaked"; else ok "the warning leaves the task text out"; fi
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ;; *)
  grep -q 'It is waiting for sleep\.' "$W/slow.err" && ok "the warning names what it waits for" || bad "no name: $(cat "$W/slow.err")" ;; esac
[ "$(said recorded)" = 0 ] && has recorded '^rc=1' && grep -q '^before=1' "$W/recorded.err" && grep -qx 0 "$W/recorded.err" \
  && ok "the record ends the watch while the launcher still works" || bad "recorded job: $(cat "$W/recorded.out" "$W/recorded.err")"
[ "$(said failed)" = 0 ] && grep -q 'during=1' "$W/failed.out" && has failed '^after=0' \
  && ok "a failed launch ends its watch although the command goes on" || bad "failed launch: $(cat "$W/failed.out" "$W/failed.err")"
[ "$(said twice)" = 0 ] && has twice '^on=1' && ok "a second launch does not wake the first watch" || bad "two launches: $(cat "$W/twice.out" "$W/twice.err")"
[ "$(said off)" = 0 ] && has off '^on=0' && ok "0 turns it off" || bad "0 still watches"
has waits '^on=1' && ok "a plain wait does not wait for the watch" || bad "wait: $(cat "$W/waits.out")"
has reader '^rc=3' && has reader '^on=1' && has reader '^after=0' && ok "a parent that reads all output first is not held up" || bad "reader: $(cat "$W/reader.out" "$W/reader.err")"
[ "$(said blind)" = 0 ] && has blind '^on=0' && ok "no watch where the process state cannot be read" || bad "blind: $(cat "$W/blind.out" "$W/blind.err")"
[ "$(said plan)" = 1 ] && has plan '^rc=4 out=\[kept note\]$' && ok "a plan run shows the warning and keeps the launch output apart" || bad "plan: $(cat "$W/plan.out" "$W/plan.err")"
has unset '^rc=0' && ok "no state folder, no watch and no error" || bad "unset state folder: $(cat "$W/unset.err")"
[ "$(said real)" = 1 ] && has real '^ran' && ok "bg is watched from its first step" || bad "bg: $(cat "$W/real.out" "$W/real.err")"
printf 'test_launch_watch: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
