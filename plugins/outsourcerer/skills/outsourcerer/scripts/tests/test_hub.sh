#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# sealed-run-requires: network
# test_hub.sh -- Mission Control: `hub export` SCHEMA output from seeded OSRC_HOME,
# `hub serve` local server (token gate, answers round-trip, refresh, loopback only),
# and the LOADER.md symlink fallback (lib functions load when invoked via a symlink).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
[ -f "$SRC" ] || { echo "FAIL: cannot find $SRC"; exit 1; }
bash -n "$SRC" || { echo "FAIL: bash -n failed for $SRC"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

# Honor the runner's writable scratch directory, including in a read-only checkout.
TMP="$(mktemp -d "${TMPDIR%/}/.hub-test.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" OSRC_HOME="$TMP/osrc" XDG_CONFIG_HOME="$TMP/xdg"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1 OUTSOURCERER_DEPTH=0 OSRC_CATALOG_VALIDATE=0
mkdir -p "$HOME" "$OSRC_HOME" "$XDG_CONFIG_HOME"
printf '[user]\n\tname = t\n\temail = t@t\n' > "$GIT_CONFIG_GLOBAL"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

OSRC="$SRC"
run() { OSRC_HOME="$OSRC_HOME" bash "$OSRC" "$@"; }

echo "=== seed state ==="
mkdir -p "$OSRC_HOME/owners/sess-1" "$OSRC_HOME/jobs/job-1" "$OSRC_HOME/remote" \
         "$OSRC_HOME/hub/decisions" "$OSRC_HOME/hub/projects"
echo done > "$OSRC_HOME/jobs/job-1/status"
jq -cn '{provider:"devin",model:"swe-2",lane:"devin",verb:"run"}' > "$OSRC_HOME/jobs/job-1/meta.json"
echo 'report only' > "$OSRC_HOME/jobs/job-1/task_ref" 2>/dev/null || true
touch "$OSRC_HOME/owners/sess-1/job-1"
# A remote lane owned by the same session.
jq -cn '{id:"lane-9",branch:"outsourcerer/lane-9",repo:"alexgreensh/demo",transport:"git",
         url:"https://github.com/alexgreensh/demo",head:"0123456789abcdef0123456789abcdef01234567",
         head_msg:"wip: lane nine",head_ready:false,last_poll_ts:1,last_push_ts:(now|floor)}' \
  > "$OSRC_HOME/remote/lane-9.json"
touch "$OSRC_HOME/owners/sess-1/lane-9"
# Decisions + card for sess-1.
cat > "$OSRC_HOME/hub/decisions/sess-1.json" <<'EOF'
[{"id":"D1","q":"Ship the hub?","short":"Ship hub?","options":["yes","not yet"],"weight":"High","affects":["page"]}]
EOF
cat > "$OSRC_HOME/hub/projects/sess-1.json" <<'EOF'
{"name":"Mission Control","tagline":"one page for every lane","order":1,"repo":"alexgreensh/outsourcerer","status":"building","pct":40}
EOF
# Fresh L7 rate-limits artifact: 5h nearly out, weekly fine, both resetting later.
NOW="$(date +%s)"
jq -cn --argjson t "${NOW}000" --argjson r5 "$((NOW+7200))" --argjson r7 "$((NOW+400000))" \
  '{five_hour:{used_percentage:95,resets_at:$r5},seven_day:{used_percentage:40,resets_at:$r7},timestamp:$t,source:"statusline"}' \
  > "$OSRC_HOME/rate-limits.json"
# Detection is per-user (installed AND logged in): fake binaries + ~/.env so the
# limits rows are deterministic regardless of what this machine really has.
mkdir -p "$TMP/bin"
for b in claude devin agy ollama; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$b"; chmod +x "$TMP/bin/$b"; done
export PATH="$TMP/bin:$PATH"
echo 'OPENROUTER_API_KEY=test-only' > "$HOME/.env"

echo "=== hub export ==="
out="$(run hub export 2>"$TMP/export.err")" || { bad "hub export exited nonzero: $(cat "$TMP/export.err")"; echo "RESULTS: $pass pass $fail fail"; exit 1; }
echo "$out" | jq -e '.generated_at | type == "number"' >/dev/null && ok "generated_at is a unix ts" || bad "generated_at missing/not number"
echo "$out" | jq -e '.projects | type == "array" and length >= 1' >/dev/null && ok "projects array non-empty" || bad "no projects in export"

proj="$(echo "$out" | jq -c '.projects[] | select(.id=="sess-1")')"
[ -n "$proj" ] || { bad "sess-1 project missing"; echo "RESULTS: $pass pass $fail fail"; exit 1; }
echo "$proj" | jq -e '.name == "Mission Control" and .tagline == "one page for every lane" and .repo == "alexgreensh/outsourcerer" and .status == "building" and .pct == 40 and .reported.pct == 40 and .source == "live"' >/dev/null \
  && ok "card fields applied from projects file; a fresh reported pct (40) stays, never one from lane counts" || bad "card fields wrong: $proj"
echo "$proj" | jq -e '.lanes | map(.id) | sort == ["job-1","lane-9"]' >/dev/null \
  && ok "lanes: job + remote lane both present" || bad "lanes wrong: $(echo "$proj" | jq -c .lanes)"
echo "$proj" | jq -e '.lanes[] | select(.id=="job-1") | .status == "Done" and .pct == 100' >/dev/null \
  && ok "done job lane maps to Done/100" || bad "job lane status wrong"
echo "$proj" | jq -e '.decisions[0].id == "D1" and .decisions[0].status == "wait" and .decisions[0].weight == "High"' >/dev/null \
  && ok "decision normalized (id/status/weight)" || bad "decision shape wrong"
echo "$proj" | jq -e '.exported_at | type == "number"' >/dev/null && ok "project exported_at present" || bad "exported_at missing"
# Item 14 stale alarm needs a machine-readable updatedAt (ISO, from input mtimes).
echo "$proj" | jq -e '.updatedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' >/dev/null \
  && ok "project updatedAt is an ISO timestamp" || bad "updatedAt missing/not ISO: $(echo "$proj" | jq -c '.updatedAt')"
# A card whose inputs are all old must export an old updatedAt (not export time).
cat > "$OSRC_HOME/hub/projects/stale-1.json" <<'EOF'
{"name":"Stale Board","tagline":"has not moved in two hours","order":9}
EOF
touch -t "$(date -v-2H '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '2 hours ago' '+%Y%m%d%H%M.%S')" "$OSRC_HOME/hub/projects/stale-1.json"   # touch -t reads LOCAL time
outs="$(run hub export 2>/dev/null)"
sproj="$(echo "$outs" | jq -c '.projects[] | select(.id=="stale-1")')"
sage="$(echo "$sproj" | jq -r '(.updatedAt | sub("Z$";"+00:00")) + " epoch"' 2>/dev/null)"
sepoch="$(date -u -j -f '%Y-%m-%dT%H:%M:%S%z' "$(echo "$sproj" | jq -r '.updatedAt | sub("Z$";"+0000")')" '+%s' 2>/dev/null \
  || date -u -d "$(echo "$sproj" | jq -r '.updatedAt')" '+%s' 2>/dev/null)"
{ [ -n "$sepoch" ] && [ $(( $(date +%s) - sepoch )) -gt 2700 ]; } \
  && ok "stale-1 updatedAt is >45min old (not export time)" || bad "stale-1 updatedAt not old enough: $sage"
