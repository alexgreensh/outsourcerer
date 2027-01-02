#!/usr/bin/env bash
# A job can end while something it started keeps running (a busy loop ran for two hours that way). The job
# must remember its processes, say what is left, and stop it only when asked. lib/strays.sh.
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh"
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
base="$(mktemp -d "${TMPDIR%/}/osrc-strays.XXXXXX")" || exit 1
T="$base/with space"; mkdir "$T" || exit 1
export HOME="$T" OSRC_HOME="$T/state" OSRC_HEARTBEAT_DISABLED=1 OSRC_POLL=1
mine=""
finish() { local p; for p in $mine; do   # a number may belong to another program by now
    case "$(ps -o command= -p "$p" 2>/dev/null)" in "sleep 300") kill -KILL "$p" 2>/dev/null ;; esac; done; rm -rf "$base"; }
set --
. "$DIR/../outsourcerer.sh" >/dev/null 2>&1
trap finish EXIT
mkdir -p "$OSRC_JOBS"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
alive() { kill -0 "$1" 2>/dev/null; }
gone() { local i=0; while alive "$1"; do i=$((i+1)); [ "$i" -lt 300 ] || return 1; sleep 0.1; done; }
has() { grep -qF -- "$2" <<<"$1"; }
hasnt() { ! has "$@"; }

# A worker that starts one child in its own session, works for three polls and finishes.
cat > "$T/worker.sh" <<'W'
python3 -c 'import os,sys; os.setsid(); os.execvp("sleep", ["sleep", "300"])' >/dev/null 2>&1 </dev/null &
echo $! > "$1"
sleep 3.5
echo "all finished"; echo "OSRC::DONE ok"
W
job() { jd="$OSRC_JOBS/$1"; mkdir -p "$jd"; printf '{"verb":"run","lane":"test"}\n' > "$jd/meta.json"; }

job left; _supervise "$jd" 60 90 120 bash "$T/worker.sh" "$T/pid" >/dev/null 2>&1
kid="$(cat "$T/pid")"; mine="$mine $kid"
check "the job itself ended as done" [ "$(cat "$jd/status")" = done ]
check "its child outlived it" alive "$kid"
check "the record names that child" grep -q "^$kid|" "$jd/children"
out="$(cmd_result left 2>&1 >/dev/null)"
check "result says what was left running" has "$out" "sleep (pid $kid"
check "result gives the command that stops it" has "$out" "cancel left --strays"
check "the report never shows the full command" hasnt "$out" "sleep 300"
out="$(_osrc_strays_all)"; check "cleanup lists it" has "$out" "(pid $kid"
check "its folder is held while it runs" _osrc_strays_hold "$jd"
# A copy of the same old job without a leftover is removed, so only the leftover can be what keeps this one.
cp -R "$jd" "$OSRC_JOBS/twin"; rm "$OSRC_JOBS/twin/children"
touch -t 202001010000 "$jd/status" "$OSRC_JOBS/twin/status"; cmd_gc >/dev/null 2>&1
check "old-job cleanup removes the same job with nothing left" [ ! -d "$OSRC_JOBS/twin" ]
check "and keeps this one while it runs" [ -s "$jd/children" ]
cmd_cancel left >/dev/null 2>&1; check "a plain cancel of an ended job stops nothing" alive "$kid"

# The number now belongs to another program: same pid, another start time.
cp "$jd/children" "$T/saved"; sed "s/^$kid|[^|]*|/$kid|Mon Jan 1 00:00:00 2001|/" "$T/saved" > "$jd/children"
check "a reused number is not ours" eval '! _osrc_strays_left "$jd" >/dev/null'
cmd_cancel left --strays >/dev/null 2>&1; check "and is never stopped" alive "$kid"
cp "$T/saved" "$jd/children"

# ps says nothing: unknown is not "none".
( _osrc_strays_ps() { :; }; _osrc_strays_note "$jd" 1; cmp -s "$T/saved" "$jd/children" ); rc=$?
check "an empty ps keeps the record" [ "$rc" = 0 ]
out="$(_osrc_strays_ps() { :; }; cmd_cancel left --strays 2>&1)"; rc=$?
check "and cancel says it could not check" [ "$rc:$out" = "2:could not check what left left running, so nothing was stopped" ]
check "without stopping anything" alive "$kid"

