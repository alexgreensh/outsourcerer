#!/usr/bin/env bash
# test_hub_queue.sh -- Mission Control's question queue: which board entries are questions (lib/hub_board.sh),
# one shared "waiting on you" rule, folds that stay put, and names and release text that say what they are.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; LIB="$HERE/../lib"; AS="$LIB/hub-assets"; PAGE="$LIB/hub.html"
export HOME="$(mktemp -d)"; trap 'rm -rf "$HOME"' EXIT
pass=0; fail=0; ok() { pass=$((pass+1)); echo "ok: $*"; }; bad() { fail=$((fail+1)); echo "FAIL: $*"; }
have() { command -v "$1" >/dev/null 2>&1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
. "$LIB/hub_board.sh"
brd() { _osrc_hub_apply_board "$(jq -cn --argjson d "$2" '{id:"p",lanes:[],decisions:$d}')" "$(jq -cn --argjson b "$1" '{board:{tasks:[{id:"T1",status:"Building"}],decisions:$b}}')" | jq -c '[.decisions[]? | [.id, .status, .q]]'; }

echo "=== board entries: question, answered, or a rule ==="
is() { [ "$2" = "$3" ] && ok "$1" || bad "$1: got $2 want $3"; }
is "answered with a"             "$(brd '[{"id":"D1","q":"Ship?","a":"yes"}]' '[]')"                               '[["D1","done","Ship?"]]'
is "answered with answer/by"     "$(brd '[{"id":"D1","q":"Ship?","answer":"yes","by":"user"}]' '[]')"              '[["D1","done","Ship?"]]'
is "status decided is settled"   "$(brd '[{"id":"D1","title":"Use jq","detail":"x","status":"decided"}]' '[]')"    '[["D1","done","Use jq"]]'
is "a bare statement is a rule"  "$(brd '[{"id":"D1","name":"No deploys","by":"user"}]' '[]')"                     '[["D1","note","No deploys"]]'
is "a question still waits"      "$(brd '[{"id":"D1","question":"Which one?","rec":"A"}]' '[]')"                   '[["D1","wait","Which one?"]]'
is "status open always waits"    "$(brd '[{"id":"D1","q":"Which?","status":"open","answer":"maybe"}]' '[]')"       '[["D1","wait","Which?"]]'
is "no text, no row"             "$(brd '[{"id":"D1","by":"user"}]' '[]')"                                         '[]'
r="$(brd '[{"id":"D1","name":"A rule"}]' '[{"id":"D1","q":"Real question?","status":"wait"}]')"
jq -e 'any(.[]; . == ["D1","wait","Real question?"]) and any(.[]; .[1] == "note" and .[0] != "D1")' >/dev/null <<<"$r" && ok "a board rule never hides a session question with the same id" || bad "id clash: $r"
r="$(brd '[{"id":"X","q":"Same?"}]' '[{"id":"D1","q":"Same?","status":"wait"}]')"
[ "$(jq length <<<"$r")" = 1 ] && ok "the same question in both places shows once" || bad "duplicate: $r"

is "a title that is an open question in the session waits" "$(brd '[{"id":"X","title":"Pick the host"}]' '[{"id":"D1","q":"Pick the host","status":"wait"}]' | jq -c 'map(.[1])')" '["wait"]'
is "and once answered there it is done" "$(brd '[{"id":"X","title":"Pick the host"}]' '[{"id":"D1","q":"Pick the host","status":"done"}]' | jq -c 'map(.[1])')" '["done"]'
is "an answer on the board counts as one" "$(brd '[{"id":"X","title":"Pick the host","a":"east"}]' '[{"id":"D1","q":"Pick the host","status":"wait"}]' | jq -c '[.[] | select(.[0] == "X") | .[1]]')" '["done"]'

echo "=== page rules ==="
grep -qF "d.status !== 'done' && d.status !== 'note'" "$PAGE" && ok "a rule never counts as waiting" || bad "notes counted"
for f in hub-queue.js; do grep -qF "assets/$f" "$PAGE" && ok "page loads $f" || bad "$f not loaded"; done
grep -qF 'assets/hub-mc4.css' "$PAGE" && grep -qF '.rail-mid { overflow-x: hidden; overflow-x: clip;' "$AS/hub-mc4.css" && ok "the sidebar cannot scroll sideways" || bad "sidebar overflow"
miss="$(python3 - "$PAGE" "$AS" <<'P'
import re,sys,glob
s=open(sys.argv[1]).read(); a=s+''.join(open(f).read() for f in glob.glob(sys.argv[2]+'/hub-*.js'))
i=s.index('const ICONS = {'); have=set(re.findall(r"^\s*'([a-z0-9-]+)':",s[i:s.index('\n  };',i)],re.M))
print(' '.join(sorted((set(re.findall(r"\b(?:ic|key)\('([a-z0-9-]+)'",a))|set(re.findall(r"'([a-z0-9-]+)'",' '.join(re.findall(r"const AFF = \{(.*?)\};",s)).replace("'Privacy'",'')))|set(x for x in re.findall(r"\['w-[a-z]+', '([a-z0-9-]*)'",s) if x))-have)))
P
)"
[ -z "$miss" ] && ok "every icon the page asks for exists" || bad "icons that draw nothing: $miss"
if command -v node >/dev/null 2>&1; then
  out="$(node - "$AS/hub-home.js" "$AS/hub-queue.js" <<'EOF' 2>&1