# Item 15: shipped status flows through so the rail can file it under "Shipped".
cat > "$OSRC_HOME/hub/projects/shipped-1.json" <<'EOF'
{"name":"Done Board","tagline":"went live last week","order":8,"status":"shipped","pct":100}
EOF
outs="$(run hub export 2>/dev/null)"
echo "$outs" | jq -e '.projects[] | select(.id=="shipped-1") | .status == "shipped"' >/dev/null \
  && ok "shipped status flows through the export" || bad "shipped-1 status wrong"

# Item 16: Hebrew + CJK must round-trip the export as real UTF-8 (not \uXXXX-escaped
# bytes that jq -r can't render or a mangled latin-1 pass-through).
cat > "$OSRC_HOME/hub/projects/i18n-1.json" <<'EOF'
{"name":"שליטה ミッション","tagline":"한 페이지 — 每条通道","order":7,"status":"building","pct":12}
EOF
cat > "$OSRC_HOME/hub/decisions/i18n-1.json" <<'EOF'
[{"id":"DI1","q":"לשלוח עכשיו?","short":"送る?","options":["כן","아직","まだ"],"weight":"High","affects":["דף","ページ"]}]
EOF
outs="$(run hub export 2>/dev/null)"
iproj="$(echo "$outs" | jq -c '.projects[] | select(.id=="i18n-1")')"
echo "$iproj" | jq -e '.name == "שליטה ミッション" and .tagline == "한 페이지 — 每条通道"' >/dev/null \
  && ok "Hebrew+Japanese+Korean+Chinese round-trip as UTF-8" || bad "i18n name/tagline mangled: $(echo "$iproj" | jq -c '{name,tagline}')"
echo "$iproj" | jq -e '.decisions[0].q == "לשלוח עכשיו?" and .decisions[0].options == ["כן","아직","まだ"]' >/dev/null \
  && ok "decision Hebrew/Japanese/Korean round-trips" || bad "i18n decision mangled: $(echo "$iproj" | jq -c '.decisions')"

echo "=== hub export: limits ==="
lim="$(echo "$out" | jq -c '.limits')"
echo "$lim" | jq -e 'type == "array" and length >= 4' >/dev/null && ok "limits array present" || bad "limits missing: $lim"
echo "$lim" | jq -e 'all(.[]; (.name | type == "string") and (.state | IN("ok","low","out","wait","unknown")) and (.order | type == "number"))' >/dev/null \
  && ok "every limit row has name/state ok|low|out|wait|unknown/order" || bad "limit row shape wrong: $lim"
echo "$lim" | jq -e '.[] | select(.id=="claude-5h") | .state == "wait" and (.left | test("left")) and (.renews | type == "string") and (.updated | type == "string")' >/dev/null \
  && ok "claude-5h: 95% used with reset -> wait with left/renews/updated" || bad "claude-5h row wrong: $(echo "$lim" | jq -c '.[]|select(.id=="claude-5h")')"
echo "$lim" | jq -e '.[] | select(.id=="claude-weekly") | .state == "ok"' >/dev/null \
  && ok "claude-weekly: 40% used -> ok" || bad "claude-weekly row wrong"
# Item 15: metered rows carry updatedAt (ISO) so the rail stamp can go stale.
echo "$lim" | jq -e '.[] | select(.id=="claude-5h") | .updatedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' >/dev/null \
  && ok "claude-5h carries updatedAt (ISO)" || bad "claude-5h updatedAt missing: $(echo "$lim" | jq -c '.[]|select(.id=="claude-5h")|{updated,updatedAt}')"
# Finding 5, revised by MC3: one clock, the viewer's local time, never a UTC label.
echo "$lim" | jq -e '.[] | select(.id=="claude-5h") | .updated | test("^[0-2][0-9]:[0-5][0-9]$")' >/dev/null \
  && ok "limit row checked-time is local HH:MM" || bad "limit row updated not local HH:MM: $(echo "$lim" | jq -c '.[]|select(.id=="claude-5h")|.updated')"
echo "$proj" | jq -e '.updated | test("UTC") | not' >/dev/null \
  && ok "project stamp is local, no UTC label" || bad "project updated still UTC: $(echo "$proj" | jq -c .updated)"
echo "$lim" | jq -e '.[] | select(.id=="openrouter") | .paid == true' >/dev/null \
  && ok "openrouter row carries the paid tag" || bad "openrouter paid flag missing"
echo "$lim" | jq -e '[.[] | select(.paid == true)] | length == 1' >/dev/null \
  && ok "exactly one paid lane" || bad "paid lane count wrong"
echo "$lim" | jq -e '.[] | select(.id=="openrouter") | (.models | type == "string") and (.note | type == "string")' >/dev/null \
  && ok "limit rows carry models+note" || bad "models/note missing"
echo "$lim" | jq -e '[.[] | select(.id=="gemini" or .id=="gemini-cli")] | length == 0' >/dev/null \
  && ok "Gemini CLI never listed (retired)" || bad "gemini row present — retired lane must not be listed"
echo "$lim" | jq -e '.[] | select(.id=="devin") | .state == "unknown"' >/dev/null \
  && ok "detected unmetered lane (devin) -> unknown row" || bad "devin row missing/wrong"
echo "$lim" | jq -e '.[] | select(.id=="local") | .state == "ok"' >/dev/null \
  && ok "detected local lane -> ok row" || bad "local row missing/wrong"
# A stale artifact (>10min old) must degrade to unknown, never fake a reading.
jq -cn --argjson t "$(( (${NOW} - 1200) * 1000 ))" --argjson r5 "$((NOW+7200))" --argjson r7 "$((NOW+400000))" \
  '{five_hour:{used_percentage:95,resets_at:$r5},seven_day:{used_percentage:40,resets_at:$r7},timestamp:$t,source:"statusline"}' \
  > "$OSRC_HOME/rate-limits.json"
out2="$(run hub export 2>/dev/null)"
echo "$out2" | jq -e '[.limits[] | select(.id | startswith("claude")) | .state] | all(. == "unknown")' >/dev/null \
  && ok "stale artifact -> claude rows unknown" || bad "stale artifact not unknown: $(echo "$out2" | jq -c '.limits[]|select(.id|startswith("claude"))')"
# No artifact but claude installed -> still an unknown row (detected, unchecked).
rm -f "$OSRC_HOME/rate-limits.json"
out3="$(run hub export 2>/dev/null)"
echo "$out3" | jq -e '(.limits | type == "array") and (.limits[] | select(.id=="claude") | .state == "unknown")' >/dev/null \
  && ok "missing artifact -> claude unknown row, array still valid" || bad "missing-artifact limits wrong: $(echo "$out3" | jq -c .limits)"
echo "$out3" | jq -e '.limits[] | select(.id=="openrouter") | .paid == true' >/dev/null \
  && ok "paid lane present without meters" || bad "unmetered rows missing: $(echo "$out3" | jq -c .limits)"