out="$(cmd_cancel left --strays 2>&1)"; rc=$?
check "cancel --strays stops it" gone "$kid"
check "and says so" [ "$rc:$out" = "0:stopped 1 process(es) that left left running" ]
check "the record holds nothing open after it" eval '! _osrc_strays_any "$jd"'
check "and clearing it does not make the old folder look new" eval '[ ! "$jd" -nt "$jd/status" ] && [ ! "$jd/children" -nt "$jd/status" ] && [ ! "$jd/children.none" -nt "$jd/status" ]'
check "its folder is free again" eval '! _osrc_strays_hold "$jd"'

# A job that starts something in its own group and ends before the first check.
job short; printf 'sleep 300 >/dev/null 2>&1 </dev/null & echo $! > "$1"; echo "all finished"; echo "OSRC::DONE ok"\n' > "$T/short.sh"
OSRC_POLL=2 _supervise "$jd" 60 90 120 bash "$T/short.sh" "$T/pid2" >/dev/null 2>&1
kid="$(cat "$T/pid2")"; mine="$mine $kid"
check "what a very short job left is recorded too" grep -q "^$kid|" "$jd/children"
token="$(_osrc_cleanup_guard pin "$jd")"; touch -t 202001010000 "$jd"/* "$jd"
check "the last step of cleanup refuses a folder with an open record" eval '! _osrc_cleanup_guard gc "$jd" "$token" 2>/dev/null && ! _osrc_cleanup_guard remove "$jd" "$token" 3600 2>/dev/null && [ -s "$jd/children" ]'
cmd_cancel short --strays >/dev/null 2>&1; check "and cancel --strays stops it" gone "$kid"
token="$(_osrc_cleanup_guard pin "$jd")"; touch -t 202001010000 "$jd"/* "$jd"
check "then the folder can go" eval '_osrc_cleanup_guard gc "$jd" "$token" && [ ! -e "$jd" ]'

# The supervisor itself is told to stop before its first check; the worker's child is in its own session.
job told; cat > "$T/told.sh" <<'W'
python3 -c 'import os; os.setsid(); os.execvp("sleep", ["sleep", "300"])' >/dev/null 2>&1 </dev/null &
echo $! > "$1"; sleep 60
W
( OSRC_POLL=3 _supervise "$jd" 60 90 120 bash "$T/told.sh" "$T/pid3" >/dev/null 2>&1 ) & sup=$!
for i in $(seq 1 300); do [ -s "$T/pid3" ] && [ -s "$jd/pid_start.utc" ] && break; sleep 0.1; done
sleep 0.5; kill -TERM "$sup"; wait "$sup" 2>/dev/null
kid="$(cat "$T/pid3")"; mine="$mine $kid"
check "a job whose supervisor is stopped early still records what it left" eval '[ "$(cat "$jd/status")" = interrupted ] && grep -q "^$kid|" "$jd/children"'
cmd_cancel told --strays >/dev/null 2>&1; check "so it can be stopped" gone "$kid"
check "a supervisor stops its job only through the function that looks first" \
  eval '! grep -h "_kill_job \"" "$DIR/../lib/watchdog.sh" "$DIR/../lib/cashcap.sh" | grep -v "^declare -F _osrc_strays_kill "'

# The ending is written before the kill. A supervisor that died in between left the main process itself running.
job halfway; sleep 300 & main=$!; mine="$mine $main"; disown "$main" 2>/dev/null
echo "$main" > "$jd/pid"; _pid_start_identity "$main" > "$jd/pid_start"; echo timeout > "$jd/status"; echo 124 > "$jd/exit"
out="$(cmd_cancel halfway --strays 2>&1)"; rc=$?
check "cancel --strays also stops a main process its supervisor never got to" eval '[ "$rc" = 0 ] && gone "$main" && grep -q "main process of halfway" <<<"$out"'
sleep 300 & main=$!; mine="$mine $main"; disown "$main" 2>/dev/null; echo "$main" > "$jd/pid"   # the number now belongs to someone else
echo "Mon Jan  4 10:00:00 2021" > "$jd/pid_start"; cmd_cancel halfway --strays >/dev/null 2>&1
check "but never one whose start time does not match" kill -0 "$main"; kill "$main" 2>/dev/null

# What is traced, from a fixed process list. Job 100 leads group 100; 9000 lost its parent but kept the group.
job trace; echo 100 > "$jd/pgid"
I="$T/outsourcerer 2/Other Install"; mkdir -p "$T/outsourcerer" "$I/lib" "$T/.local/bin" "$T/lib"   # a copy usually sits beside the original
for f in "$I/outsourcerer.sh" "$I/lib/team_guard.py" "$T/.local/bin/outsourcerer" "$T/lib/hub_server.py"; do echo x > "$f"; done
D="Mon Jan 4 10:00:00 2027"; echo "$D" > "$jd/pid_start.utc"
_osrc_strays_ps() { cat "$T/ps"; }
cat > "$T/ps" <<P
1 0 1 S $D init
50 1 50 S $D bash /x/outsourcerer.sh __runjob trace claude run
100 50 100 S $D bash outsourcerer.sh run
101 100 100 S $D /usr/bin/node a|b
102 101 102 S $D zsh -c loop
103 102 103 S $D sleep 1
9000 1 100 S $D helper
200 101 200 S $D tmux new -d
201 200 201 S $D zsh of-another-person
300 101 300 S $D bash /x/outsourcerer.sh bg run
301 300 301 S $D claude
104 101 100 Z $D (gone)
500 1 500 S $D stranger
110 100 110 S $D python3 -I /x/lib/team_guard.py work /j one n bash /x/outsourcerer.sh run
111 110 110 S $D bash /x/outsourcerer.sh run
112 111 112 S $D vite
130 100 100 S $D bash /x/outsourcerer.sh --osrc-pinned-route cc opus __runjob another-job claude run
131 130 100 S $D claude
140 100 100 S $D bash $T/.local/bin/outsourcerer __runjob linked-job claude run
141 140 141 S $D claude
150 1 100 S $D bash /x/outsourcerer.sh watcher run
160 100 100 S $D bash $I/outsourcerer.sh __runjob elsewhere claude run
161 160 161 S $D claude
170 100 170 S $D python3 -I $I/lib/team_guard.py work /j two n bash $I/outsourcerer.sh run
171 170 170 S $D bash $I/outsourcerer.sh run fix lib/hub_server.py
172 171 172 S $D vite
180 100 180 S $D $T/pyenv/bin/python3 -I $T/lib/hub_server.py 8790
151 100 151 S $D /x/MacOS/Python -I $T/lib/hub_server.py 8790
152 151 152 S $D git status
P
ids() { cut -d'|' -f1 | tr '\n' ' '; }
_osrc_strays_note "$jd" 100
check "children, grandchildren, the group and team workers are traced; shared, other jobs and strangers are not" \
  [ "$(ids < "$jd/children")" = "101 102 103 9000 110 111 112 170 171 172 " ]
cp "$T/ps" "$T/ps.live"; cp "$jd/children" "$T/traced"

# The main process is gone and its number went to another program within one poll: none of its children are ours.
echo "101|$D|node" > "$jd/children"
cat > "$T/ps" <<P
100 1 100 S Mon Jan 4 12:00:00 2027 another-program
120 100 100 S $D its-child
P
_osrc_strays_note "$jd" 100; check "a reused main process brings in nothing" [ ! -s "$jd/children" ]
cp "$T/traced" "$jd/children"; _osrc_strays_ps() { head -2 "$T/ps.live"; return 1; }
_osrc_strays_note "$jd" 100; rc=0; _osrc_strays_left "$jd" >/dev/null || rc=$?
check "a ps that fails halfway changes nothing and counts as unknown" eval '[ "$rc" = 2 ] && cmp -s "$T/traced" "$jd/children"'
_osrc_strays_ps() { cat "$T/ps"; }

# While the job runs only its supervisor writes the record, so a reader cannot undo it.
echo running > "$jd/status"; cp "$T/ps.live" "$T/ps"; echo "102|$D|zsh" > "$jd/children"
_osrc_strays_hold "$jd"; check "a reader never writes the record of a running job" [ "$(ids < "$jd/children")" = "102 " ]

# A stop writes the state first and kills after, so a job can read as ended while its supervisor still works.
echo wedged > "$jd/status"; cp "$T/traced" "$jd/children"
check "a job that is being stopped still shows what it recorded" [ "$(_osrc_strays_left "$jd" | ids)" = "101 102 103 9000 110 111 112 170 171 172 " ]
echo "700|$D|gone" > "$jd/children"; _osrc_strays_left "$jd" >/dev/null
check "and nothing is called finished while the supervisor lives" _osrc_strays_any "$jd"
echo done > "$jd/status"

# Another reader adds a child between this one's look and its emptying of the record.
echo "102|$D|zsh" > "$jd/children"; : > "$T/looks"
( _osrc_strays_ps() {
    echo x >> "$T/looks"; echo "1 0 1 S $D init"
    if [ "$(grep -c . "$T/looks")" = 1 ]; then echo "105|$D|sleep" >> "$jd/children"; else echo "105 1 102 S $D sleep 1"; fi
  }; _osrc_strays_left "$jd" | ids > "$T/found"; : > "$T/looks"; _osrc_strays_hold "$jd"; echo $? >> "$T/found" )
check "a child another reader just added is found, and its folder is held" [ "$(cat "$T/found")" = "105 0" ]
# The slower reader writes its "nothing left" after that child was added.
echo "102|$D|zsh" > "$jd/children.none"
check "an older look never hides what was added after it" _osrc_strays_any "$jd"

# A worker's prompt or shell code can name our programs. Only the program a process runs decides what it is.
long="$(head -c 9000 /dev/zero | tr '\0' x)"
cat > "$T/ps" <<P
50 1 50 S $D bash /x/outsourcerer.sh __runjob trace claude run
100 50 100 S $D bash outsourcerer.sh run
101 100 100 S $D claude -p $long fix lib/hub_server.py and outsourcerer.sh __heartbeat-beacon, see tmux
102 101 102 S $D zsh -lc bash /x/outsourcerer.sh run a; server
103 102 103 S $D bash -c tail -f hub_server.py
104 103 104 S $D tail -f hub_server.py
105 101 105 S $D python3 -c import os # team_guard.py hub_server.py
106 101 106 S $D bash -o pipefail /x/build.sh /x/outsourcerer.sh __runjob other
107 101 107 S $D vim /x/outsourcerer.sh
108 101 108 S $D bash /x/worker.sh fix lib/hub_server.py
109 101 109 S $D python3 /x/bin/watchmedo auto-restart lib/hub_server.py
P
echo running > "$jd/status"; : > "$jd/children"; _osrc_strays_note "$jd" 100; echo done > "$jd/status"
check "a prompt or shell code that names our programs hides nothing" [ "$(ids < "$jd/children")" = "101 102 103 104 105 106 107 108 109 " ]

# A team worker whose guard was killed is known from the record.
echo "111|$D|bash" > "$jd/children"; printf '%s\n' "111 1 110 S $D bash /x/outsourcerer.sh run" "112 111 112 S $D vite" > "$T/ps"
check "a team worker without its guard is still ours" [ "$(_osrc_strays_left "$jd" | ids)" = "111 112 " ]

# ps worked for the first signal and then stopped working.
sleep 300 & told=$!; mine="$mine $told"; echo "$told|$D|sleep" > "$jd/children"; : > "$T/looks"
out="$(_osrc_disk_same() { :; }; _osrc_strays_ps() {
    echo x >> "$T/looks"; [ "$(grep -c . "$T/looks")" -le 2 ] && echo "$told 1 $told S $D sleep 300"; }
  _osrc_strays_stop "$jd" 2>&1)"; rc=$?
check "a signal that was sent is never reported as nothing" has "$rc:$out" "2:asked 1 process(es) to stop"

# Survivors in the group: success only when the group is known to be empty afterwards.
job grp; echo 4242 > "$jd/pgid"; echo "1|x|y" > "$jd/children"
for last in 1 2; do
  echo running > "$jd/status"; : > "$T/looks"
  ( _reconcile_status() { echo running; }; _osrc_strays_stop() { :; }
    _osrc_job_group_left() { echo x >> "$T/looks"; [ "$(grep -c . "$T/looks")" -le 2 ] || return "$last"; }
    cmd_cancel grp --strays >/dev/null 2>&1 ); echo $? >> "$T/grp"
done
check "cancel succeeds once the group is empty and not when that is unknown" [ "$(tr '\n' ' ' < "$T/grp")" = "0 1 " ]
jd="$OSRC_JOBS/trace"; cp "$T/traced" "$jd/children"
# The worker and its parents are gone; 102 runs on and has a new child.
cat > "$T/ps" <<P
1 0 1 S $D init
102 1 102 S $D zsh -c loop
105 102 102 S $D sleep 1
101 1 101 S Mon Jan 4 11:11:11 2027 someone-else
600 1 100 S $D newcomer-in-a-reused-group
P
check "what counts as left is the recorded process and the child it started since" \
  [ "$(_osrc_strays_left "$jd" | ids)" = "102 105 " ]
check "and the record gains that child" grep -q '^105|' "$jd/children"

# 102 calls Outsourcerer itself. It must not be stopped by its own command, and its folder must stay.
sed "s/^105 .*/$$ 102 102 S $D bash/" "$T/ps" > "$T/ps.me"
( _osrc_strays_ps() { cat "$T/ps.me"; }; rc=0; _osrc_strays_left "$jd" others >/dev/null || rc=$?
  out="$(_osrc_strays_stop "$jd" 2>&1)"; r2=$?
  _osrc_strays_hold "$jd" && [ -s "$jd/children" ] && [ "$rc:$r2" = 3:1 ] && has "$out" "This command runs under" )
