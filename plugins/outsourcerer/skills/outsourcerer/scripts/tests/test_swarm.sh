#!/usr/bin/env bash
# test_swarm.sh — swarm hygiene (lib/swarm.sh): discoveries default to `all`, independent candidate
# stages cannot message their siblings until the judge starts, judges prefer another model family.
# Sandboxed: temp HOME + OSRC_HOME, stubbed tmux, no delegate runs. Run: nice -n 10 bash test_swarm.sh
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

TMP="$(mktemp -d "$HOME/.test-swarm.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export GIT_CEILING_DIRECTORIES="$TMP"
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc"; mkdir -p "$HOME" "$OSRC_HOME/jobs"
BIN="$TMP/bin"; mkdir -p "$BIN"
printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/tmux"; chmod +x "$BIN/tmux"   # no panes: identity comes from OSRC_JOB_DIR
export PATH="$BIN:$PATH"
for _v in $(env | sed -En 's/^((CLAUDE_|OSRC_|TMUX)[A-Za-z0-9_]*)=.*/\1/p'); do
  case "$_v" in OSRC_HOME|OSRC_MAC_LOAD_MAX_PC|OSRC_FACTORY_LANE_MB) ;; *) unset "$_v" 2>/dev/null || true ;; esac
done
unset _v

OSRC_SOURCED=1 . "$SRC" >/dev/null 2>&1 || { echo "FAIL: source"; exit 1; }
. "$HERE/../factory-flow.sh"; . "$HERE/../factory-tasks.sh"
SCRIPT_PATH="$SRC"
export OSRC_HEARTBEAT_DISABLED=1 OSRC_FACTORY_GATE=off
declare -F _swarm_family >/dev/null || { echo "FAIL: lib/swarm.sh not loaded"; exit 1; }

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }
eq()  { [ "$1" = "$2" ] && ok "$3" || bad "$3 (got '$1', want '$2')"; }

echo "== model family =="
eq "$(_swarm_family opus)" anthropic "opus is anthropic"
eq "$(_swarm_family claude-opus-5)" anthropic "claude-opus-5 is anthropic"
eq "$(_swarm_family sol)" openai "sol is openai"
eq "$(_swarm_family astra) $(_swarm_family neon)" "openai google" "astra is openai, neon is google"
eq "$(_swarm_family gpt-5.6-terra)" openai "gpt-5.6-terra is openai"
eq "$(_swarm_family gemini-pro)" google "gemini-pro is google"
eq "$(_swarm_family z-ai/glm-5.2)" zhipu "vendor prefix dropped: z-ai/glm-5.2 is zhipu"
eq "$(_swarm_family glm-5-2)" zhipu "glm-5-2 is zhipu"
eq "$(_swarm_family kimi-k3)" moonshot "kimi-k3 is moonshot"
eq "$(_swarm_family swe-1-7)" cognition "swe-1-7 is cognition"
eq "$(_swarm_family deepseek/deepseek-v4-pro)" deepseek "deepseek is deepseek"
[ "$(_swarm_family foo-1)" != "$(_swarm_family bar-1)" ] && ok "two unknown models are different families" || bad "unknowns collapsed"
eq "$(_swarm_family '')" "" "empty model has no family"

echo "== judge pick =="
eq "$(_swarm_judge_pick sol "zhipu moonshot" sol opus)" sol "judge already outside the input families keeps its model"
eq "$(_swarm_judge_pick sol "openai" sol terra opus gemini-pro)" opus "same-family judge moves to the first other-family candidate"
_ff_excluded() { [ "$1" = opus ]; }
eq "$(_swarm_judge_pick sol "openai" sol opus gemini-pro)" gemini-pro "an excluded candidate is skipped"
unset -f _ff_excluded
out="$(_swarm_judge_pick sol "openai" sol terra)"; rc=$?
[ "$out" = sol ] && [ "$rc" = 1 ] && ok "no other family available: keeps the pick and says so (rc 1)" || bad "no-alt: out=$out rc=$rc"