# Undetected lanes are omitted: without the fake binaries, no devin/agy/local row.
JQDIR="$(dirname "$(command -v jq)")"
out4="$(PATH="/usr/bin:/bin:$JQDIR" run hub export 2>/dev/null)"
echo "$out4" | jq -e '[.limits[] | select(.id=="devin" or .id=="agy" or .id=="local")] | length == 0' >/dev/null \
  && ok "undetected lanes omitted from limits" || bad "undetected lanes listed"
# Item 15: when L7's osrc_limits_summary --json is available it feeds the rail
# (recomputed on every export). L7 merged: the real function shadows any PATH stub,
# so prove the preference with grokbot — a keyed-webhook harness the feed detects
# from env vars and the local fallback never emits.
out5="$(GROKBOT_WEBHOOK_URL='https://example.invalid/hook' GROKBOT_WEBHOOK_KEY='test-only' run hub export 2>/dev/null)"
echo "$out5" | jq -e '[.limits[] | select(.id=="grokbot")] | length == 1' >/dev/null \
  && ok "osrc_limits_summary --json feeds the rail when present" || bad "limits summary feed ignored: $(echo "$out5" | jq -c .limits)"
echo "$out5" | jq -e '.limits[] | select(.id=="grokbot") | (.updatedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")) and (.updated | test("^[0-2][0-9]:[0-5][0-9]$"))' >/dev/null \
  && ok "summary rows normalized (updatedAt ISO, updated local HH:MM)" || bad "summary normalization wrong: $(echo "$out5" | jq -c '.limits[]|select(.id=="grokbot")')"
# Restore the fresh fixture for the serve checks below.
jq -cn --argjson t "${NOW}000" --argjson r5 "$((NOW+7200))" --argjson r7 "$((NOW+400000))" \
  '{five_hour:{used_percentage:95,resets_at:$r5},seven_day:{used_percentage:40,resets_at:$r7},timestamp:$t,source:"statusline"}' \
  > "$OSRC_HOME/rate-limits.json"

echo "=== page structure (design port contract) ==="
PAGE="$HERE/../lib/hub.html"
LIB="$HERE/../lib"
# A2: no third-party script or font request — everything is vendored or inlined.
grep -q 'src="http\|href="https://fonts\|jsdelivr\|googleapis\|gstatic' "$PAGE" \
  && bad "third-party script/font URL still in page" || ok "no third-party script or font URL in page"
grep -q 'const ICONS' "$PAGE" && ok "icons inlined (no lucide script needed)" || bad "ICONS map missing"
grep -q '@font-face' "$PAGE" && grep -q 'assets/fonts/poppins-400.woff2' "$PAGE" \
  && ok "vendored font @font-face blocks wired" || bad "font-face blocks missing"
grep -q 'WATCH_DIRS = ("jobs", "hub", "owners", "remote", "autodetach", "review")' "$HERE/../lib/hub_server.py" \
  && ok "refresh watcher covers every tree the export reads" \
  || bad "WATCH_DIRS missing autodetach/review"
grep -q '"Poppins"' "$PAGE" && grep -q -- '--mono: var(--sans)' "$PAGE" && grep -q -- '--code: ui-monospace' "$PAGE" \
  && ok "Poppins everywhere, real mono only for code (v22)" || bad "v22 font stack missing"
for f in poppins-400 poppins-500 poppins-600 poppins-700 noto-sans-hebrew; do
  [ -f "$LIB/hub-assets/fonts/$f.woff2" ] && { _t3b_pipe="$(head -c4 "$LIB/hub-assets/fonts/$f.woff2")" && grep -q 'wOF2' <<<"$_t3b_pipe"; } \
    && ok "$f.woff2 vendored and valid" || bad "$f.woff2 missing/corrupt"
done
[ -f "$LIB/hub-assets/fonts/Poppins-OFL.txt" ] && [ -f "$LIB/hub-assets/fonts/NotoSansHebrew-OFL.txt" ] \
  && ok "OFL licence texts vendored" || bad "OFL licence missing"
grep -q 'aria-expanded' "$PAGE" && grep -q 'id="lfold"' "$PAGE" && ok "limits rail is a disclosure (lfold aria-expanded)" || bad "limits disclosure missing"
grep -q 'mc-plans-shown' "$PAGE" && ok "limits fold persists via localStorage" || bad "fold persistence missing"
grep -q "limits.forEach((l) =>" "$PAGE" && ! grep -q "lmore" "$PAGE" && ok "every plan is listed, spent ones too (no Show more)" || bad "a spent plan can be hidden"
grep -q 'LSTATE = {' "$PAGE" && grep -q "unknown:" "$PAGE" && ok "limit states incl. unknown" || bad "LSTATE/unknown missing"
grep -q 'HICONS' "$PAGE" && grep -q 'HALIAS' "$PAGE" && grep -q 'function hlogo' "$PAGE" && ok "harness icons via HICONS/HALIAS/hlogo" || bad "harness icon system missing"
grep -q 'wiz-bob' "$PAGE" && grep -q 'prefers-reduced-motion' "$PAGE" && ok "animated wizard logo + reduced-motion gate" || bad "wizard animation missing"
grep -q '#16171a' "$PAGE" && grep -q '#1f2024' "$PAGE" && grep -q '#34363d' "$PAGE" && ok "dark v2 tokens present" || bad "dark v2 tokens missing"
grep -cq '#18191c' "$PAGE" && bad "old dark tokens still present" || ok "old dark tokens fully replaced"
grep -q 'assets/hub-work.js' "$PAGE" && grep -q 'OSRC_HUB_WORK(' "$PAGE" && grep -q '^\.wrow ' "$(dirname "$PAGE")/hub-assets/hub-mc4.css" && ok "tracks are drawn as rows by hub-work.js" || bad "the track list is not wired"
grep -q 'OSRC_HUB_WORK.steps(' "$PAGE" && ok "the flow strip counts with the list's own rule" || bad "the flow strip counts on its own again"
grep -q "localStorage.getItem('osrc-theme')" "$PAGE" && grep -q "catch (e) {} if (saved !== 'light' && saved !== 'dark') saved = root.getAttribute('data-theme')" "$PAGE" && ok "host pin resolves outside the storage try" || bad "host pin missing or inside the storage try"
grep -q "saved !== 'dark') { try { saved = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark'" "$PAGE" && ok "no saved or host theme falls back to the OS setting" || bad "OS theme fallback missing"
grep -q "URLSearchParams(location.search).get('theme')" "$PAGE" && grep -q "saved = q" "$PAGE" && ok "?theme= override still wins" || bad "?theme= override missing"
grep -q '100dvh' "$PAGE" && grep -q 'rail-top' "$PAGE" && grep -q 'rail-mid' "$PAGE" && ok "rail layout (rail-top/rail-mid/100dvh)" || bad "rail layout missing"
grep -q 'mask' "$PAGE" && grep -q 'data:image/png;base64' "$PAGE" && ok "wordmark css mask (inlined asset)" || bad "wordmark mask missing"
# Item 14: stale alarm + no dialogs (past dashboard bugs).
grep -q 'function staleCheck' "$PAGE" && grep -q 'setInterval(staleCheck' "$PAGE" \
  && grep -q 'stamp-top.stale' "$PAGE" && grep -q 'dataset.at' "$PAGE" \
  && grep -q 'dataset.live' "$PAGE" && grep -q 'No update for' "$PAGE" \
  && ok "stale alarm wired (staleCheck, data-at/live, .stamp-top.stale)" || bad "stale alarm missing from page"
