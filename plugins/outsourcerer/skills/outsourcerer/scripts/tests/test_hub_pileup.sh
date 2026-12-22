#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_hub_pileup.sh -- exports never pile up (lib/hub-truth.sh). One Mac had 35 `hub export` processes at
# once and load 400: every caller that had waited 180 s behind a slow export started its own full one, and
# a killed export left its children running.
#   crowd    six callers behind one slow export: one export runs, the others say so and stop (rc 75);
#   limit    an export over OSRC_HUB_EXPORT_MAX is ended with its children, and its lock is released;
#   orphan   a killed caller takes its export's children with it;
#   immune   a child that ignores TERM is ended too;
#   adopted  an orphan whose new parent is not pid 1 (systemd --user) is ended too;
#   mute     an orphan is ended also when ps cannot say who it is;
#   herd     waiters that all find a dead leader's lock start one export, not one each;
#   leader   a long-lived caller (the supervise loop) survives the limit and can export again;
#   reuse    a supervise tick takes a recent result instead of making another; a normal export does not;
#   page     the server keeps its last good page while another export has the turn, and says so only after 15 min;
#   tick     a tick behind a slow export steps aside without an error and asks again sooner.
# OSRC_TEST_SRC=<outsourcerer.sh> runs it against another copy.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SRC="${OSRC_TEST_SRC:-$HERE/../outsourcerer.sh}"
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }
TMP="$(mktemp -d "${TMPDIR%/}/.test-hub-pileup.XXXXXX")" || { echo "FAIL: no scratch dir" >&2; exit 1; }
export HOME="$TMP/home"; mkdir -p "$HOME"
trap 'touch "$TMP/stop"; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ echo "PASS: $1"; pass=$((pass+1)); }
no(){ echo "FAIL: $1"; fail=$((fail+1)); }
export OSRC_SOURCED=1 TMP
# caller <home> <shell code>: a process of its own, like a real caller. The fake export logs its start, then
# has a grandchild that writes a heartbeat file until it is killed, for $SECS seconds at most.
cat > "$TMP/pre.sh" <<'EOS'
_osrc_hub_export_run() {
  echo x >> "$OSRC_HOME/runs"
  bash -c 'n=0; while [ "$n" -lt "$1" ] && [ ! -e "$TMP/stop" ]; do date +%s > "$OSRC_HOME/alive"; sleep 1; n=$((n+1)); done' _ "${SECS:-4}"
  printf '{"projects":[],"limits":[],"run":%s}\n' "$(grep -c x "$OSRC_HOME/runs")"
}
EOS
caller() { local h="$1"; mkdir -p "$h"; OSRC_HOME="$h" bash -c '. "$0" >/dev/null 2>&1; . "$TMP/pre.sh"; eval "$1"' "$SRC" "$2"; }
runs() { grep -c x "$1/runs" 2>/dev/null || true; }
await() { local n=0; while ! eval "$1"; do n=$((n+1)); [ "$n" -lt "${2:-100}" ] || return 1; sleep 0.2; done; }
still() { local a b; a="$(cat "$1/alive" 2>/dev/null)"; sleep 3; b="$(cat "$1/alive" 2>/dev/null)"; [ "$a" != "$b" ]; }   # the grandchild still beats

H="$TMP/crowd"
SECS=14 caller "$H" cmd_hub_export > "$TMP/lead" 2> "$TMP/lead.err" & L=$!
await '[ "$(runs "$H")" = 1 ]' || no "crowd: the first export never started"
PS=""
for i in 1 2 3 4 5 6; do ( SECS=14 OSRC_HUB_EXPORT_WAIT=3 caller "$H" cmd_hub_export > "$TMP/f$i" 2> "$TMP/e$i"; echo $? > "$TMP/rc$i" ) & PS="$PS $!"; done
wait $PS; n="$(runs "$H")"
[ "$n" = 1 ] && ok "six callers behind one slow export: still one export" || no "crowd: $n exports ran at once"
[ "$(cat "$TMP"/rc[1-6] | sort -u)" = 75 ] && [ ! -s "$TMP/f1" ] && grep -q 'another export is still running' "$TMP/e1" \
  && ok "each of them says why and ends with rc 75, printing no data" || no "crowd rc: $(cat "$TMP"/rc[1-6] | tr '\n' ' ') $(head -c 200 "$TMP/e1")"
