# lib_factory_flow_env.sh -- the fixtures test_factory_flow.sh and test_factory_flow_l5.sh share: a private
# HOME and OSRC_HOME, the engine, the task store, the fake job seam and the plan helpers. Not a suite.
# The task store (Track B) and done contract / land (Track C) are SHIMMED here, in the tests only,
# against the contract's function names and data model. Jobs are fake job dirs (status files),
# never real model calls.
export OSRC_FREE_CATALOG_CHECK=0   # offline Free rule, never this machine's own Devin catalog

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
FLOW="$HERE/../factory-flow.sh"
[ -f "$SRC" ] && [ -f "$FLOW" ] || { echo "FAIL: cannot find $SRC or $FLOW"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

TMP="$(mktemp -d "$HOME/.test-factory-flow.XXXXXX")"
export GIT_CEILING_DIRECTORIES="$TMP"
HOME="$TMP/home"; export HOME; mkdir -p "$HOME"
export OSRC_HOME="$TMP/state"; mkdir -p "$OSRC_HOME/jobs"
SLEEPERS=""
trap 'for p in $SLEEPERS; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
pass=0; fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1
. "$FLOW"
export OSRC_HEARTBEAT_DISABLED=1
# Load and disk vary per machine: the scheduler gate is tested on its own below, off elsewhere.
export OSRC_FACTORY_GATE=off
# Free disk on the host never decides a result: the suite sees a roomy disk, and the disk-floor
# checks in the L5 part set their own free-space numbers.
_osrc_free_kb() { echo $(( 500 * 1048576 )); }

# ------------------------------------------------------------------ task store (Track B)
# When factory-tasks.sh sits next to the engine (after integration) the REAL task store is used and
# only its launch seam (_task_bg_launch) is faked. Otherwise these shims mirror B's documented API:
# _task_new, _task_view (.derived/.blocked_by), _task_update (guarded, held/failed -> wake),
# _task_dispatch (claim + attempts+1, brief with "Earlier attempt", launch failure -> task failed).
REAL_B=0
if [ -f "$HERE/../factory-tasks.sh" ]; then . "$HERE/../factory-tasks.sh"; REAL_B=1; fi
echo "INFO: task store under test: $([ "$REAL_B" = 1 ] && echo 'real factory-tasks.sh' || echo 'test shims')"
if [ "$REAL_B" = 0 ]; then
_plan_dir() { printf '%s\n' "$OSRC_HOME/plans/$1"; }
_plan_resolve() {
  local p="${1:-}"; [ -n "$p" ] || p="$(cat "$OSRC_HOME/plans/current" 2>/dev/null)"
  [ -n "$p" ] || die "no plan"; printf '%s\n' "$p"
}
_task_get() { cat "$OSRC_HOME/plans/$1/tasks/$2.json" 2>/dev/null; }
_task_update() {
  local plan="$1" tid="$2" filter="$3" f old new tmp; shift 3
  f="$OSRC_HOME/plans/$plan/tasks/$tid.json"; [ -f "$f" ] || return 1
  old="$(jq -r .state "$f")"
  tmp="$(jq -e "$@" "($filter) | .updated = \"now\"" "$f" 2>/dev/null)" || return 1
  printf '%s\n' "$tmp" > "$f.tmp" && mv -f "$f.tmp" "$f" || return 1
  new="$(jq -r .state "$f")"
  if [ "$old" != "$new" ]; then
    printf '{"task":"%s","event":"state","from":"%s","to":"%s"}\n' "$tid" "$old" "$new" >> "$OSRC_HOME/plans/$plan/events.jsonl"
    case "$new" in held|failed)
      _wake_append "$(jq -cn --arg id "factory.$plan.$tid.$new.$RANDOM" --arg p "$plan" --arg t "$tid" --arg s "$new" \
        '{event_id:$id,kind:"factory-task",plan:$p,task:$t,state:"blocked",task_state:$s,task_summary:"x"}')" >/dev/null 2>&1 ;;
    esac
  fi
  return 0
}
_task_list() { local d="$OSRC_HOME/plans/$1/tasks"; if ls "$d"/t*.json >/dev/null 2>&1; then jq -s 'sort_by(.id | ltrimstr("t") | tonumber)' "$d"/t*.json; else echo '[]'; fi; }
_task_view() {
  _task_list "$1" | jq -c '(map({key: .id, value: .state}) | from_entries) as $s
    | map(. as $t | ([($t.deps // [])[] | {id: ., state: ($s[.] // "missing")} | select(.state != "done")]) as $bl
          | . + {blocked_by: $bl, derived: (if $t.state == "todo" then (if ($bl | length) == 0 then "ready" else "blocked" end) else $t.state end)})'
}
_task_ready() { _task_view "$1" | jq -r '.[] | select(.derived == "ready") | .id'; }
_task_event() { printf '{"task":"%s","event":"%s","note":"%s"}\n' "$2" "$3" "${4:-}" >> "$OSRC_HOME/plans/$1/events.jsonl"; }
_task_new() {
  local plan="$1" fields="$2" n d
  d="$OSRC_HOME/plans/$plan/tasks"; mkdir -p "$d"
  for x in $(printf '%s' "$fields" | jq -r '(.deps // [])[]'); do [ -f "$d/$x.json" ] || { echo "missing dep $x" >&2; return 1; }; done
  n="$(ls "$d" | sed -n 's/^t\([0-9]*\)\.json$/\1/p' | sort -n | tail -1)"; n="t$(( ${n:-0} + 1 ))"
  jq -n --arg id "$n" --arg plan "$plan" --argjson f "$fields" '
    {schema:1,title:"",shape:"scout",state:"todo",deps:[],prompt:"",spec:"",check:"",verb:"",model:"",provider:"",deliver:"local",
     retries:1,attempts:0,job:"",jobs:[],worktree:"",branch:"",base_sha:"",head_sha:"",hold:{reason:"",until:"",answer:""},
     result:"",evidence:"",flow:{name:"",stage:""}} * $f | .id = $id | .plan = $plan
    | if .prompt == "" then .prompt = .title else . end' > "$d/$n.json" || return 1
  mkdir -p "$d/$n"; echo "$n"
}
_task_brief() {
  local plan="$1" tid="$2" t f
  t="$(_task_get "$plan" "$tid")"; f="$OSRC_HOME/plans/$plan/tasks/$tid/brief.md"; mkdir -p "${f%/*}"
  { printf '%s\n\n' "$(printf '%s' "$t" | jq -r .prompt)"
    [ "$(printf '%s' "$t" | jq -r .hold.answer)" != "" ] && printf '## Decision from the captain\n\n%s\n\n' "$(printf '%s' "$t" | jq -r .hold.answer)"
    if [ "$(printf '%s' "$t" | jq -r .attempts)" -gt 0 ] && [ -n "$(printf '%s' "$t" | jq -r .result)" ]; then
      printf '## Earlier attempt\n\nWhat went wrong: %s\n' "$(printf '%s' "$t" | jq -r .result)"; fi; } > "$f"
  echo "$f"
}
_task_dispatch() {
  local plan="$1" tid="$2" jid
  _task_update "$plan" "$tid" 'if .state != "todo" then error("no") else .state = "running" | .attempts += 1 | .job = "" end' || { echo "not ready" >&2; return 1; }
  _task_brief "$plan" "$tid" >/dev/null
  jid="$( export OSRC_TASK_REF="$plan/$tid"; _task_bg_launch "$PWD" run "x" )" || {
    _task_update "$plan" "$tid" '.state = "failed" | .result = $r' --arg r "the worker did not launch"; echo "launch failed" >&2; return 1; }
  _task_update "$plan" "$tid" '.job = $j | .jobs += [$j]' --arg j "$jid"
  echo "$jid"
}
fi
# The launch seam (both modes): a FAKE job whose status comes from $TMP/outcomes/<tid>, one line per
# attempt (done | failed | blocked | running). Copies the brief the worker would have received.
_task_bg_launch() {
  local ref="${OSRC_TASK_REF:-}" plan tid n out job
  plan="${ref%%/*}"; tid="${ref#*/}"
  [ -f "$TMP/dispatch-refuse-$tid" ] && { echo "ERROR: lane is down for $tid" >&2; return 1; }
  [ -f "$TMP/slow-$plan-$tid" ] && sleep "$(cat "$TMP/slow-$plan-$tid")"
  n=$(( $(cat "$TMP/count-$plan-$tid" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$TMP/count-$plan-$tid"
  echo "$plan/$tid" >> "$TMP/launches"
  out="$(sed -n "${n}p" "$TMP/outcomes/$tid" 2>/dev/null)"; [ -n "$out" ] || out=done
  job="$(date +%Y%m%d-%H%M%S)-$plan$tid$n$RANDOM"; job="$(printf '%s' "$job" | tr -cd '0-9A-Za-z-')"
  mkdir -p "$OSRC_JOBS/$job"
  printf '%s\n' "$out" > "$OSRC_JOBS/$job/status"
  date +%s > "$OSRC_JOBS/$job/started_at"
  [ "$out" = running ] && printf '%s\n' "$$" > "$OSRC_JOBS/$job/pid"
  [ "$out" = failed ] && printf 'exit-nonzero:rc=1\n' > "$OSRC_JOBS/$job/reason"
  # Worker output: per-attempt file first (lasttxt-<plan>-<tid>-<n>), then the per-task one. A
  # nolast-<tid> marker leaves last.txt empty and puts the text in out.log only.
  local lt="$TMP/lasttxt-$plan-$tid-$n"; [ -f "$lt" ] || lt="$TMP/lasttxt-$tid"
  if [ -f "$TMP/nolast-$tid" ]; then : > "$OSRC_JOBS/$job/last.txt"; cat "$lt" > "$OSRC_JOBS/$job/out.log" 2>/dev/null
  else printf 'result of %s attempt %s\n%s\n' "$tid" "$n" "$(cat "$lt" 2>/dev/null)" > "$OSRC_JOBS/$job/last.txt"; fi
  local a prevm="" usedm=""; for a in "$@"; do [ "$prevm" = "-m" ] && usedm="$a"; prevm="$a"; done
  echo "$plan/$tid ${usedm:-none}" >> "$TMP/models"
  cp "$OSRC_HOME/plans/$plan/tasks/$tid/brief.md" "$TMP/brief-$plan-$tid-$n" 2>/dev/null
  echo "$job"
}
# ------------------------------------------------------------------ Track C shims (test only, both modes:
# the real done contract needs real worktrees + commits; track C tests it on its own)
_factory_done_check() {
  echo "$1/$2" >> "$TMP/donechecks"
  if [ -f "$TMP/donefail-$2" ]; then echo "no commits beyond base"; return 1; fi
  if _task_get "$1" "$2" | jq -e '.shape=="ship"' >/dev/null; then
    local branch
    branch="$(_task_get "$1" "$2" | jq -r '.branch // ""')"
    [ -z "$branch" ] || git -C "$REPO" branch "$branch" HEAD 2>/dev/null || git -C "$REPO" rev-parse --verify "$branch" >/dev/null || return 1
    _task_update "$1" "$2" '.head_sha=$head' --arg head "$(git -C "$REPO" rev-parse HEAD)" || return 1
  fi
  echo "done: job finished"; return 0
}
cmd_land() { echo "$1" >> "$TMP/landed"; echo "$*" >> "$TMP/landargs"; [ -f "$TMP/landfail-$1" ] && { echo "merge breaks check"; return 1; }; _task_update "$3" "$1" '.landed = true' >/dev/null; echo "landed $1"; return 0; }

REPO="$TMP/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q; git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
REPO="$(cd "$REPO" && pwd -P)"
mkplan() {   # <plan> then lines "tid|deps-csv|shape|retries"
  local plan="$1" line tid deps shape retries
  mkdir -p "$OSRC_HOME/plans/$plan/tasks"
  jq -n --arg n "$plan" --arg r "$REPO" --arg b "$(git -C "$REPO" symbolic-ref --short HEAD)" '{schema:1,name:$n,goal:"g",repo:$r,base_branch:$b,created:"x",updated:"x"}' > "$OSRC_HOME/plans/$plan/plan.json"
  shift
  for line in "$@"; do
    IFS='|' read -r tid deps shape retries <<EOF
$line
EOF
    jq -n --arg id "$tid" --arg plan "$plan" --arg deps "$deps" --arg shape "${shape:-scout}" --argjson r "${retries:-1}" \
      '{schema:1,id:$id,plan:$plan,title:("task " + $id),shape:$shape,state:"todo",deps:($deps | split(",") | map(select(. != ""))),
        prompt:("do " + $id),spec:(if $shape == "ship" then "change a.txt" else "" end),check:"",verb:"run",model:"",provider:"",deliver:"local",retries:$r,attempts:0,
        job:"",jobs:[],worktree:"",branch:"",base_sha:"",head_sha:"",hold:{reason:"",until:"",answer:""},result:"",evidence:"",
        flow:{name:"",stage:""},created:"x",updated:"x"}' > "$OSRC_HOME/plans/$plan/tasks/$tid.json"
  done
}
st() { _task_get "$1" "$2" | jq -r .state; }
wakes() { cat "$OSRC_WAKE_QUEUE" 2>/dev/null | grep -c "$1" | tr -d ' '; }
twakes() { cat "$OSRC_WAKE_QUEUE" 2>/dev/null | grep '"kind":"factory-task"' | grep "\"plan\":\"$1\"" | grep "\"task\":\"$2\"" | grep -c "\"task_state\":\"$3\"" | tr -d ' '; }
mkdir -p "$TMP/outcomes"
setlt() { printf '%s\n' "$3" > "$TMP/lasttxt-$1-$2-${4:-1}"; }   # <plan> <tid> <text> [attempt]