grep -q "status === 'shipped' ? '' : '1'" "$PAGE" && grep -q 'min > 45' "$PAGE" \
  && ok "stale alarm: shipped exempt, 45min threshold" || bad "stale alarm semantics missing"
if grep -qE '\b(alert|confirm|prompt) *\(' "$PAGE"; then bad "alert/confirm/prompt dialog found in page"; else ok "no alert/confirm/prompt dialogs"; fi
# Item 15: Shipped rail section + red limits stamp.
grep -q 'id="sfold"' "$PAGE" && grep -q 'id="slist"' "$PAGE" && grep -q 'id="shipwrap"' "$PAGE" \
  && grep -q 'mc-shipped-open' "$PAGE" && grep -q "isOver(p) ? slist : list" "$PAGE" \
  && ok "Shipped rail section (sfold/slist/shipwrap/mc-shipped-open)" || bad "shipped rail section missing"
grep -q 'done.some((p) => p.id === current)' "$PAGE" \
  && grep -q 'const sopen = shipOpen();' "$PAGE" && ok "shipped section opens once on arrival, and the fold still closes" || bad "shipped auto-open missing"
grep -q 'lst.stale' "$PAGE" && grep -q "stamp-top, .lst" "$PAGE" \
  && grep -q 'l.updatedAt' "$PAGE" && grep -q "ls.dataset.live = '1'" "$PAGE" \
  && ok "limits stamp joins staleCheck (.lst.stale, updatedAt feed)" || bad "limits stale stamp missing"
# Finding 5: the stamp is computed from newest working updatedAt (local time since MC3), not
# by sorting HH:MM display strings (wrong across midnight).
grep -q 'localHM(at)' "$PAGE" && grep -q 'Math.max' "$PAGE" && ! grep -q "' UTC'" "$PAGE" \
  && ok "limits stamp formatted from updatedAt in local time" || bad "limits stamp not local/updatedAt-based"
grep -q "l.updated || '').sort" "$PAGE" && bad "limits stamp still sorts display strings" \
  || ok "no HH:MM string sorting in limits stamp"
# Item 16: Hebrew + CJK support.
{ _t3b_pipe="$(head -c 400 "$PAGE")" && grep -q 'charset="utf-8"' <<<"$_t3b_pipe"; } \
  && ok "page declares utf-8 charset (item 16)" || bad "no charset meta in hub.html"
grep -q "Noto Sans Hebrew" "$PAGE" && grep -q -- "--cjk" "$PAGE" && grep -q "PingFang SC" "$PAGE" \
  && ok "Hebrew + CJK font stacks wired (item 16)" || bad "i18n fonts missing"
grep -q 'unicode-bidi: plaintext' "$PAGE" && grep -q "dir', 'auto'" "$PAGE" \
  && grep -q 'text-align: start' "$PAGE" \
  && ok "dir=auto + unicode-bidi on built elements (item 16)" || bad "bidi support missing"
grep -q 'overflow-wrap: break-word' "$PAGE" && grep -q 'line-break: strict' "$PAGE" \
  && ! grep -q 'break-all' "$PAGE" \
  && ok "CJK-safe word wrapping, no break-all (item 16)" || bad "word-wrap rules wrong"

one="$(run hub export --project sess-1 2>/dev/null)"
echo "$one" | jq -e '(.projects | length) == 1 and (.projects[0].id == "sess-1")' >/dev/null \
  && ok "--project filters to one slug" || bad "--project filter wrong"
none="$(run hub export --project no-such-slug 2>/dev/null)"
echo "$none" | jq -e '.projects | length == 0' >/dev/null \
  && ok "--project unknown slug -> empty projects" || bad "--project unknown slug wrong"

# Minimal PATH (supervisor repro): export must run on POSIX tools alone, or die
# loudly naming what it needs — an empty doc is never a valid answer.
minenv="$(env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" OSRC_HOME="$OSRC_HOME" \
  bash "$SRC" hub export 2>&1)" && minrc=0 || minrc=$?
echo "$minenv" | jq -e '.projects | length >= 1' >/dev/null \
  && ok "export under env -i minimal PATH yields projects" \
  || bad "empty/failed export under minimal PATH (rc=$minrc): $minenv"
echo "$minenv" | jq -e '.limits | type == "array" and length >= 1' >/dev/null \
  && ok "limits rows under minimal PATH" || bad "limits missing under minimal PATH"

echo "=== symlink loader (LOADER.md fallback) ==="
ln -s "$SRC" "$TMP/outsourcerer-link"
sym="$(OSRC_HOME="$OSRC_HOME" bash "$TMP/outsourcerer-link" hub export 2>"$TMP/sym.err")" \
  && echo "$sym" | jq -e '.projects | length >= 1' >/dev/null \
  && ok "hub export works through a symlink (lib fallback loader)" \
  || bad "symlink invocation failed: $(cat "$TMP/sym.err")"

echo "=== hub serve (local mode) ==="
command -v curl >/dev/null 2>&1 || { echo "SKIP: curl not installed (serve tests)"; echo "RESULTS: $pass pass $fail fail"; exit $([ $fail -eq 0 ] && echo 0 || echo 1); }
# Pick a free port, then let the OS reuse-check it (small race is fine for a test).
PORT="$(python3 -I - <<'PY'
import errno, socket
try:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        print(s.getsockname()[1])
except OSError as error:
    if error.errno not in (errno.EPERM, errno.EACCES):
        raise
    print("OSRC_NETWORK_DENIED")
PY
)"
port_rc=$?
if [ "$PORT" = OSRC_NETWORK_DENIED ]; then
  ok "OS sandbox denies loopback; HTTP integration requires a direct host run"
else
  [ "$port_rc" = 0 ] && [ -n "$PORT" ] || { bad "loopback probe failed unexpectedly"; exit 1; }
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT" --no-open >"$TMP/serve.log" 2>&1 &
SRV=$!
cleanup_srv() { kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; }
trap 'cleanup_srv; rm -rf "$TMP"' EXIT
URL=""
for _ in $(seq 1 150); do   # 30 s headroom for a loaded CI runner; leaves as soon as the URL is out (MC-8)
  URL="$(grep -o 'http://127\.0\.0\.1:[0-9]*/?t=[A-Za-z0-9]*' "$TMP/serve.log" 2>/dev/null | head -1)"
  [ -n "$URL" ] && break
  kill -0 "$SRV" 2>/dev/null || break
  sleep 0.2