check "the caller's own parents are neither stopped nor forgotten" [ "$?" = 0 ]

# The recorded loop turned into a shared server: neither it nor what runs under it is ours any more.
sed -i.bak "s/zsh -c loop/python3 hub_server.py/" "$T/ps"; printf '%s\n' "102|$D|zsh" "105|$D|sleep" > "$jd/children"
check "a leftover that became a shared server is let go" eval '! _osrc_strays_left "$jd" >/dev/null'

# The number changed hands between the look and the signal.
sleep 300 & other=$!; mine="$mine $other"
echo "$other|$D|zsh" > "$jd/children"; echo "$other 1 $other S $D zsh" > "$T/ps"
_osrc_strays_stop "$jd" >/dev/null 2>&1; check "each process is checked again right before the signal" alive "$other"

# A long chain listed child first must not slow the supervisor.
awk -v d="$D" 'BEGIN { for (i = 6000; i > 100; i--) print i, i-1, i, "S", d, "sh"; print "100 1 100 S " d " root" }' > "$T/ps"
began=$SECONDS; _osrc_strays_note "$jd" 100
check "a 5,900-deep chain is traced in seconds" [ "$(grep -c . "$jd/children"):$((SECONDS - began < 5))" = 5900:1 ]

# The record is our bookkeeping, not work: it must not keep a silent Gemini job alive.
job quiet; : > "$jd/.fsmark"; touch -t 202001010000 "$jd/.fsmark" "$jd/meta.json"; echo x > "$jd/children"
check "the record does not count as progress" eval '! _agy_fs_activity "$jd" ""'
echo x > "$jd/real-output"; check "a real file still does" _agy_fs_activity "$jd" ""