const fs = require('fs'), vm = require('vm'); const win = {};
const env = { window: win, document: { createTextNode: (t) => ({ t }) }, localStorage: { getItem() { throw new Error('blocked'); }, setItem() { throw new Error('blocked'); } }, setTimeout, clearTimeout };
process.argv.slice(2).forEach((f) => vm.runInNewContext(fs.readFileSync(f, 'utf8'), env));
const C = win.OSRC_HUB_CLEAN, F = win.OSRC_HUB_FOLD, ago = (h) => new Date(Date.now() - h * 3600000).toISOString();
F.set('k', true); const a = F.get('k'); F.set('k', false);
const d = (h) => ({ id: 'D1', q: 'Q?', status: 'wait', askedAt: ago(h) });
const r = { fold: a === true && F.get('k') === false && F.get('new', true) === true,
  shippedFresh: C.decOld({ status: 'shipped' }, d(1)) === false,
  // Age alone never hides a question from a running project; the export says when it is over (lib/hub_life.py).
  old: C.decOld({ status: 'shipped' }, d(24 * 8)) === true && C.decOld({ status: 'building' }, Object.assign(d(1), { left: 'talked' })) === true && C.decOld({ status: 'building' }, d(24 * 8)) === false,
  eta: ['Ship target 17:00 today', 'Friday', 'in 3 days', '~2h', 'Dec 24'].every((x) => C.shipEta(x)) && ['Billing migration and nightly sync', 'Search, the next big version', 'v0.19.2'].every((x) => C.shipEta(x) === ''),
  name: C.name('Docs Site Redesign 2026 12 09 · Docs site', 'x') === 'Docs Site Redesign · Docs site' };
console.log(Object.entries(r).map(([k, v]) => k + '=' + v).join(' '));
EOF
)"
  is "folds work with storage blocked; an ended question is old, a waiting one never is; titles are not dates; names lose folder dates" "$out" "fold=true shippedFresh=true old=true eta=true name=true"
else echo "SKIP: node not installed"; fi
if command -v node >/dev/null 2>&1; then
  out="$(node - "$PAGE" <<'EOF' 2>&1
const s = require('fs').readFileSync(process.argv[2], 'utf8'), i = s.indexOf('  const same = (a, b)'), j = s.indexOf('  const openDecs', i);
const at = new Function('answers', s.slice(i, j) + 'return answerOf;')({ 'p--D1': { choice: 'yes', question: 'Ship  it?' }, 'p--D2': { choice: 'old' } }), p = { id: 'p' };
console.log([at(p, { id: 'D1', q: 'ship it?' }), at(p, { id: 'D1', q: 'Drop the table?' }), at(p, { id: 'D2', q: 'Any?' }), at(p, { id: 'D3', q: 'x' })].map((x) => !!x).join());
EOF
)"
  is "an answer stays with its own question when a board reuses the id" "$out" "true,false,true,false"
