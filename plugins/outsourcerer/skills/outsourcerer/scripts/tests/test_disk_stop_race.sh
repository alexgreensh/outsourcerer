#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_disk_stop_race.sh -- a resume that lands while a pause sweep is still SIGSTOPping a record
# (`disk resume`, a cancel, a second ticker) must never leave a process stopped with no record, and a
# foreground launcher must never wait forever on its own disk-paused watchdog (reports/disk.md, Round 2).
# Deterministic: the interleaving is forced through a `kill` wrapper, no timing involved. Every wait
# is bounded and fails loudly.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
TMP="$(mktemp -d "${TMPDIR%/}/.diskrace-test.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
KILL=""
cleanup_all() { local p; for p in $KILL; do kill -CONT "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup_all EXIT
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/xdg" TMUX_TMPDIR="$TMP/tmux" OSRC_CATALOG_VALIDATE=0 OUTSOURCERER_DEPTH=0
unset TMUX
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$TMUX_TMPDIR"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
pstat() { ps -o stat= -p "$1" 2>/dev/null | tr -d '[:space:]'; }
stopped() { case "$(pstat "$1")" in *T*) return 0 ;; esac; return 1; }
osrc() { OSRC_HOME="$1" OSRC_SOURCED=1 bash -c '. "$0" >/dev/null 2>&1; eval "$1"' "$SRC" "$2" 2>&1; }
# bwait <pid> <secs> <label> -> 0 when pid ended in time; else FAIL loudly, show its tree, CONT+KILL it.
bwait() {
  local i=0 p
  while kill -0 "$1" 2>/dev/null && [ "$i" -lt $(( $2 * 5 )) ]; do sleep 0.2; i=$((i+1)); done
  kill -0 "$1" 2>/dev/null || { wait "$1" 2>/dev/null; return 0; }
  bad "$3: still running after $2s"
  ps -axo pid=,ppid=,stat=,command= | awk -v r="$1" '{ pp[$1]=$2; l[$1]=$0 } END { for (p in pp) { q=p; d=0; while ((q in pp) && d++ < 32) { if (q == r) { print "  tree: " l[p]; break } q=pp[q] } } }'
  for p in $1 $(ps -axo pid=,ppid= | awk -v r="$1" '$2==r{print $1}'); do kill -CONT "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null; done
  return 1
}

H="$TMP/h"; mkdir -p "$H/disk-policy/paused" "$H/jobs"
sleep 300 & P1=$!; sleep 300 & P2=$!; sleep 300 & P3=$!; KILL="$P1 $P2 $P3"; disown $KILL 2>/dev/null
REC="$H/disk-policy/paused/fg-race"
mkrec() { # -> writes the record for P1..P3 through the product writer
  osrc "$H" 'c="since|$(date +%s)"$'"'"'\n'"'"'; for p in '"$P1 $P2 $P3"'; do c="${c}proc|d|$p|0|$(_pid_start_identity $p)"$'"'"'\n'"'"'; done
    _osrc_disk_rec_write "'"$REC"'" "$c"; echo rec-rc=$?'
}

echo "=== a resume lands between two SIGSTOPs of one record ==="
r="$(mkrec)"; grep -q 'rec-rc=0' <<<"$r" || bad "record not written: $r"
out="$(osrc "$H" 'kill() { command kill "$@"; local rc=$?
    if [ "$1" = -STOP ] && [ ! -e "$OSRC_HOME/fired" ]; then : > "$OSRC_HOME/fired"; _osrc_disk_resume_rec "'"$REC"'"; fi; return $rc; }
  _osrc_disk_stop_rec "'"$REC"'"; echo stop-rc=$?')"
[ -f "$H/fired" ] || bad "the injected resume never ran: $out"
left=""; for p in $P1 $P2 $P3; do stopped "$p" && left="$left $p"; done
[ -z "$left" ] && ok "no process left stopped after a mid-sweep resume" || bad "stopped with no record:$left (record: $([ -f "$REC" ] && echo kept || echo gone))"
[ ! -f "$REC" ] && grep -q 'stop-rc=1' <<<"$out" && ok "the sweep reports the pause as not applied" || bad "sweep result: $out record=$([ -f "$REC" ] && echo kept || echo gone)"
for p in $P1 $P2 $P3; do kill -CONT "$p" 2>/dev/null; done; rm -f "$H/fired"

echo "=== a resume claims the record before its first SIGCONT ==="
mkrec >/dev/null; osrc "$H" '_osrc_disk_stop_rec "'"$REC"'"' >/dev/null
out="$(osrc "$H" 'kill() { if [ "$1" = -CONT ] && [ ! -e "$OSRC_HOME/fired" ]; then : > "$OSRC_HOME/fired"; [ -e "'"$REC"'" ] && echo "record-visible-at-first-CONT"; fi; command kill "$@"; }
  _osrc_disk_resume_rec "'"$REC"'"; echo resume-rc=$?')"