done
[ -n "$URL" ] || { bad "hub serve did not print a token URL ($(kill -0 "$SRV" 2>/dev/null && echo still running || echo exited))"; cat "$TMP/serve.log"; echo "RESULTS: $pass pass $fail fail"; exit 1; }
BASE="${URL%%\?*}"; TOK="${URL##*t=}"
ok "serve printed loopback token URL"
# Item 14: the token persists in $OSRC_HOME/hub/token (0600) so the URL is bookmarkable.
[ -f "$OSRC_HOME/hub/token" ] && ok "token persisted to hub/token" || bad "hub/token missing"
PERM="$(stat -c %a "$OSRC_HOME/hub/token" 2>/dev/null || stat -f %Lp "$OSRC_HOME/hub/token" 2>/dev/null)"
[ "$PERM" = "600" ] && ok "hub/token is mode 0600" || bad "hub/token mode $PERM"
[ "$(cat "$OSRC_HOME/hub/token")" = "$TOK" ] && ok "served token is the persisted token" || bad "served token != persisted token"

code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/projects")"
[ "$code" = "403" ] && ok "api refuses requests without token" || bad "no-token request got $code"
code="$(curl -s -o /dev/null -w '%{http_code}' -H 'X-Hub-Token: wrong' "$BASE/api/projects")"
[ "$code" = "403" ] && ok "api refuses wrong token" || bad "wrong-token request got $code"
# Review A3: ?t= is not a credential anywhere — the page's own script reads it
# into sessionStorage; the server never accepts it. API routes and POSTs take
# the X-Hub-Token header only.
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/projects?t=$TOK")"
[ "$code" = "403" ] && ok "valid ?t= refused on /api/projects" || bad "?t= on api got $code"
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/refresh?t=$TOK")"
[ "$code" = "403" ] && ok "valid ?t= refused on POST" || bad "?t= on POST got $code"

# The first answers can be {"starting":true} while the startup export runs; a busy Mac read that as
# empty. Wait for the real export (the page does the same), up to 30 s.
for _ in $(seq 1 150); do
  pj="$(curl -s -H "X-Hub-Token: $TOK" "$BASE/api/projects")"
  echo "$pj" | jq -e '.starting' >/dev/null 2>&1 || break
  sleep 0.2
done
echo "$pj" | jq -e '.projects | length >= 1' >/dev/null && ok "GET /api/projects returns export" || bad "api/projects empty"
echo "$pj" | jq -e '(.limits | type == "array") and (.limits[] | select(.id=="openrouter") | .paid == true)' >/dev/null \
  && ok "GET /api/projects carries the limits array" || bad "api/projects missing limits"

pg="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/?t=$TOK")"
[ "$pg" = "200" ] && ok "GET /?t= serves the page" || bad "page GET got $pg"
# r4 finding 1: the shell is public — a reload stripped of ?t=, or a bare
# link, must still render (byte-identical static file, no data inside).
pgb="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/")"
[ "$pgb" = "200" ] && ok "GET / bare still serves the page" || bad "bare page GET got $pgb"
cmp -s <(curl -s "$BASE/") "$PAGE" \
  && ok "bare GET / is the byte-identical shell (no data)" || bad "bare page differs from hub.html"
grep -q 'hub serve printed' "$PAGE" \
  && ok "no-token page tells you to open the link hub serve printed" \
  || bad "page lacks the no-token notice"
# A2: strict CSP on the served page, vendored fonts served token-free from
# /assets/, and the asset route cannot be walked out of its directory.
csp="$(curl -s -D - -o /dev/null "$BASE/?t=$TOK" | grep -i 'content-security-policy')"
grep -q "default-src 'self'" <<<"$csp" && grep -q "connect-src 'self'" <<<"$csp" \
  && ok "page served with strict default-src self CSP" || bad "CSP missing/weak: $csp"
grep -q "script-src 'self' 'sha256-" <<<"$csp" \
  && ok "CSP whitelists the inline script by hash" || bad "script-src not hash-locked: $csp"
grep -q "script-src 'self' 'unsafe-inline'" <<<"$csp" \
  && bad "script-src still allows any inline script" || ok "no script-src unsafe-inline"
aw="$(curl -s "$BASE/assets/fonts/poppins-400.woff2" | head -c4)"
[ "$aw" = "wOF2" ] && ok "vendored font served from /assets (no token)" || bad "font asset got '$aw'"
aw2="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/assets/fonts/noto-sans-hebrew.woff2")"
[ "$aw2" = "200" ] && ok "hebrew font served from /assets" || bad "hebrew font got $aw2"
trav="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/assets/%2e%2e/hub_server.py")"
[ "$trav" != "200" ] && ok "asset traversal refused" || bad "traversal served hub_server.py"
md="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/assets/fonts/SOURCES.md")"
[ "$md" != "200" ] && ok "asset extension allowlist holds" || bad "SOURCES.md served as asset"
lic="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/assets/fonts/Poppins-OFL.txt")"
[ "$lic" = "200" ] && ok "OFL text served from /assets" || bad "OFL text got $lic"

an0="$(curl -s -H "X-Hub-Token: $TOK" "$BASE/api/answers")"
echo "$an0" | jq -e 'type == "object"' >/dev/null && ok "GET /api/answers returns object" || bad "answers GET bad"

post="$(curl -s -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" -H 'Content-Type: application/json' \
  -d '{"id":"sess-1--D1","project":"sess-1","decision":"D1","question":"Ship the hub?","choice":"yes","note":"lgtm"}')"
echo "$post" | jq -e '.ok == true' >/dev/null && ok "POST /api/answers accepted" || bad "answer POST failed: $post"
[ -f "$OSRC_HOME/hub/answers/sess-1--D1.json" ] && ok "answer written to hub/answers/<id>.json" || bad "answer file missing"
an1="$(curl -s -H "X-Hub-Token: $TOK" "$BASE/api/answers")"
echo "$an1" | jq -e '."sess-1--D1".choice == "yes" and ."sess-1--D1".note == "lgtm"' >/dev/null \
  && ok "GET /api/answers round-trips the write" || bad "answers round-trip wrong: $an1"

badpost="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" \
  -H 'Content-Type: application/json' -d '{"id":"bad id!!","choice":"x"}')"
[ "$badpost" = "400" ] && ok "POST rejects malformed answer id" || bad "bad id got $badpost"
dotpost="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" \
  -H 'Content-Type: application/json' -d '{"id":"..--x","choice":"x"}')"
[ "$dotpost" = "400" ] && ok "POST rejects id not starting alphanumeric" || bad "dot id got $dotpost"
badhost="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example.com' -H "X-Hub-Token: $TOK" "$BASE/api/projects")"
[ "$badhost" = "403" ] && ok "foreign Host header refused" || bad "foreign Host got $badhost"

# Finding 4: no cookie exists at all — not set, not accepted anywhere. The
# page shell is public, so a cookie there is simply ignored (still 200); it
# must buy nothing on the API.
ck="$(curl -s -o /dev/null -w '%{http_code}' -b "osrc_hub_t=$TOK" "$BASE/")"
[ "$ck" = "200" ] && ok "cookie ignored on the public GET /" || bad "cookie GET / got $ck"
ck2="$(curl -s -o /dev/null -w '%{http_code}' -b "osrc_hub_t=$TOK" "$BASE/api/projects")"
[ "$ck2" = "403" ] && ok "cookie refused on /api/projects" || bad "cookie api got $ck2"
ck3="$(curl -s -o /dev/null -w '%{http_code}' -b "osrc_hub_t=$TOK" -X POST "$BASE/api/answers" \
  -H 'Content-Type: application/json' -d '{"id":"ck--D1","choice":"x"}')"