wait "$L"; rc=$?; [ "$(jq -r .run "$TMP/lead" 2>/dev/null)" = 1 ] && ok "the slow export still delivers its own result" || no "leader output (rc $rc): $(head -c 200 "$TMP/lead") $(tail -c 200 "$TMP/lead.err")"

[ ! -s "$TMP/lead.err" ] && ok "a normal export prints nothing else" || no "leader stderr: $(head -c 300 "$TMP/lead.err")"

H="$TMP/limit"
SECS=60 OSRC_HUB_EXPORT_MAX=3 caller "$H" 'cmd_hub_export > "$OSRC_HOME/o"; echo $? > "$OSRC_HOME/rc"; [ ! -d "$(_osrc_hub_flight_dir)/all.f00.lock" ] && echo free > "$OSRC_HOME/lk"
  SECS=1 cmd_hub_export > "$OSRC_HOME/o2"; echo $? > "$OSRC_HOME/rc2"' 2> "$TMP/lim.err" & P=$!
await '! kill -0 "$P" 2>/dev/null' 150 || { no "limit: the export ran past its limit"; kill -9 "$P" 2>/dev/null; }
wait "$P" 2>/dev/null
[ "$(cat "$H/rc" 2>/dev/null)" -gt 128 ] 2>/dev/null && [ ! -s "$H/o" ] && grep -q OSRC_HUB_EXPORT_MAX "$TMP/lim.err" && ok "an export over its limit is ended, says so, and prints nothing" || no "limit: rc=$(cat "$H/rc" 2>/dev/null) $(head -c 200 "$TMP/lim.err")"
[ "$(cat "$H/lk" 2>/dev/null)" = free ] && ok "its lock is released" || no "limit: lock left"
[ "$(cat "$H/rc2" 2>/dev/null)" = 0 ] && [ "$(jq -r .run "$H/o2" 2>/dev/null)" = 2 ] && ok "its caller survives and the next export works" || no "leader: rc2=$(cat "$H/rc2" 2>/dev/null)"
still "$H" && no "limit: a child of the ended export is still running" || ok "none of its children is left"

for sig in TERM KILL; do
  H="$TMP/orphan$sig"; mkdir -p "$H"
  SECS=60 OSRC_HOME="$H" bash -c '. "$0" >/dev/null 2>&1; . "$TMP/pre.sh"; cmd_hub_export' "$SRC" >/dev/null 2>&1 & P=$!
  await '[ -s "$H/alive" ]' || no "orphan: the export never started"
  kill -"$sig" "$P" 2>/dev/null
  sleep 7; await '! still "$H"' 9 && ok "a caller killed with $sig takes its export's children with it" || no "$sig: the killed caller's export is still running"
  wait "$P" 2>/dev/null
done

# The caller is killed after it started its export and before it started that export's guard.
H="$TMP/gap"; mkdir -p "$H"
SECS=60 OSRC_HOME="$H" bash -c '. "$0" >/dev/null 2>&1; . "$TMP/pre.sh"; set -T
  trap "case \"\$BASH_COMMAND\" in \"_osrc_hub_guard \"*) kill -KILL $$ ;; esac" DEBUG; cmd_hub_export' "$SRC" >/dev/null 2>&1 & P=$!
await '[ -s "$H/alive" ]' || no "gap: the export never started"
await '! kill -0 "$P" 2>/dev/null' || { no "gap: the caller was not killed"; kill -9 "$P" 2>/dev/null; }
sleep 7; await '! still "$H"' 9 && ok "a caller killed before its export has a guard leaves nothing running" || no "gap: an export without a guard is still running"