# An ended T3 job can have leftovers too, and the report names this very command.
job t3; echo done > "$jd/status"; : > "$jd/t3-job"; echo "102|$D|zsh" > "$jd/children"
out="$(_osrc_strays_stop() { echo reached; }; cmd_cancel t3 --strays 2>&1)"
check "cancel --strays works on an ended T3 job" has "$out" reached
check "a plain cancel names its leftovers" has "$(_osrc_strays_report() { echo named; }; cmd_cancel t3 2>&1)" named

# Claude's log opens with plain launch lines; the answer must still be found.
printf '%s\n' '>>> [route] RESOLVED lane=ccnative' '{"type":"system"}' 7 '{"type":"result","result":"the answer"}' > "$T/out.log"
check "a Claude job's answer is read from its log" [ "$(_osrc_cc_answer "$T/out.log")" = "the answer" ]
job early; echo done > "$jd/status"; cp "$T/out.log" "$jd/out.log"
check "result finds it before the job has saved it" [ "$(cmd_result early 2>/dev/null)" = "the answer" ]
{ echo '{"type":"result","result":"first try failed"}'; cat "$T/out.log"; } > "$T/two.log"
check "after a retry only the last answer counts" [ "$(_osrc_cc_answer "$T/two.log")" = "the answer" ]
printf '%s\n' '>>> [receipt] $0 cash' '' '{"type":"system"}' '[keycard] withheld X' >> "$T/out.log"
check "our own lines after the answer do not hide it" [ "$(_osrc_cc_answer "$T/out.log")" = "the answer" ]
{ echo '{"type":"result","result":"an example"}'; echo "The real answer."; echo "OSRC::DONE ok"; } > "$T/plain.log"
{ echo '{"type":"result","result":"first try failed"}'; echo '{"answer":42}'; } > "$T/json.log"
check "an answer that is itself JSON is not skipped" [ -z "$(_osrc_cc_answer "$T/json.log")" ]
check "an example or a failed try before a plain-text answer is not the answer" [ -z "$(_osrc_cc_answer "$T/plain.log")" ]

echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