[ "$ck3" = "403" ] && ok "cookie refused on POST" || bad "cookie POST got $ck3"
{ _t3b_pipe="$(curl -s -D - -o /dev/null "$BASE/?t=$TOK")" && grep -qi 'set-cookie' <<<"$_t3b_pipe"; } \
  && bad "server still sets a cookie" || ok "no Set-Cookie on page GET"
grep -q 'document.cookie' "$PAGE" && bad "page still uses document.cookie" || ok "page carries no document.cookie"
# A1: POSTs need a same-origin Origin/Sec-Fetch-Site whatever carried the token.
or1="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" \
  -H 'Origin: http://127.0.0.1:3000' -H 'Content-Type: application/json' -d '{"id":"or--D1","choice":"x"}')"
[ "$or1" = "403" ] && ok "POST with foreign Origin refused" || bad "foreign Origin POST got $or1"
or2="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" \
  -H 'Origin: https://evil.example' -H 'Sec-Fetch-Site: cross-site' \
  -H 'Content-Type: application/json' -d '{"id":"or--D1","choice":"x"}')"
[ "$or2" = "403" ] && ok "POST with cross-site headers refused" || bad "cross-site POST got $or2"
or3="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/api/answers" -H "X-Hub-Token: $TOK" \
  -H "Origin: http://127.0.0.1:${PORT}" -H 'Sec-Fetch-Site: same-origin' \
  -H 'Content-Type: application/json' -d '{"id":"or--D1","choice":"x"}')"
[ "$or3" = "200" ] && ok "POST with same-origin Origin accepted" || bad "same-origin POST got $or3"

r0="$(curl -s -H "X-Hub-Token: $TOK" "$BASE/api/projects" | jq -r '.generated_at')"
sleep 1
rf="$(curl -s -X POST "$BASE/api/refresh" -H "X-Hub-Token: $TOK")"
echo "$rf" | jq -e '(.generated_at | type) == "number" and (.projects | length) >= 1' >/dev/null \
  && ok "POST /api/refresh re-exports" || bad "refresh failed: $(echo "$rf" | head -c 200)"
r1="$(curl -s -H "X-Hub-Token: $TOK" "$BASE/api/projects" | jq -r '.generated_at')"
[ "$r1" -ge "$r0" ] && ok "refresh updates generated_at ($r0 -> $r1)" || bad "generated_at did not advance"

# Loopback only: the listening socket must be 127.0.0.1, nothing else.
lsof_out="$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null)"
grep -q '127\.0\.0\.1:' <<<"$lsof_out" && ok "server bound to 127.0.0.1 only" || bad "listen addr not loopback: $lsof_out"
grep -vqE '127\.0\.0\.1:|\*:' <<<"$lsof_out" || true
if grep -qE '(\*|0\.0\.0\.0|\[::\]):' <<<"$lsof_out"; then bad "server exposed on a non-loopback address"; fi

# The token must never reach the request log (it is in the printed URL line by design,
# so only the server's own "[hub]" request lines are checked).
hub_log_token_scan() {
  local lines rc
  lines="$(grep '^\[hub\]' "$1" 2>/dev/null)"; rc=$?
  [ "$rc" -ge 2 ] && return "$rc"
  [ "$rc" -eq 1 ] && return 2
  grep -q 't=' <<<"$lines"
}
hub_log_token_scan "$TMP/missing-server.log"; scan_rc=$?
[ "$scan_rc" -ge 2 ] && ok "request-log scan reports a missing file" || bad "request-log scan accepted a missing file (rc=$scan_rc)"
: > "$TMP/empty-server.log"
hub_log_token_scan "$TMP/empty-server.log"; scan_rc=$?
[ "$scan_rc" -ge 2 ] && ok "request-log scan rejects an empty log" || bad "request-log scan accepted an empty log (rc=$scan_rc)"
hub_log_token_scan "$TMP/serve.log"; scan_rc=$?
case "$scan_rc" in
  0) bad "token leaked into server log" ;;
  1) ok "token stripped from request logs" ;;
  *) bad "request-log scan failed (rc=$scan_rc)" ;;
esac

cleanup_srv

echo "=== item 14: bookmarkable URL, idle refresh ==="
# Helper: launch serve in the background, wait for its printed URL.
wait_url() {  # <logfile> -> URL on stdout
  local u="" i
  for i in $(seq 1 150); do   # 30 s headroom for a loaded CI runner (MC-8)
    u="$(grep -o 'http://127\.0\.0\.1:[0-9]*/?t=[A-Za-z0-9]*' "$1" 2>/dev/null | head -1)"
    [ -n "$u" ] && break; sleep 0.2
  done; printf '%s' "$u"
}

# Restart without --new-token: the persisted token must be reused (bookmark still valid).
# A free port BELOW every OS's outgoing-connection range (Linux 32768+, macOS/Windows 49152+): a port
# from bind(0) is in that range, and under load another connection can take it between a hub's
# kill and the strict re-bind.
PORT2="$(python3 -c 'import random, socket
for p in random.sample(range(20000, 30000), 200):
  s = socket.socket()
  try: s.bind(("127.0.0.1", p))
  except OSError: s.close(); continue
  s.close(); print(p); break')"
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve2.log" 2>&1 &
SRV=$!
URL2="$(wait_url "$TMP/serve2.log")"
TOK2="${URL2##*t=}"
[ -n "$URL2" ] && [ "$TOK2" = "$TOK" ] \
  && ok "restart reuses the persisted token (bookmarkable URL)" \
  || bad "restart minted a new token"
cleanup_srv

# --new-token rotates: file content changes, mode stays 0600.
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT2" --no-open --new-token >"$TMP/serve3.log" 2>&1 &
SRV=$!
URL3="$(wait_url "$TMP/serve3.log")"
TOK3="${URL3##*t=}"
[ -n "$URL3" ] && [ "$TOK3" != "$TOK" ] && [ "$(cat "$OSRC_HOME/hub/token")" = "$TOK3" ] \
  && ok "--new-token rotates the persisted token" || bad "--new-token did not rotate"
PERM3="$(stat -c %a "$OSRC_HOME/hub/token" 2>/dev/null || stat -f %Lp "$OSRC_HOME/hub/token" 2>/dev/null)"
[ "$PERM3" = "600" ] && ok "rotated hub/token still mode 0600" || bad "rotated token mode $PERM3"
cleanup_srv

# A3 leftovers: token must be exactly 32 hex, chmod 600 every start, no
# symlink accepted, hub/ dir locked to 0700.
DPERM="$(stat -c %a "$OSRC_HOME/hub" 2>/dev/null || stat -f %Lp "$OSRC_HOME/hub" 2>/dev/null)"
[ "$DPERM" = "700" ] && ok "hub/ dir is mode 0700" || bad "hub/ dir mode $DPERM"
printf 'ab\n' > "$OSRC_HOME/hub/token"          # too short -> re-minted, not served
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve_t1.log" 2>&1 &
SRV=$!
URLT="$(wait_url "$TMP/serve_t1.log")"
[ -n "$URLT" ] && [ "$(cat "$OSRC_HOME/hub/token" | tr -d ' \n')" != "ab" ] \
  && [ "$(cat "$OSRC_HOME/hub/token" | tr -d ' \n' | wc -c | tr -d ' ')" = "32" ] \
  && ok "short token file re-minted to 32 hex" || bad "short token accepted or not re-minted"