H="$TMP/immune"; mkdir -p "$H"
OSRC_HUB_EXPORT_MAX=2 caller "$H" '_osrc_hub_export_run() { bash -c "trap \"\" TERM; while [ ! -e \"$TMP/stop\" ]; do date +%s > \"$OSRC_HOME/alive\"; sleep 1; done"; }; cmd_hub_export' >/dev/null 2>&1
[ -s "$H/alive" ] || no "immune: the child never started"
sleep 3; still "$H" && no "immune: a child that ignores TERM outlives the limit" || ok "a child that ignores TERM is ended with the export"

H="$TMP/blind"; mkdir -p "$H"   # a list of all processes that does not come back in time
SECS=60 OSRC_HUB_EXPORT_MAX=3 caller "$H" 'pgrep() { sleep 60; }; ps() { case "$*" in *-p*) command ps "$@" ;; *) sleep 60 ;; esac; }; cmd_hub_export' >/dev/null 2>&1 & P=$!
await '! kill -0 "$P" 2>/dev/null' 150 || { no "blind: the export ran past its limit"; kill -9 "$P" 2>/dev/null; }
wait "$P" 2>/dev/null
[ -s "$H/alive" ] && ! still "$H" && ok "an export over its limit is ended without a list of all processes" || no "blind: a child of the ended export is still running"

H="$TMP/adopted"; mkdir -p "$H"
caller "$H" 'bash -c "while [ ! -e \"$TMP/stop\" ]; do date +%s > \"$OSRC_HOME/alive\"; sleep 1; done" & w=$!; (exit 0) & gone=$!; wait "$gone"
  ps() { case "$*" in *"ppid= -p $w"*) echo 4242 ;; *) command ps "$@" ;; esac; }
  while [ ! -s "$OSRC_HOME/alive" ]; do sleep 0.2; done; _osrc_hub_guard "$w" "$gone" 60' >/dev/null 2>&1
still "$H" && no "adopted: an orphan with a new parent other than pid 1 runs on" || ok "an orphan is ended whoever its new parent is"

H="$TMP/mute"; mkdir -p "$H"   # ps answers once, then never again (a full process table)
caller "$H" 'bash -c "while [ ! -e \"$TMP/stop\" ]; do date +%s > \"$OSRC_HOME/alive\"; sleep 1; done" & w=$!; (exit 0) & gone=$!; wait "$gone"
  ps() { case "$*" in *lstart=*) [ -e "$OSRC_HOME/asked" ] || { : > "$OSRC_HOME/asked"; command ps "$@"; } ;; *) command ps "$@" ;; esac; }
  while [ ! -s "$OSRC_HOME/alive" ]; do sleep 0.2; done; _osrc_hub_guard "$w" "$gone" 60' >/dev/null 2>&1
still "$H" && no "mute: an orphan runs on when ps gives no answer" || ok "an orphan is ended even when ps gives no answer"

# Each caller removes the dead lock a little later than the one before: a remover that does not look again
# deletes the lock an earlier one has just made.
H="$TMP/herd"; mkdir -p "$H"
caller "$H" 'd="$(_osrc_hub_flight_dir)"; mkdir -p "$d/all.f00.lock"; echo 99998 > "$d/all.f00.lock/pid"'; kill -0 99998 2>/dev/null && no "herd: pid 99998 is alive here"
PS=""
for i in 1 2 3 4; do ( LAG=$i caller "$H" '_osrc_hub_export_run() { : > "$OSRC_HOME/on.$$"; ls "$OSRC_HOME" | grep -c "^on\." >> "$OSRC_HOME/peak"; sleep 4; rm -f "$OSRC_HOME/on.$$"; echo "{}"; }
  rm() { case "$*" in "-rf "*all.f00.lock) [ -e "$OSRC_HOME/slow.$$" ] || { : > "$OSRC_HOME/slow.$$"; sleep "$LAG"; } ;; esac; command rm "$@"; }
  cmd_hub_export' >/dev/null 2>&1 ) & PS="$PS $!"; done; wait $PS
[ "$(sort -n "$H/peak" | tail -1)" = 1 ] && ok "four waiters behind a dead leader: one export at a time" || no "herd: $(sort -n "$H/peak" | tail -1) exports at once"