echo "== judge apply at dispatch (task store) =="
mkplan() { mkdir -p "$OSRC_HOME/plans/$1/tasks"; printf '{"name":"%s"}\n' "$1" > "$OSRC_HOME/plans/$1/plan.json"; }
task() { printf '%s\n' "$3" > "$OSRC_HOME/plans/$1/tasks/$2.json"; }
mkplan pj
task pj t1 '{"id":"t1","state":"done","model":"gpt-5.5","deps":[]}'
task pj t2 '{"id":"t2","state":"done","model":"sol","deps":[]}'
task pj t3 '{"id":"t3","state":"todo","model":"sol","deps":["t1","t2"],"require_verdict":true,"fallback":["sol","opus","gemini-pro"]}'
task pj t4 '{"id":"t4","state":"todo","model":"sol","deps":["t1"],"fallback":["sol","opus"]}'
m="$(_swarm_judge_apply pj t3 "$(_task_get pj t3)" sol 2>/dev/null)"
eq "$m" opus "reviewer over openai builders is dispatched on opus"
eq "$(jq -r .model "$OSRC_HOME/plans/pj/tasks/t3.json")" opus "the switch is stored on the task"
jq -e '.judge_family_note | test("inputs unknown, planned openai")' "$OSRC_HOME/plans/pj/tasks/t3.json" >/dev/null && ok "the task records why the judge moved" || bad "no judge_family_note"
eq "$(_swarm_judge_apply pj t4 "$(_task_get pj t4)" sol 2>/dev/null)" sol "a non-judge stage is never moved"

echo "== automatic review family =="
# On the old code t5 stays empty, every guard case lacks a reason, and
# task show has no family evidence even when the final job differs.
mkdir -p "$OSRC_JOBS/build" "$OSRC_JOBS/check"
printf '{"model":"opus"}\n' > "$OSRC_JOBS/build/meta.json"
OSRC_JOB_DIR="$OSRC_JOBS/build" _job_child=1 _swarm_record_route sol
task pj t1 '{"id":"t1","state":"done","model":"opus","job":"build","deps":[]}'
task pj t2 '{"id":"t2","state":"done","actual_model":"gemini-pro","deps":[]}'
review_task='{"id":"t5","plan":"pj","title":"review","state":"todo","shape":"scout","model":"","deps":["t1","t2"]}'
task pj t5 "$review_task"
pick_review() (
  local PROVIDER=devin
  _fallback_shortlist() { printf '%s\n' 'sol|gpt-5.6-sol|cx' 'gemini-pro|gemini-pro|gm' 'sonnet|sonnet|cc' 'opus|opus|cc'; }
  _model_excluded() { [ "$guard" = excluded ] && [ "$1" = opus ]; }
  _fallback_lane_ready() { [ "$guard" != missing ]; }
  _osrc_harness_detected() { [ "$guard" != logout ]; }
  _osrc_limit_gate() { [ "$guard" != limit ] || exit 9; }
  _osrc_cap_gate() { [ "$guard" != cap ] || exit 9; }
  _quota_gate() { [ "$guard" != quota ]; }
  osrc_lane_billing() { case "$guard" in unknown|metered) echo "$guard" ;; *) echo subscription ;; esac; }
  _osrc_account_select() { :; }
  _swarm_judge_apply pj t5 "$(_task_get pj t5)" "${1:-}" 2>"$TMP/family-note"
)
guard=clear
eq "$(pick_review)" opus "default sees the hop and both input families and skips the weaker outsider"
eq "$(_task_get pj t5 | jq -r .builder_family)" 'openai google' "job route wins over requested model"
for guard in missing logout limit cap quota excluded unknown metered; do
  task pj t5 "$review_task"
  result="$(pick_review)"
  [ -z "$result" ] && grep -q 'no ready other family' "$TMP/family-note" \
    && ok "$guard leaves the router in control with a reason" || bad "$guard: $result / $(cat "$TMP/family-note")"