fi
echo "=== background workers: one of a kind, one registry read ==="
have() { command -v "$1" >/dev/null 2>&1; }
_sv_num() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
eval "$(sed -n '/^_osrc_hub_mt() {/,/^}/p' "$LIB/hub.sh")"
eval "$(sed -n '/^_descendants() {/,/^}/p' "$LIB/../outsourcerer.sh")"
_state_jsonl_read() { echo r >> "$OSRC_HOME/reads"; cat "$1"; }
. "$LIB/atomic-claim.sh"; . "$LIB/hub-fast.sh"; . "$LIB/hub-history.sh"; . "$LIB/hub-truth.sh"
OSRC_HOME="$HOME/osrc"; C="$OSRC_HOME/hub/cache"; mkdir -p "$C/scr"
OSRC_SESSION_REGISTRY="$OSRC_HOME/reg.jsonl"
printf '%s\n' '{"session_id":"a","ts":"2026-01-01T00:00:00Z","cwd":"/old"}' '{"session_id":"a","ts":"2026-01-02T00:00:00Z","cwd":"/a b"}' '{"session_id":"b","ts":"2026-01-01T00:00:00Z","cwd":"/b"}' > "$OSRC_SESSION_REGISTRY"
g="$(_osrc_hub_regidx_ensure; _osrc_hub_regidx_get a | jq -r .cwd; _osrc_hub_regidx_get b | jq -r .cwd; _osrc_hub_regidx_get zz; _osrc_hub_regidx_ensure; wc -l < "$OSRC_HOME/reads" | tr -d ' ')"
is "the session index answers with the newest event from one registry read" "$(tr '\n' '|' <<<"$g")" "/a b|/b|1|"
printf '%s\n' '{"session_id":"b","ts":"2026-01-03T00:00:00Z","cwd":"/b2"}' >> "$OSRC_SESSION_REGISTRY"
is "a new registry line rebuilds it" "$(_osrc_hub_regidx_ensure; _osrc_hub_regidx_get b | jq -r .cwd)" "/b2"
_osrc_hub_worker_lock "$C/l" && r1=held; T1="$_OSRC_HUB_WTOK"; ( _osrc_hub_worker_lock "$C/l" ) && r2=held || r2=busy
printf '999999\n' > "$C/l/pid"; _osrc_hub_worker_lock "$C/l" && r3=held; T2="$_OSRC_HUB_WTOK"
_OSRC_HUB_WTOK="$T1"; _osrc_hub_worker_beat "$C/l" && r4=alive || r4=stop; _osrc_hub_worker_unlock "$C/l"; [ -d "$C/l" ] && r5=kept || r5=gone
_OSRC_HUB_WTOK="$T2"; _osrc_hub_worker_unlock "$C/l"; [ -d "$C/l" ] && r6=kept || r6=gone
is "second worker refused, dead one replaced, a replaced one stops and leaves the lock" "$r1 $r2 $r3 $r4 $r5 $r6" "held busy held stop kept gone"
_osrc_hub_history_build() { echo "+ $1" >> "$OSRC_HOME/b"; sleep 0.3; echo "- $1" >> "$OSRC_HOME/b"; }
for i in 1 2 3 4 5; do _osrc_hub_history_queue "p$i" '{}'; done; wait
is "five stale projects: five builds, never two at once" "$(grep -c '^+' "$OSRC_HOME/b") $(awk '/^\+/{n++; if (n>m) m=n} /^-/{n--} END{print m}' "$OSRC_HOME/b") $(ls -A "$C/history-q" | wc -l | tr -d ' ')" "5 1 0"
[ ! -d "$C/history.wlock" ] && ok "the history worker leaves no lock" || bad "history lock left"
_osrc_hub_history_build() { if [ "$1" = slow ]; then sleep 60 || return 1; fi; echo "$1" >> "$OSRC_HOME/b2"; }
s0="$(date +%s)"; export OSRC_HUB_EXPORT_MAX=2; _osrc_hub_history_queue slow '{}'; sleep 1; _osrc_hub_history_queue quick '{}'; wait; unset OSRC_HUB_EXPORT_MAX
is "a history build that hangs is ended, and the next one runs" "$(cat "$OSRC_HOME/b2") $([ $(( $(date +%s) - s0 )) -lt 40 ] && echo in time) $(ls -d "$C/history.wlock" 2>/dev/null)" "quick in time "
_osrc_hub_slug_ok() { return 0; }; _osrc_hub_scr_dep_epoch() { echo 0; }
_osrc_hub_raw_sv_target_screen() { echo "+" >> "$OSRC_HOME/s"; sleep 0.2; echo "-" >> "$OSRC_HOME/s"; echo working; }
echo "x 1" > "$C/scr/.wanted.1"; touch -t 202001010000 "$C/scr/.wanted.1"
for i in 1 2 3; do ( sh -c 'exit 0'; printf 'L%s 1\nM%s 1\n' "$i" "$i" > "$C/scr/.wanted.$$"; _osrc_hub_scr_flush_wanted; wait ) & sleep 0.05; done; wait
is "screen reads never run side by side" "$(awk '/^\+/{n++; if (n>m) m=n} /^-/{n--} END{print m}' "$OSRC_HOME/s")" 1
[ ! -e "$C/scr/.wanted.1" ] && [ ! -d "$C/scr/.wlock" ] && ok "a killed export's queue is swept, no lock left" || bad "litter: $(ls -A "$C/scr")"

echo "RESULT: $pass passed, $fail failed"; [ "$fail" = 0 ]