chmod 644 "$OSRC_HOME/hub/token"; cleanup_srv
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve_t2.log" 2>&1 &
SRV=$!
URLT="$(wait_url "$TMP/serve_t2.log")"
PERM4="$(stat -c %a "$OSRC_HOME/hub/token" 2>/dev/null || stat -f %Lp "$OSRC_HOME/hub/token" 2>/dev/null)"
[ -n "$URLT" ] && [ "$PERM4" = "600" ] && ok "chmod 600 enforced on reused token every start" \
  || bad "reused token mode $PERM4"
cleanup_srv
rm -f "$OSRC_HOME/hub/token" && ln -s /etc/passwd "$OSRC_HOME/hub/token"
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve_t3.log" 2>&1 &
SRV=$!
for i in $(seq 1 120); do kill -0 "$SRV" 2>/dev/null || break; sleep 0.25; done
grep -q 'symlink' "$TMP/serve_t3.log" && ! kill -0 "$SRV" 2>/dev/null \
  && ok "symlinked token file refused" || bad "symlinked token accepted (server still running?)"
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
rm -f "$OSRC_HOME/hub/token"

# Fixed default port: no --port -> 8788, or the next free one WITH the notice.
OSRC_HOME="$OSRC_HOME" bash "$SRC" hub serve --no-open >"$TMP/serve4.log" 2>&1 &
SRV=$!
URL4="$(wait_url "$TMP/serve4.log")"
P4="$(printf '%s' "$URL4" | sed -E 's|.*127\.0\.0\.1:([0-9]+).*|\1|')"
if [ "$P4" = "8788" ]; then
  ok "default serve bound to the fixed port 8788"
elif [ "$P4" -ge 8789 ] && [ "$P4" -le 8798 ] && grep -q 'busy — serving on' "$TMP/serve4.log"; then
  ok "default port busy -> next free $P4 with notice"
else
  bad "default port check failed (P4=$P4): $(cat "$TMP/serve4.log" | head -5)"
fi
cleanup_srv

# Idle-CPU: REFRESH=1s ticks, IDLE=30s. No state change -> no re-export;
# a file change under OSRC_HOME -> next tick re-exports.
EXPORT_JSON="$OSRC_HOME/hub/export.json"
OSRC_HUB_REFRESH_SECS=1 OSRC_HUB_IDLE_SECS=30 OSRC_HOME="$OSRC_HOME" \
  bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve5.log" 2>&1 &
SRV=$!
URL5="$(wait_url "$TMP/serve5.log")"
[ -n "$URL5" ] || { bad "idle-test serve did not start"; echo "RESULTS: $pass pass $fail fail"; exit 1; }
curl -s -o /dev/null -H "X-Hub-Token: ${URL5##*t=}" "${URL5%%\?*}/api/projects"   # a page poll -> refresh stays live
# A warm start (0.16.4) answers that poll from the saved export while the startup export still runs;
# measure only after the startup export itself has landed.
for _ in $(seq 1 120); do grep -q 'startup export done' "$TMP/serve5.log" && break; sleep 0.5; done
m0="$(stat -c %Y "$EXPORT_JSON" 2>/dev/null || stat -f %m "$EXPORT_JSON")"
sleep 3
m1="$(stat -c %Y "$EXPORT_JSON" 2>/dev/null || stat -f %m "$EXPORT_JSON")"
[ "$m0" = "$m1" ] && ok "no state change -> refresh loop skips the export" \
  || bad "refresh re-exported unchanged state ($m0 -> $m1)"
# Wait for the mtime to move (the export subprocess can take several seconds under nice on a loaded machine, and
# the loop rests twice as long as the last export ran before the next one); a loop that never fires still fails.
wait_mtime() {  # <file> <baseline> -> 0 when mtime != baseline within 120 s
  local b="$2" end=$((SECONDS + 120))
  while [ $SECONDS -lt $end ]; do
    [ "$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null)" != "$b" ] && return 0
    sleep 0.25
  done; return 1
}
mkdir -p "$OSRC_HOME/jobs/job-x" && echo running > "$OSRC_HOME/jobs/job-x/status"
wait_mtime "$EXPORT_JSON" "$m1" \
  && ok "state change under OSRC_HOME -> next tick re-exports" \
  || { bad "state change did not trigger a re-export"; tail -5 "$TMP/serve5.log" >&2; }
cleanup_srv

# Idle-stop: REFRESH=1s ticks, IDLE=2s. With no page polling, the loop stops
# even when state changes; a poll wakes it again.
# serve prints its URL before the startup export (MC-8): wait for that export to land, or it would be
# counted as the loop exporting while idle.
m_pre="$(stat -c %Y "$EXPORT_JSON" 2>/dev/null || stat -f %m "$EXPORT_JSON")"; sleep 1.1; t6=$SECONDS
OSRC_HUB_REFRESH_SECS=1 OSRC_HUB_IDLE_SECS=2 OSRC_HOME="$OSRC_HOME" \
  bash "$SRC" hub serve --port "$PORT2" --no-open >"$TMP/serve6.log" 2>&1 &
SRV=$!
URL6="$(wait_url "$TMP/serve6.log")"
[ -n "$URL6" ] || { bad "idle-stop serve did not start"; echo "RESULTS: $pass pass $fail fail"; exit 1; }
wait_mtime "$EXPORT_JSON" "$m_pre" || bad "idle-stop serve: the startup export never landed"
# Now past the 2s idle window, nothing polled, and past the loop's rest after an export (twice its run time).
sleep $((3 + 2 * (SECONDS - t6)))
echo still-running > "$OSRC_HOME/jobs/job-x/status"   # state changes while idle
m3="$(stat -c %Y "$EXPORT_JSON" 2>/dev/null || stat -f %m "$EXPORT_JSON")"
sleep 2.5
m4="$(stat -c %Y "$EXPORT_JSON" 2>/dev/null || stat -f %m "$EXPORT_JSON")"
[ "$m3" = "$m4" ] && ok "no page poll for the idle window -> refresh loop stops" \
  || bad "loop kept exporting while idle ($m3 -> $m4)"
curl -s -o /dev/null -H "X-Hub-Token: ${URL6##*t=}" "${URL6%%\?*}/api/projects"   # a poll wakes it
echo again > "$OSRC_HOME/jobs/job-x/status"
wait_mtime "$EXPORT_JSON" "$m4" \
  && ok "a page poll resumes the refresh loop" \
  || { bad "loop did not resume after a poll"; tail -5 "$TMP/serve6.log" >&2; }
cleanup_srv
trap 'rm -rf "$TMP"' EXIT
fi