done
guard=clear
task pj t5 "$(jq '.title="audit" | .require_verdict=true | .model="sol" | .model_pinned=false' <<<"$review_task")"
eq "$(pick_review sol)" opus "an unpinned verdict reviewer gets a new family without a fallback list"
task pj t5 "$(jq '.title="audit" | .judge=true | .model="sol" | .fallback=["sol"]' <<<"$review_task")"
[ "$(pick_review sol)" = sol ] && grep -q 'pinned sol' "$TMP/family-note" && ok "a flow primary alone is pinned" || bad "singleton flow pin"
task pj t5 "$(jq '.judge=true | .model="terra"' <<<"$review_task")"
[ "$(pick_review terra)" = terra ] && grep -q 'pinned terra' "$TMP/family-note" && ok "explicit pin is noted" || bad "pin lost or silent"
[ -z "$(pick_review '')" ] && grep -q 'terra is excluded now' "$TMP/family-note" && ok "a pin never brings an excluded model back" || bad "excluded pin restored"
task pj t5 "$review_task"
[ -z "$(OSRC_REVIEW_OTHER_FAMILY=0 pick_review)" ] && grep -q 'choice off' "$TMP/family-note" && ok "opt out is visible" || bad "switch ignored"
task pj t5 "$(jq '.deps+=["t99"]' <<<"$review_task")"
[ -z "$(pick_review)" ] && grep -q 'input family unknown' "$TMP/family-note" && ok "missing input stays unknown" || bad "missing builder guessed"
task pj t5 "$(jq '.judge=true | .builder_family="openai google" | .job="check" | .state="done" | .model="opus"' <<<"$review_task")"
printf '{"model":"opus","actual_model":"terra"}\n' > "$OSRC_JOBS/check/meta.json"
eq "$(_task_cli_show t5 --plan pj --json | jq -r .review_family)" 'same family' "task show follows a reviewer hop too"
eq "$(_swarm_hub_note check '' pj/t5)" ' · Review family: same family' "Mission Control shows the same plan fact"
eq "$(_swarm_fields 'openai unknown' opus | jq -r .review_family)" unknown "partial input evidence cannot prove independence"
eq "$(_swarm_fields openai mystery | jq -r .review_family)" unknown "an unknown alias never proves independence"
task pj t5 "$review_task"
result="$( _task_update() { return 1; }; pick_review sol )"
[ "$result" = sol ] && grep -q 'could not check' "$TMP/family-note" && ok "failed write preserves dispatch" || bad "failed family update did not preserve the pick"

echo "== flows carry the flags =="
REPO="$TMP/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q; git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
( cmd_flow run best-of-n --plan bon --repo "$REPO" --var goal=g --var n=3 >/dev/null 2>&1 ) || bad "best-of-n flow run failed"
L="$(_task_list bon)"
eq "$(printf '%s' "$L" | jq '[.[] | select(.independent == true)] | length')" 3 "best-of-n: the 3 candidates are independent"
printf '%s' "$L" | jq -e '.[3].judge == true and .[3].independent == false' >/dev/null && ok "best-of-n: compare is a judge, not independent" || bad "compare flags: $(printf '%s' "$L" | jq -c '.[3]')"
( cmd_flow run council-build --plan cb --repo "$REPO" --var goal=g >/dev/null 2>&1 ) || bad "council flow run failed"
eq "$(_task_list cb | jq -r '[.[] | select(.independent == true) | .flow.stage] | join(",")')" "advise-a,advise-b" "council-build: both advisors are independent"
mkdir -p "$OSRC_HOME/flows"
printf '{"name":"badflag","stages":[{"id":"a","prompt":"p","independent":"yes"}]}\n' > "$OSRC_HOME/flows/badflag.json"
if declare -F _ff_flow_path >/dev/null && _ff_flow_path badflag >/dev/null 2>&1; then
  ( _ff_flow_load badflag >/dev/null 2>&1 ) && bad "a non-boolean independent flag was accepted" || ok "a non-boolean independent flag is refused"
