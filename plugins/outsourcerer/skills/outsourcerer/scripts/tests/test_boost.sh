#!/usr/bin/env bash
# test_boost.sh -- `boost` picks words that fit the prompt, calls nothing, and never loses the rewriting rules.
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; W="$HERE/../lib/boost-words.txt"
export HOME="$(mktemp -d)"; trap 'rm -rf "$HOME"' EXIT
pass=0; fail=0; ok() { pass=$((pass+1)); echo "ok: $*"; }; bad() { fail=$((fail+1)); echo "FAIL: $*"; }
have() { command -v "$1" >/dev/null 2>&1; }; die() { echo "$*" >&2; exit 1; }
. "$HERE/../lib/boost.sh"
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: no '$3' in: $(printf '%s' "$2" | head -c 300)" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1: found '$3'" ;; *) ok "$1" ;; esac; }

r="$(cmd_boost "The dashboard looks amateurish and the cards don't always update")"
has "a vague look complaint finds visual hierarchy" "$r" "- visual hierarchy:"
has "stale cards find freshness" "$r" "- freshness SLO:"
has "the rules come with the words" "$r" "Keep every request, limit and name the user gave"
hasnt "a dashboard is not a game" "$r" "coyote"
hasnt "city is not CI" "$(cmd_boost "update the city page header")" "environment parity"
hasnt "a button that jumps out is not a game" "$(cmd_boost "make the signup button jump out")" "coyote"
has "a game still gets game words" "$(cmd_boost "the jump in my game feels off")" "coyote"
r="$(cmd_boost "retry the payment webhook, we got duplicate invoices")"; has "backend prompt" "$r" "- idempotency:"; hasnt "no motion words for a webhook" "$r" "animation"
has "a prompt with no match still gets the rules" "$(cmd_boost "zzz qqq")" "none in the list fit"
has "a field named by the caller answers without a trigger" "$(cmd_boost --field motion "zzz")" "- reduced motion:"
[ "$(printf 'fix the slow page\nand the bug' | cmd_boost - --max 2 | grep -c '^- ')" = 2 ] && ok "stdin, many lines, --max" || bad "stdin or --max"
r="$(cmd_boost 'slow $(touch /nonexistent/x) `id` "; rm -rf | %s \n')"; has "shell characters are plain text" "$r" "- perceived latency:"
r="$(cmd_boost "לשפר את ה-dashboard שלי")"; has "words inside a Hebrew prompt are still found" "$r" "- visual hierarchy:"
has "a prompt that opens with a list" "$(cmd_boost "- the dashboard looks amateurish")" "- visual hierarchy:"
r="$(cmd_boost --field "UI, Motion" --max 40 "zzz")"; has "fields in capitals, with a space: the first" "$r" "- visual hierarchy:"; has "and the second" "$r" "- reduced motion:"
big="$(i=0; while [ $i -lt 14 ]; do [ $i = 0 ] && b='fix the slow page and the bug in it' || b="$b
$b"; i=$((i+1)); done; printf '%s' "$b")"; s=$SECONDS
has "a prompt of 8,000 lines" "$(printf '%s\n' "$big" | cmd_boost -)" "- regression test:"
[ $((SECONDS - s)) -le 20 ] && ok "in $((SECONDS - s)) s" || bad "8,000 lines took $((SECONDS - s)) s"
for a in "--max 00 x" "--field * x" ; do ( set -f; cmd_boost $a ) >/dev/null 2>&1 && bad "accepted: '$a'" || ok "refused: '$a'"; done
for a in "" "--field nope x" "--field , x" "--max 0 x" "--bogus x"; do ( cmd_boost $a ) >/dev/null 2>&1 && bad "accepted: '$a'" || ok "refused: '$a'"; done
have jq && { [ "$(cmd_boost --json "a bug in the queue" | jq 'length > 0 and all(.[]; .term != "" and .ask != "")')" = true ] && ok "--json" || bad "--json"; }
b="$(awk -F '|' '!/^#/ && (NF != 5 || $2 == "" || $3 == "" || $4 == "" || $5 == "")' "$W")"; [ -z "$b" ] && ok "every word has a meaning, an ask and triggers" || bad "bad rows: $b"
d="$(grep -v '^#' "$W" | cut -d'|' -f2 | sort | uniq -d)"; [ -z "$d" ] && ok "no word twice" || bad "twice: $d"
grep -q 'Lauren Tan' "$HERE/../../references/prompt-boost.md" && grep -q 'CC BY 4.0' "$W" && ok "sources credited" || bad "credits missing"
echo "RESULT: $pass passed, $fail failed"; [ "$fail" = 0 ]