echo "=== MC-9: a working project is never stale ==="
# updatedAt used to be the newest of owner links, card and decisions only: lanes doing real work did not count.
M9="$TMP/mc9"; mkdir -p "$M9/owners/sa" "$M9/owners/sb" "$M9/owners/sc" "$M9/hub/projects" "$M9/jobs/job-a" "$M9/jobs/job-b" "$M9/jobs/job-c"
for x in a b c; do : > "$M9/owners/s$x/job-$x"; echo "{\"name\":\"P$x\",\"status\":\"building\"}" > "$M9/hub/projects/s$x.json"; echo '{"provider":"codex","model":"m"}' > "$M9/jobs/job-$x/meta.json"; echo log > "$M9/jobs/job-$x/log"; done
echo done > "$M9/jobs/job-a/status"; echo done > "$M9/jobs/job-c/status"
sleep 60 & M9P=$!; echo running > "$M9/jobs/job-b/status"; echo "$M9P" > "$M9/jobs/job-b/pid"
old() { python3 -c 'import os,sys,time; t=time.time()-10800; [os.utime(f,(t,t)) for f in sys.argv[1:]]' "$@"; }
old "$M9"/owners/*/* "$M9"/hub/projects/*.json "$M9"/jobs/*/*
touch "$M9/jobs/job-a/log"                                  # only a job log moved
m9="$(OSRC_HOME="$M9" OSRC_JOBS="$M9/jobs" bash "$SRC" hub export 2>"$TMP/m9.err")"
kill "$M9P" 2>/dev/null; wait "$M9P" 2>/dev/null
age() { jq -r --arg id "$1" '.projects[] | select(.id==$id) | .updatedAt // ""' <<<"$m9" | python3 -c 'import sys,time,calendar; s=sys.stdin.read().strip(); print(int(time.time()-calendar.timegm(time.strptime(s,"%Y-%m-%dT%H:%M:%SZ"))) if s else -1)'; }
a9="$(age sa)"; b9="$(age sb)"; c9="$(age sc)"
[ "$a9" -ge 0 ] && [ "$a9" -le 120 ] && ok "only a job log changed -> project updatedAt moves (${a9}s old)" || bad "job log activity ignored: updatedAt ${a9}s old $(head -2 "$TMP/m9.err")"
[ "$b9" -ge 0 ] && [ "$b9" -le 120 ] && ok "live running lane, nothing written for 3 h -> never stale (${b9}s old)" || bad "live lane shown stale: updatedAt ${b9}s old"
[ "$c9" -ge 10000 ] && ok "finished lane, nothing moved for 3 h -> stays old (${c9}s), stale still means nothing moved" || bad "quiet finished project not old: ${c9}s"
# MC-9 r2 (REV9 findings 1-3): libs sourced in a subshell, tmux is an in-process stub (no binary, no server).
R9="$TMP/mc9r2"; mkdir -p "$R9/osrc/owners/p" "$R9/osrc/hub/projects" "$R9/osrc/jobs/jl" "$R9/osrc/sessions" "$R9/osrc/autodetach" "$R9/w"
r9="$(cd "$R9" && OSRC_HOME="$R9/osrc" OSRC_JOBS="$R9/osrc/jobs" OSRC_SESSION_REGISTRY="$R9/osrc/sessions/registry.jsonl" LIB="$(dirname "$SRC")/lib" bash -c '
. "$LIB/hub.sh"; . "$LIB/done.sh"; . "$LIB/hub-report.sh"
have() { command -v "$1" >/dev/null 2>&1; }
_reconcile_status() { cat "$OSRC_JOBS/$1/status" 2>/dev/null; }
_owned_live_state() { printf live; }
tmux() { case "$1" in has-session) [ "$2 $3" = "-t =ses" ] ;; display-message) printf %s "$(( $(date +%s) - 10800 ))" ;; *) return 99 ;; esac; }
old() { python3 -c "import os,sys,time; t=time.time()-10800; [os.utime(f,(t,t)) for f in sys.argv[1:]]" "$@"; }
fresh() { [ "${1%% *}" -ge $(( $(date +%s) - 120 )) ] 2>/dev/null && echo fresh || echo old; }
echo "{\"session_id\":\"reg\",\"event\":\"end\",\"ts\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" > "$OSRC_SESSION_REGISTRY"
echo "reg $(fresh "$(_osrc_hub_lane_activity reg)")"
osrc_done_set hin file:handin.done "$PWD/w" >/dev/null 2>&1; old "$OSRC_HOME/done/hin.json"; touch w/handin.done
echo "hin $(fresh "$(_osrc_hub_lane_activity hin)")"
echo log > "$OSRC_HOME/autodetach/ses.log"; osrc_done_set ses file:ses.done "$PWD/w" >/dev/null 2>&1; : > w/ses.done
old "$OSRC_HOME/autodetach/ses.log" "$OSRC_HOME/done/ses.json" w/ses.done
a="$(_osrc_hub_lane_activity ses)"; echo "ses ${a##* } $(fresh "$a")"
echo "{\"name\":\"P\",\"tagline\":\"keep me\",\"status\":\"building\"}" > "$OSRC_HOME/hub/projects/p.json"
: > "$OSRC_HOME/owners/p/jl"; echo running > "$OSRC_JOBS/jl/status"; echo "{\"provider\":\"codex\"}" > "$OSRC_JOBS/jl/meta.json"
_osrc_hub_truth "$(_osrc_hub_build_project p "$(date +%s)" now)" "$(date +%s)" | jq -r "\"exported \" + (.summary // \"none\") + \" \" + (if .summaryAt then \"at\" else \"noat\" end)"
' 2>"$TMP/r9.err")"
grep -q '^reg fresh$' <<<"$r9" && ok "a new session registry event is lane activity" || bad "registry event ignored: $r9 $(head -2 "$TMP/r9.err")"
grep -q '^hin fresh$' <<<"$r9" && ok "a new done-contract file hand-in is lane activity" || bad "file hand-in ignored: $r9"
grep -q '^ses 0 old$' <<<"$r9" && ok "a satisfied done contract ends 'working' for a session lane (quiet 3 h stays old)" || bad "finished session stays falsely fresh: $r9"
grep -q '^exported 1 lane: 1 working at$' <<<"$r9" && ok "the export derives the summary + summaryAt from live lanes" || bad "summary not exported: $r9"
# CI run 5: on Linux GNU `stat -f %m` is filesystem status (junk, rc 0). Emulate GNU stat; the file's mtime must come back.
g9="$(LIB="$(dirname "$SRC")/lib" F="$R9/osrc/hub/projects/p.json" bash -c '
. "$LIB/hub.sh"
stat() { case "$1" in -f?*) return 1 ;; -f) printf "  File: \"%s\"\n    ID: 0 Namelen: 255 Type: ext2/ext3\n" "$3" ;; -c) python3 -c "import os,sys; print(int(os.path.getmtime(sys.argv[1])))" "$3" ;; *) return 1 ;; esac; }
[ "$(_osrc_hub_mt "$F")" = "$(python3 -c "import os,sys; print(int(os.path.getmtime(sys.argv[1])))" "$F")" ] && echo same || echo "differs: $(_osrc_hub_mt "$F")"' 2>&1)"
[ "$g9" = same ] && ok "_osrc_hub_mt reads mtimes with GNU stat (stat -c first)" || bad "GNU stat mtime: $g9"

echo "RESULTS: $pass pass $fail fail"
[ "$fail" -eq 0 ]