else
  bad "user flow dir not found by _ff_flow_path (test fixture path wrong)"
fi

echo "== brief note =="
t1="$(_task_list bon | jq -c '.[0]')"
b="$(_task_brief bon t1 2>/dev/null)"; body="$(cat "$b" 2>/dev/null)"
case "$body" in *"## Work independently"*) ok "an independent candidate's brief says to work independently" ;; *) bad "brief lacks the independence note: $b" ;; esac
t4="$(_task_list bon | jq -c '.[3]')"
eq "$(_swarm_brief_note bon "$t4")" "" "a judge's brief carries no independence note"

echo "== lane msg: discoveries default to all; independent siblings are held apart =="
SID=sid-O
mkdir -p "$OSRC_HOME/owners/$SID"
for l in laneA laneB laneC; do mkdir -p "$OSRC_JOBS/$l"; : > "$OSRC_HOME/owners/$SID/$l"; done
mkplan ind
task ind t1 '{"id":"t1","state":"running","independent":true,"flow_expansion":"g1","job":"laneA","jobs":["laneA"],"deps":[]}'
task ind t2 '{"id":"t2","state":"running","independent":true,"flow_expansion":"g1","job":"laneB","jobs":["laneB"],"deps":[]}'
task ind t3 '{"id":"t3","state":"todo","judge":true,"flow_expansion":"g1","job":"","jobs":[],"deps":["t1","t2"]}'
as() { local l="$1"; shift; ( OSRC_JOB_DIR="$OSRC_JOBS/$l" "$@" ); }
box() { jq -r .text "$OSRC_HOME/msgs/$1.jsonl" 2>/dev/null; }

as laneC osrc_lane_msg "parser bug is in tokenize()" >/dev/null 2>&1
for r in orchestrator laneA laneB; do
  case "$(box $r)" in *"parser bug"*) ok "one-argument msg from laneC reaches $r (default all)" ;; *) bad "default-all missed $r" ;; esac
done
( as laneC osrc_lane_msg laneA "direct handshake" >/dev/null 2>&1 ) && case "$(box laneA)" in *"direct handshake"*) ok "a lane can still address one lane" ;; *) bad "direct msg lost" ;; esac

( as laneA osrc_lane_msg laneB "peek at my approach" >/dev/null 2>&1 ); rc=$?
[ "$rc" -ne 0 ] && ok "direct msg between independent siblings is refused" || bad "sibling DM went through"
case "$(box laneB)" in *"peek at my approach"*) bad "sibling DM reached laneB" ;; *) ok "nothing written to the sibling's box" ;; esac

as laneA osrc_lane_msg "candidate A found the root cause" >/dev/null 2>&1
case "$(box orchestrator)" in *"candidate A found"*) ok "independent broadcast still reaches the orchestrator" ;; *) bad "orchestrator missed it" ;; esac
case "$(box laneC)" in *"candidate A found"*) ok "independent broadcast reaches a non-sibling lane" ;; *) bad "laneC missed it" ;; esac
case "$(box laneB)" in *"candidate A found"*) bad "independent broadcast leaked to its sibling" ;; *) ok "independent broadcast skips the sibling" ;; esac

jq '.state = "running"' "$OSRC_HOME/plans/ind/tasks/t3.json" > "$TMP/t3" && mv "$TMP/t3" "$OSRC_HOME/plans/ind/tasks/t3.json"
( as laneA osrc_lane_msg laneB "judging started, compare notes" >/dev/null 2>&1 )
case "$(box laneB)" in *"compare notes"*) ok "once the judge starts, siblings can talk again" ;; *) bad "still blocked after judging started" ;; esac

echo
echo "test_swarm: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