H="$TMP/reuse"
caller "$H" 'SECS=1; cmd_hub_export >/dev/null; OSRC_HUB_EXPORT_REUSE=120 cmd_hub_export > "$OSRC_HOME/o"' 2>/dev/null
[ "$(runs "$H")" = 1 ] && [ "$(jq -r .run "$H/o" 2>/dev/null)" = 1 ] && ok "a caller that accepts a recent result gets it without an export" || no "reuse: $(runs "$H") runs"
caller "$H" 'SECS=1; cmd_hub_export > "$OSRC_HOME/o"' 2>/dev/null
[ "$(runs "$H")" = 2 ] && ok "a normal export is always fresh" || no "fresh: $(runs "$H") runs"

H="$TMP/tick"
SECS=12 OSRC_HUB_FAST=1 caller "$H" cmd_hub_export >/dev/null 2>&1 & L=$!
await '[ "$(runs "$H")" = 1 ]'; mkdir -p "$H/sv"
OSRC_HUB_EXPORT_WAIT=2 OSRC_SUPERVISE_TICK_SECS=600 caller "$H" '_sv_tick "$OSRC_HOME/sv" 10000; echo $? > "$OSRC_HOME/rc"' >/dev/null 2> "$TMP/tick.err"
[ "$(cat "$H/rc")" = 0 ] && [ "$(runs "$H")" = 1 ] && [ "$(cat "$H/sv/tick.time" 2>/dev/null)" = 9520 ] && [ -z "$(ls "$H/sv" | grep -v tick.time)" ] \
  && ok "a tick behind a slow export steps aside and asks again in 2 min, not 10" || no "tick: rc=$(cat "$H/rc") runs=$(runs "$H") next=$(cat "$H/sv/tick.time" 2>/dev/null) left=$(ls "$H/sv" | tr '\n' ' ')"
wait "$L"

mkdir -p "$TMP/page"
cat > "$TMP/engine" <<'EOS'
#!/usr/bin/env bash
echo "wait=${OSRC_HUB_EXPORT_WAIT:-}" >> "$TMP/page/waits"
case "$(cat "$TMP/page/mode")" in busy) echo "another export is still running" >&2; exit 75 ;; bad) echo "broken state" >&2; exit 1 ;; esac
echo '{"generated_at":1,"projects":[{"id":"p"}],"limits":[]}'
EOS
chmod +x "$TMP/engine"
if command -v python3 >/dev/null; then
  page="$(PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="${SRC%/*}/lib" python3 - 2>/dev/null <<'EOS'
import os, time
import hub_server as h
T = os.environ["TMP"]
def mode(m): open(T + "/page/mode", "w").write(m)
def look():
    hub.last_state_mtime = -1.0; hub.inline_after = 0   # no rest between looks: test_hub_slow.sh covers it
    d, err = hub._projects_snapshot()
    return "%d:%s" % (len(d["projects"]), err)
hub = h.Hub(T + "/page", T + "/engine", T + "/page/hub.html", "t"); hub.first_export.set()
mode("busy"); print("cold", look())
mode("ok"); print("ok", look())
mode("busy"); print("busy", look(), hub.export_error_at)
hub.busy_since = time.time() - 901; print("long", look())
mode("ok"); print("again", look(), hub.busy_since)
mode("bad"); print("bad", look())
EOS
)"
  want='cold 0:another export is still running
ok 1:
busy 1: 0
long 1:another export is still running
again 1: 0
bad 1:broken state'
  [ "$page" = "$want" ] && ok "the page keeps its last good copy while another export runs, and names a real failure at once" || no "page: $page"
  [ "$(sort -u "$TMP/page/waits" | tr '\n' ' ')" = "wait=3 wait=60 " ] && ok "a background refresh steps aside after a fifth of its time" || no "page waits: $(sort -u "$TMP/page/waits" | tr '\n' ' ')"
fi
echo "RESULTS: $pass pass $fail fail"
[ "$fail" -eq 0 ]
