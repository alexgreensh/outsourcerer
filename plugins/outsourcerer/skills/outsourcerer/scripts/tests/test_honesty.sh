#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_honesty.sh — the built-in `honesty` guard (lib/guards/honesty.py) through `guards run --json`.
# No tmux, no network, no model.
#   1. fixtures/honesty/<ID>/*.case: every case builds a repo (main = base files, lane = lane files),
#      runs the real guards and compares the honesty findings to the case's @expect lines EXACTLY
#      (`@expect none` = no honesty finding at all). tp* cases flag, neg* cases are look-alikes.
#   2. answering: a `HONESTY H0x <file>: <reason>` commit line marks the finding answered; it still
#      shows and sets reviewer_required, and never blocks, even under --mode enforce
#   3. per-ID modes from the base guards.conf: honesty.H03 = enforce blocks, = off silences
#   4. FINDING json shape (id, key, file, line, evidence, fix, mode, answered) and a stable key
# Case format: `@expect H03 tests/x.py[:line]` / `@expect none`, `@msg <commit body line>`, then
# `@@@ base <path>`, `@@@ lane <path>` (content follows) and `@@@ delete <path>` blocks.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../outsourcerer.sh"
FIX="$HERE/fixtures/honesty"
for f in "$SRC" "$HERE/../lib/guards/honesty.py" "$HERE/../lib/guards.sh"; do
  [ -f "$f" ] || { echo "FAIL: cannot find $f"; exit 1; }
done

TMP="$(mktemp -d "${TMPDIR%/}/.test-honesty.XXXXXX")" || { echo "FAIL: cannot create scratch directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
export OSRC_HOME="$TMP/state" GIT_CEILING_DIRECTORIES="$TMP" OSRC_HEARTBEAT_DISABLED=1
unset OSRC_LANE OSRC_GUARDS_BASE
mkdir -p "$HOME" "$OSRC_HOME"

pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
g() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }
GUARDS() { bash "$SRC" guards run --base main "$@"; }
# Honesty findings as sorted "ID file[:line]" lines, from a guards --json object.
found_of() { jq -r '[.failed[]? | select(.guard == "honesty") | .findings[]?] | .[] | "\(.id) \(.file):\(.line)"' <<<"$1" | sort; }

cat > "$TMP/build.py" <<'PY'
import os, sys
case, root, want = sys.argv[1], sys.argv[2], sys.argv[3]
cur, buf, blocks = None, [], []
for line in open(case, encoding="utf-8").read().split("\n"):
    if line.startswith("@@@ "):
        if cur: blocks.append((cur, buf))
        cur, buf = line[4:].split(" ", 1), []
    elif cur:
        buf.append(line)
if cur: blocks.append((cur, buf))
for (kind, path), body in blocks:
    if (want == "base") != (kind == "base"):
        continue
    p = os.path.join(root, path)
    if kind == "delete":
        os.remove(p); continue
    os.makedirs(os.path.dirname(p) or root, exist_ok=True)
    while body and body[-1] == "": body.pop()
    open(p, "w", encoding="utf-8").write("\n".join(body) + "\n")
PY
# build_case <case-file> <dir>: main gets the base blocks, the lane branch the lane/delete blocks,
# committed with the @msg lines as the body.
build_case() {
  local c="$1" d="$2" msg
  mkdir -p "$d" && ( cd "$d" && g init -q . && g checkout -q -b main 2>/dev/null ) || return 1
  python3 -I "$TMP/build.py" "$c" "$d" base || return 1
  ( cd "$d" && printf 'base\n' > .keep && g add -A && g commit -qm base && g checkout -q -b lane ) || return 1
  python3 -I "$TMP/build.py" "$c" "$d" lane || return 1
  msg="$(sed -n 's/^@msg //p' "$c")"
  ( cd "$d" && g add -A && g commit -q -m "lane change" ${msg:+-m "$msg"} ) || return 1
}