grep -q 'record-visible' <<<"$out" && bad "record still visible at the first SIGCONT" || ok "record claimed before the first SIGCONT"
! stopped "$P1" && ! stopped "$P2" && ! stopped "$P3" && grep -q 'resume-rc=0' <<<"$out" && ok "claimed resume continues every process" || bad "resume: $out $(pstat "$P1") $(pstat "$P2") $(pstat "$P3")"
[ -z "$(ls -A "$H/disk-policy/paused")" ] && ok "no record or claim left behind" || bad "left in paused/: $(ls -A "$H/disk-policy/paused")"
rm -f "$H/fired"

echo "=== disk resume during a lane pause (hold path) ==="
# The owner's `disk resume` writes its hold and resumes everything while the sweep is mid-loop; the
# sweep then sees the hold and resumes its record -- which the owner's resume already retired.
mkdir -p "$H/disk-policy/procs"
osrc "$H" 'bash -c "sleep 300 & sleep 300 & echo \$\$ > \"$OSRC_HOME/root\"; wait" & echo $! > "$OSRC_HOME/rootsub"' >/dev/null
i=0; while [ ! -s "$H/root" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
R="$(cat "$H/root" 2>/dev/null)"; KILL="$KILL $R"
i=0; while [ "$(ps -axo pid=,ppid= | awk -v r="$R" '$2==r' | wc -l | tr -d ' ')" -lt 2 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
KIDS="$(ps -axo pid=,ppid= | awk -v r="$R" '$2==r{print $1}' | tr '\n' ' ')"; KILL="$KILL $KIDS"
osrc "$H" 'printf "fg|%s|%s\n" '"$R"' "$(_pid_start_identity '"$R"')" > "$OSRC_HOME/disk-policy/procs/fg-'"$R"'"' >/dev/null
out="$(osrc "$H" '_osrc_disk_busy_pids() { echo " "; }; _OSRC_DISK_HONOR_HOLD=1
  kill() { command kill "$@"; local rc=$?
    if [ "$1" = -STOP ] && [ ! -e "$OSRC_HOME/fired" ]; then : > "$OSRC_HOME/fired"; _osrc_disk_cmd resume >/dev/null; fi; return $rc; }
  _osrc_disk_pause_reg "$OSRC_HOME/disk-policy/procs/fg-'"$R"'"; echo pause-rc=$?')"
[ -f "$H/fired" ] || bad "the injected disk resume never ran: $out"
left=""; for p in $KIDS; do stopped "$p" && left="$left $p"; done
[ -n "$KIDS" ] && [ -z "$left" ] && ok "disk resume mid-pause leaves no lane process stopped" || bad "lane processes stranded:$left (kids '$KIDS', records: $(ls "$H/disk-policy/paused"))"
for p in $KIDS; do kill -CONT "$p" 2>/dev/null; done; rm -f "$H/fired" "$H/disk-policy/hold"

echo "=== a job record: bank through the claim ==="
J="$H/jobs/j1"; mkdir -p "$J"; printf 'since|%s\n' "$(( $(date +%s) - 30 ))" > "$J/disk-paused"
osrc "$H" '_osrc_disk_resume_rec "'"$J"'/disk-paused"' >/dev/null
s="$(cat "$J/disk-paused-secs" 2>/dev/null)"
[ ! -f "$J/disk-paused" ] && [ "${s:-0}" -ge 30 ] && [ -z "$(ls -A "$J" | grep -v '^disk-paused-secs$' | grep -v '^out.log$')" ] \
  && ok "banked ${s}s once, record and claim gone" || bad "bank: secs=$s files=$(ls -A "$J" | tr '\n' ' ')"
s2="$(osrc "$H" '_osrc_disk_resume_rec "'"$J"'/disk-paused"; _osrc_disk_paused_secs "'"$J"'"')"
[ "$s2" = "$s" ] && ok "a second resume banks nothing twice" || bad "second resume changed the bank: $s -> $s2"

echo "=== foreground launcher whose watchdog is disk-paused when the work ends ==="
# The work stops its own guard (the state a pause snapshot leaves when it caught the watchdog and
# the work finished meanwhile), then returns. The launcher must return, not wait on the watchdog.
FH="$TMP/fg"; mkdir -p "$FH"
osrc "$FH" 'f() { local me g; me="$(exec sh -c "echo \$PPID")"
    for g in $(ps -axo pid=,ppid=,comm= | awk -v l=$$ -v m="$me" '"'"'$2==l && $1!=m && $3 !~ /tee$/ {print $1}'"'"'); do kill -STOP "$g"; echo "$g" >> "$OSRC_HOME/stopped"; done; }
  OSRC_FG_TIMEOUT=60 _fg_guard f x >/dev/null 2>&1; echo "$?" > "$OSRC_HOME/fg-rc"' >/dev/null 2>&1 &
LP=$!
bwait "$LP" 30 "launcher with a stopped watchdog" && [ "$(cat "$FH/fg-rc" 2>/dev/null)" = 0 ] && [ -s "$FH/stopped" ] \
  && ok "launcher returns rc 0 though its watchdog was stopped" || bad "launcher rc=$(cat "$FH/fg-rc" 2>/dev/null) stopped=$(cat "$FH/stopped" 2>/dev/null)"
for p in $(cat "$FH/stopped" 2>/dev/null); do KILL="$KILL $p"; done

echo ""
echo "RESULTS: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