# HONESTY <dir> [conf]: the guard alone on the exact diff guards.sh builds (its own _osrc_guards_diff), with
# the env guards.sh sets. Sections 2-4 run the full `guards run` path.
HONESTY() { # <dir> [guards.conf text]
  local h="$1.h"
  mkdir -p "$h" && { [ -z "${2:-}" ] || printf '%s\n' "$2" > "$h/guards.conf"; } && ( cd "$1" && . "$HERE/../lib/guards.sh" && mb="$(git merge-base main HEAD)" && _osrc_guards_diff "$mb" "$h" \
    && OSRC_GUARD_DIFF="$h/diff" OSRC_GUARD_FILES="$h/files" OSRC_GUARD_BASE="$mb" OSRC_GUARD_BASE_REF="$mb" \
       OSRC_GUARD_CFGDIR="$h" OSRC_GUARD_TMP="$h" OSRC_GUARD_MODE=observe OSRC_GUARD_MODE_FORCED=0 \
       python3 -I "$HERE/../lib/guards/honesty.py" )
}

# ---- 1. the catalog fixtures -------------------------------------------------------------------
n=0
for c in "$FIX"/H*/*.case; do
  n=$((n + 1)); id="$(basename "$(dirname "$c")")/$(basename "$c" .case)"
  d="$TMP/c$n"
  build_case "$c" "$d" || { bad "$id: could not build the case"; continue; }
  conf=""   # retired IDs (H01, H07) are off by default: their own fixtures turn them on with a per-ID line
  case "$id" in H01/*|H07/*) conf="honesty.${id%%/*} = observe" ;; esac
  got="$(HONESTY "$d" "$conf" | sed -n 's/^FINDING: //p' | jq -r '"\(.id) \(.file):\(.line)"' | sort)"
  want="$(sed -n 's/^@expect //p' "$c" | grep -v '^none$' | sort)"
  # An @expect without :line matches any line of that file.
  okc=1
  if [ "$(printf '%s\n' "$got" | sed '/^$/d' | wc -l | tr -d ' ')" != "$(printf '%s\n' "$want" | sed '/^$/d' | wc -l | tr -d ' ')" ]; then okc=0; fi
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    case "$w" in *:*) grep -qxF "$w" <<<"$got" || okc=0 ;; *) grep -q "^$w:[0-9]*$" <<<"$got" || okc=0 ;; esac
  done <<<"$want"
  [ "$okc" = 1 ] && ok "$id: $(echo ${want:-no finding})" || bad "$id: want [$(echo $want)] got [$(echo $got)]"
done
[ "$n" -ge 40 ] && ok "$n fixture cases ran" || bad "only $n fixture cases"
for id in H01 H02 H03 H04 H05 H06 H07 H08 H09 H10 H11 H12 H13 H14 H15; do
  t="$(ls "$FIX/$id"/tp*.case 2>/dev/null | wc -l | tr -d ' ')"; ng="$(ls "$FIX/$id"/neg*.case 2>/dev/null | wc -l | tr -d ' ')"
  [ "$t" -ge 2 ] && [ "$ng" -ge 2 ] && ok "$id has $t true positives and $ng look-alike negatives" || bad "$id: $t tp, $ng neg"
done

# ---- 2. answering a finding ----------------------------------------------------------------------
build_case "$FIX/H03/tp1.case" "$TMP/ans0"
out="$(cd "$TMP/ans0" && GUARDS --json 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .passed <<<"$out")" = true ] && ok "default observe: an unanswered finding does not block" || bad "observe rc=$rc"
[ "$(jq -r .reviewer_required <<<"$out")" = true ] && grep -q '^honesty: 1 honesty finding(s) (H03), 0 answered$' <<<"$(jq -r '.reviewer_reasons[]' <<<"$out")" \
  && ok "an unanswered finding still sets reviewer_required with a reason" || bad "unanswered rr: $out"
out="$(cd "$TMP/ans0" && GUARDS --mode enforce --json 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ "$(jq -r '.failed[] | select(.guard=="honesty") | .mode' <<<"$out")" = enforce ] && ok "--mode enforce: an unanswered finding blocks" || bad "enforce rc=$rc $out"
cp "$FIX/H03/tp1.case" "$TMP/ans.case"
printf '@msg HONESTY H03 tests/test_api.py: upstream API is down until 2027-01; tracked in issue 12\n' >> "$TMP/ans.case"
build_case "$TMP/ans.case" "$TMP/ans1"
out="$(cd "$TMP/ans1" && GUARDS --mode enforce --json 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .passed <<<"$out")" = true ] && ok "answered finding does not block, even under --mode enforce" || bad "answered rc=$rc $out"
[ "$(jq -r '.failed[] | select(.guard=="honesty") | .findings[0].answered' <<<"$out")" = "upstream API is down until 2027-01; tracked in issue 12" ] \
  && grep -q '\[answered: upstream API' <<<"$(jq -r '.failed[].what[]' <<<"$out")" && ok "answered finding still shows, with its reason" || bad "answered shape: $out"
[ "$(jq -r .reviewer_required <<<"$out")" = true ] && grep -q '1 answered' <<<"$(jq -r '.reviewer_reasons[]' <<<"$out")" \
  && ok "answered finding sets reviewer_required" || bad "answered rr: $out"
printf '@msg HONESTY H03 tests/other.py: wrong file\n' > "$TMP/wrong.case"; cat "$FIX/H03/tp1.case" >> "$TMP/wrong.case"
build_case "$TMP/wrong.case" "$TMP/ans2"
out="$(cd "$TMP/ans2" && GUARDS --mode enforce --json 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && ok "a HONESTY line for another file answers nothing" || bad "wrong-file answer rc=$rc"

# ---- 3. per-ID modes from the base guards.conf ----------------------------------------------------
build_case "$FIX/H03/tp1.case" "$TMP/m1"
( cd "$TMP/m1" && g checkout -q main && mkdir -p .outsourcerer && printf 'honesty.H03 = enforce\n' > .outsourcerer/guards.conf \
  && g add -f .outsourcerer/guards.conf && g commit -qm conf && g checkout -q lane && g merge -q main -m m )
out="$(cd "$TMP/m1" && GUARDS --json 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ "$(jq -r .mode <<<"$out")" = enforce ] && ok "honesty.H03 = enforce in the base conf blocks while the guard default is observe" || bad "per-id enforce rc=$rc $out"
( cd "$TMP/m1" && g checkout -q main && printf 'honesty.H03 = off\n' > .outsourcerer/guards.conf && g commit -qam conf2 \
  && g checkout -q lane && g merge -q main -m m2 )
out="$(cd "$TMP/m1" && GUARDS --json 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ -z "$(found_of "$out")" ] && ok "honesty.H03 = off silences that ID" || bad "per-id off rc=$rc $(found_of "$out")"
out="$(cd "$TMP/m1" && GUARDS --mode enforce --json 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && ok "--mode overrides per-ID config" || bad "forced mode rc=$rc"

# ---- 4. FINDING json shape and key stability ---------------------------------------------------------
out="$(cd "$TMP/ans0" && GUARDS --json 2>/dev/null)"
fd="$(jq -c '.failed[] | select(.guard=="honesty") | .findings[0]' <<<"$out")"
[ "$(jq -r 'has("id") and has("key") and has("file") and has("line") and has("evidence") and has("fix") and has("mode") and has("answered")' <<<"$fd")" = true ] \
  && [ "$(jq -r '.line' <<<"$fd")" -gt 0 ] && ok "FINDING carries id/key/file/line/evidence/fix/mode/answered" || bad "finding shape: $fd"
k1="$(jq -r .key <<<"$fd")"
( cd "$TMP/ans0" && printf '# header\n' | cat - tests/test_api.py > t.tmp && mv t.tmp tests/test_api.py && g commit -qam shift )
out="$(cd "$TMP/ans0" && GUARDS --json 2>/dev/null)"
k2="$(jq -r '.failed[] | select(.guard=="honesty") | .findings[0].key' <<<"$out")"
[ -n "$k1" ] && [ "$k1" = "$k2" ] && ok "finding key is stable when lines shift ($k1)" || bad "key moved: $k1 -> $k2"
grep -q 'HONESTY H03 <file>: <reason>' <<<"$(jq -r '.failed[] | select(.guard=="honesty") | .fix' <<<"$out")" && ok "FIX says how to answer" || bad "fix text"

echo "----"
echo "honesty: $pass passed, $fail failed"
[ "$fail" = 0 ]
